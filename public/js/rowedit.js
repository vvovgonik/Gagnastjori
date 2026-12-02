// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Inline editing, inserting and deleting of table rows shown in a Tabulator
// grid. Used by the table data view and by the query tool for results that
// come unchanged from one table with a primary key.

import { api } from './api.js';
import { formatCell } from './cells.js';
import { confirmDialog } from './dialog.js';
import { h } from './dom.js';
import { showToast } from './toast.js';
import { t, tn } from './i18n.js';

// Types whose empty input means the empty string; for all others '' becomes NULL
const TEXT_TYPES = new Set(['text', 'varchar', 'bpchar', 'char', 'name', 'citext']);

const SELECTION_EVENTS = ['rangeChanged', 'rangeAdded', 'rangeRemoved'];

/** Columns that can be edited inline (arrays and computed columns are not). */
export function isEditableColumn(col) {
  return !col.is_generated && !col.is_identity && !col.type.startsWith('_');
}

/**
 * Grid options for spreadsheet-like selection: cell ranges, whole rows via
 * the row header, Shift+click extends, Ctrl+click adds a range.
 */
export const SELECTION_OPTIONS = {
  selectableRange: true,
  selectableRangeColumns: true,
  selectableRangeRows: true,
  clipboard: true,
  clipboardCopyStyled: false,
  clipboardCopyConfig: { columnHeaders: false, rowHeaders: false },
  clipboardCopyRowRange: 'range',
};

/** Rows touched by the current selection, in grid order. */
export function selectedRows(grid) {
  const rows = new Set();
  if (!grid?.initialized) return [];
  for (const range of grid.getRanges()) {
    for (const row of range.getRows()) rows.add(row);
  }
  return [...rows].sort((a, b) => a.getPosition() - b.getPosition());
}

function errorDetail(err) {
  return [err.detail, err.hint].filter(Boolean).join('\n') || null;
}

/**
 * Edits rows of one table. The grid fields are c0, c1, … in the order of
 * resultColumns; table describes the table ({columns, pk_columns} as sent by
 * the API).
 *
 * New rows start as drafts at the top of the grid: they are edited locally
 * and sent with "save" (POST). Columns not set in a draft are left out of
 * the INSERT, so their defaults apply.
 */
export class RowEditor {
  /**
   * @param {{url: string, table: {columns: object[], pk_columns: string[]},
   *          resultColumns: Array<{name: string}>, rowNumberField?: string,
   *          onDeleted?: (count: number) => void, onInserted?: (count: number) => void}} options
   *   url: the table data endpoint (…/tables/:schema/:table/data)
   *   rowNumberField: field of the row header, marked for drafts and new rows
   */
  constructor({ url, table, resultColumns, rowNumberField = null, onDeleted, onInserted }) {
    this.url = url;
    this.rowNumberField = rowNumberField;
    this.onDeleted = onDeleted;
    this.onInserted = onInserted;
    this.grid = null;
    this.restoring = false;
    this.draftCounter = 0;
    this.drafts = new Map(); // draft id → Set of fields set explicitly
    const byName = new Map(table.columns.map((col) => [col.name, col]));
    this.meta = resultColumns.map((col) => byName.get(col.name) ?? null);
    this.resultIndex = new Map(resultColumns.map((col, i) => [col.name, i]));
    this.tableColumns = table.columns.map((col) => col.name);
    this.pkColumns = table.pk_columns;
    this.buttons = this._createButtons();
  }

  /** Whether the result column at index can be edited (in new or in saved rows). */
  isEditable(index) {
    const meta = this.meta[index];
    return Boolean(meta && isEditableColumn(meta) && (meta.can_update !== false || meta.can_insert !== false));
  }

  /**
   * Whether a cell can be edited: new rows need the column privilege INSERT,
   * saved rows UPDATE (unknown privileges count as granted).
   */
  _cellEditable(index, row) {
    const meta = this.meta[index];
    return this._isDraft(row) ? meta.can_insert !== false : meta.can_update !== false;
  }

  /** Column definition additions for the result column at index (incl. formatter). */
  columnOptions(index) {
    const meta = this.meta[index];
    const field = `c${index}`;
    const menu = [];
    const options = {
      contextMenu: menu,
      formatter: (cell, params, onRendered) => {
        const fields = this.drafts.get(cell.getRow().getData()._draft);
        if (fields && !fields.has(field) && (meta?.has_default || meta?.is_generated)) {
          return h('span', { class: 'cell-default', text: 'DEFAULT' });
        }
        return formatCell(cell, params, onRendered);
      },
    };
    if (this.isEditable(index)) {
      Object.assign(
        options,
        meta.type === 'bool' ?
          { editor: 'tickCross' } : // NULL via context menu
          { editor: 'input', editorParams: { selectContents: true } },
        { editable: (cell) => this._cellEditable(index, cell.getRow()) },
      );
      menu.push(
        {
          label: t('Set to NULL'),
          disabled: (cell) =>
            !meta.nullable || !this._cellEditable(index, cell.getRow()) || (cell.getValue() === null && !this._isDraft(cell.getRow())),
          action: (_event, cell) => this._setNull(cell),
        },
        {
          label: t('Reset to DEFAULT'),
          disabled: (cell) => !this.drafts.get(cell.getRow().getData()._draft)?.has(field),
          action: (_event, cell) => this._resetToDefault(cell),
        },
        { separator: true },
      );
    }
    menu.push(...this.rowMenu());
    return options;
  }

  /** Context menu entries that act on the selected rows. */
  rowMenu() {
    return [
      { label: t('New row'), action: () => this.addDraft() },
      {
        label: () => tn('Duplicate row', 'Duplicate {n} rows', this._selectedSaved().length),
        disabled: () => !this._selectedSaved().length,
        action: () => this.duplicateSelected(),
      },
      {
        label: () => tn('Save {n} new row', 'Save {n} new rows', this.drafts.size),
        disabled: () => !this.drafts.size,
        action: () => this.saveDrafts(),
      },
      { separator: true },
      {
        label: () => {
          const count = selectedRows(this.grid).length;
          return tn('Delete row …', 'Delete {n} rows …', count);
        },
        action: () => this.deleteSelected(),
      },
    ];
  }

  /** Toolbar buttons (insert, save/discard drafts, delete), kept up to date. */
  toolbarButtons() {
    return Object.values(this.buttons);
  }

  /**
   * Connect to the grid: save edited cells, keys Del (delete selected rows),
   * Ctrl+S / Ctrl+Enter (save new rows), Escape (discard new rows).
   */
  attach(grid) {
    this.grid = grid;
    grid.on('cellEdited', (cell) => {
      if (this.restoring) return;
      const fields = this.drafts.get(cell.getRow().getData()._draft);
      if (fields) {
        fields.add(cell.getField());
        cell.getRow().reformat();
      } else {
        this.saveCell(cell, cell.getValue(), cell.getOldValue());
      }
    });
    for (const event of SELECTION_EVENTS) grid.on(event, () => this._updateButtons());
    grid.on('tableBuilt', () => this._updateButtons());
    // Capture phase: Tabulator's own key bindings would swallow Enter
    grid.element.addEventListener(
      'keydown',
      (event) => {
        if (event.target.closest('input, textarea, select') || grid.element.querySelector('.tabulator-editing')) return;
        const mod = event.ctrlKey || event.metaKey;
        let action = null;
        if (event.key === 'Delete') action = () => this.deleteSelected();
        else if (mod && (event.key === 's' || event.key === 'Enter') && this.drafts.size) action = () => this.saveDrafts();
        else if (event.key === 'Escape' && this.drafts.size) action = () => this.discardDrafts();
        if (!action) return;
        event.preventDefault();
        event.stopPropagation();
        action();
      },
      true,
    );
    this._updateButtons();
  }

  _createButtons() {
    const button = (text, className, title, onClick) =>
      h('button', { class: `btn btn-small ${className}`.trim(), type: 'button', text, title, on: { click: onClick } });
    return {
      insert: button('+ ' + t('New row'), '', t('Insert a new row at the top (columns without a value get their DEFAULT)'), () =>
        this.addDraft(),
      ),
      save: button(t('Save'), 'btn-primary', t('Save new rows (Ctrl+S)'), () => this.saveDrafts()),
      discard: button(t('Discard'), '', t('Discard new, unsaved rows (Esc)'), () => this.discardDrafts()),
      delete: button(
        tn('Delete row', 'Delete {n} rows', 1),
        'btn-danger-outline',
        t('Delete selected rows (Del) – click row numbers, Ctrl/Shift for several'),
        () => this.deleteSelected(),
      ),
    };
  }

  _updateButtons() {
    const { save, discard } = this.buttons;
    const del = this.buttons.delete;
    const drafts = this.drafts.size;
    save.hidden = discard.hidden = !drafts;
    save.textContent = tn('Save new row', 'Save {n} new rows', drafts);
    const count = selectedRows(this.grid).length;
    del.disabled = count === 0;
    del.textContent = tn('Delete row', 'Delete {n} rows', count);
  }

  _isDraft(row) {
    return this.drafts.has(row.getData()._draft);
  }

  _selectedSaved() {
    return selectedRows(this.grid).filter((row) => !this._isDraft(row));
  }

  /** Primary key of a row as currently shown ({name: value}). */
  _primaryKey(data, override = {}) {
    const pk = {};
    for (const name of this.pkColumns) {
      const field = `c${this.resultIndex.get(name)}`;
      pk[name] = field in override ? override[field] : data[field];
    }
    return pk;
  }

  /** Grid row data from a row in table column order (API response). */
  _rowData(tableRow) {
    const data = {};
    this.tableColumns.forEach((name, i) => {
      if (this.resultIndex.has(name)) data[`c${this.resultIndex.get(name)}`] = tableRow[i];
    });
    return data;
  }

  /** Change a cell without triggering a save. */
  _setQuietly(cell, value) {
    this.restoring = true;
    try {
      cell.setValue(value);
    } finally {
      this.restoring = false;
    }
  }

  _setNull(cell) {
    const fields = this.drafts.get(cell.getRow().getData()._draft);
    if (!fields) {
      this.saveCell(cell, null, cell.getValue(), { setOnSuccess: true });
      return;
    }
    fields.add(cell.getField());
    this._setQuietly(cell, null);
    cell.getRow().reformat();
  }

  _resetToDefault(cell) {
    this.drafts.get(cell.getRow().getData()._draft)?.delete(cell.getField());
    this._setQuietly(cell, null);
    cell.getRow().reformat();
  }

  /**
   * Add a draft row at the top and start editing its first editable cell.
   * @param {Record<string, any>} [values] grid fields (c0, …) to preset
   */
  async addDraft(values = {}) {
    if (!this.grid) return null;
    const id = ++this.draftCounter;
    this.drafts.set(id, new Set(Object.keys(values)));
    const data = { ...values, _draft: id };
    if (this.rowNumberField) data[this.rowNumberField] = '✱';
    const row = await this.grid.addRow(data, true);
    row.getElement().classList.add('row-draft');
    this._updateButtons();
    await row.scrollTo?.().catch(() => {});
    if (!Object.keys(values).length) {
      // Start with the first column that needs a value (no default)
      const editable = this.meta.map((meta, i) => (this.isEditable(i) && meta.can_insert !== false ? i : -1)).filter((i) => i >= 0);
      const index = editable.find((i) => !this.meta[i].has_default) ?? editable[0];
      if (index !== undefined) row.getCell(`c${index}`)?.edit();
    }
    return row;
  }

  /** Values of a row that a copy takes over (editable, no generated keys). */
  _copyableValues(data) {
    const values = {};
    this.meta.forEach((meta, i) => {
      if (!meta || !isEditableColumn(meta) || meta.can_insert === false || (meta.is_primary_key && meta.has_default)) return;
      values[`c${i}`] = data[`c${i}`];
    });
    return values;
  }

  /** Copy the selected saved rows into drafts (without generated keys). */
  async duplicateSelected() {
    const rows = this._selectedSaved();
    for (const row of rows) {
      const values = this._copyableValues(row.getData());
      await this.addDraft(values);
    }
  }

  /** INSERT all drafts, one request each; failed drafts stay for correction. */
  async saveDrafts() {
    const rows = (this.grid?.getRows() ?? []).filter((row) => this._isDraft(row));
    let saved = 0;
    for (const row of rows) {
      const data = row.getData();
      const fields = this.drafts.get(data._draft);
      const values = {};
      for (const field of fields) {
        const meta = this.meta[Number(field.slice(1))];
        let value = data[field];
        if (value === '' && !TEXT_TYPES.has(meta.type)) value = null;
        values[meta.name] = value ?? null;
      }
      row.getElement().classList.add('row-saving');
      try {
        const result = await api.post(this.url, { values }, { toast: false });
        this.drafts.delete(data._draft);
        const update = { ...this._rowData(result.row), _draft: 0 };
        if (this.rowNumberField) update[this.rowNumberField] = '+';
        await row.update(update);
        row.getElement().classList.remove('row-draft');
        row.reformat();
        saved += 1;
      } catch (err) {
        showToast(t('Insert failed: {message}', { message: err.message }), { type: 'error', detail: errorDetail(err) });
        break;
      } finally {
        row.getElement().classList.remove('row-saving');
      }
    }
    this._updateButtons();
    if (saved) {
      showToast(tn('{n} row inserted', '{n} rows inserted', saved), { type: 'success' });
      this.onInserted?.(saved);
    }
  }

  /** Resolves true if there are no drafts or the user agrees to discard them. */
  async confirmDiscard() {
    if (!this.drafts.size) return true;
    const ok = await confirmDialog({
      title: t('Discard new rows'),
      message: tn('{n} new, unsaved row will be lost.', '{n} new, unsaved rows will be lost.', this.drafts.size),
      confirmLabel: t('Discard'),
      danger: true,
    });
    if (ok) this.drafts.clear();
    return ok;
  }

  /** Remove all drafts without saving. */
  discardDrafts() {
    for (const row of this.grid?.getRows() ?? []) {
      if (this._isDraft(row)) row.delete();
    }
    this.drafts.clear();
    this._updateButtons();
  }

  /**
   * Send one changed cell to the server. The row is identified by its primary
   * key as it was before the edit; on success the row is refreshed with the
   * stored values, on failure the cell is reset.
   */
  async saveCell(cell, newValue, oldValue, { setOnSuccess = false } = {}) {
    const index = Number(cell.getField().slice(1));
    const meta = this.meta[index];
    let value = newValue;
    if (value === '' && !TEXT_TYPES.has(meta.type)) value = null;
    if (value === oldValue) return;

    const pk = this._primaryKey(cell.getRow().getData(), { [cell.getField()]: oldValue });
    const element = cell.getElement();
    element.classList.add('cell-saving');
    try {
      const result = await api.patch(this.url, { pk, changes: { [meta.name]: value } }, { toast: false });
      await cell.getRow().update(this._rowData(result.row));
      element.classList.add('cell-saved');
      setTimeout(() => element.classList.remove('cell-saved'), 1200);
    } catch (err) {
      if (!setOnSuccess) {
        this.restoring = true;
        try {
          cell.restoreOldValue();
        } finally {
          this.restoring = false;
        }
      }
      showToast(t('Change to “{column}” failed: {message}', { column: meta.name, message: err.message }), { type: 'error', detail: errorDetail(err) });
    } finally {
      element.classList.remove('cell-saving');
    }
  }

  /** Ask, then delete the selected rows in one transaction (drafts are just removed). */
  async deleteSelected() {
    const rows = selectedRows(this.grid);
    if (!rows.length) {
      showToast(t('No rows selected – click row numbers (Ctrl/Shift for several).'));
      return;
    }
    const drafts = rows.filter((row) => this._isDraft(row));
    const saved = rows.filter((row) => !this._isDraft(row));
    const removeDrafts = () => {
      for (const row of drafts) {
        this.drafts.delete(row.getData()._draft);
        row.delete();
      }
      this._updateButtons();
    };
    if (!saved.length) {
      removeDrafts();
      return;
    }

    const count = saved.length;
    const ok = await confirmDialog({
      title: tn('Delete row', 'Delete {n} rows', count),
      message:
        count > 1 ?
          tn('{n} selected row will be deleted permanently.', '{n} selected rows will be deleted permanently.', count) :
          t('The selected row will be deleted permanently.'),
      confirmLabel: t('Delete'),
      danger: true,
    });
    if (!ok) return;
    removeDrafts();

    const pks = saved.map((row) => this._primaryKey(row.getData()));
    try {
      const result = await api.delete(this.url, { body: { pks }, toast: false });
      for (const row of saved) row.delete();
      showToast(tn('{n} row deleted', '{n} rows deleted', result.deleted), {
        type: 'success',
      });
      this.onDeleted?.(result.deleted);
    } catch (err) {
      showToast(t('Delete failed: {message}', { message: err.message }), { type: 'error', detail: errorDetail(err) });
    } finally {
      this._updateButtons();
    }
  }
}

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Table data view: paginated, server-sorted grid for tables and views.

import { TabulatorFull as Tabulator } from '../vendor/tabulator/tabulator_esm.min.js';
import { api } from './api.js';
import { formatCell, isNumericType, quoteIdent } from './cells.js';
import { h } from './dom.js';
import { formatNumber } from './format.js';
import { RowEditor, SELECTION_OPTIONS } from './rowedit.js';
import { getTabs, hasAction, registerAction, runAction } from './workspace.js';
import { direction, t, tn } from './i18n.js';

const PAGE_SIZES = [50, 100, 250, 500, 1000];

// Pager arrows point in reading direction
const arrows =
  direction === 'rtl' ?
    { first: '»', prev: '›', next: '‹', last: '«' } :
    { first: '«', prev: '‹', next: '›', last: '»' };

/**
 * Open (or activate) the data tab of a relation.
 * @param {{connId: number, dbname: string, schema: string, table: string}} context
 */
export function openTableData(context) {
  const { connId, dbname, schema, table } = context;
  return getTabs().open({
    id: `data:${connId}:${dbname}:${schema}:${table}`,
    title: `${schema}.${table}`,
    render: (panel, tab) => {
      tab.button.title = `${schema}.${table} – ${dbname}`;
      tab.data.view = new TableDataView(panel, context);
    },
    onClose: (tab) => tab.data.view?.destroy(),
  });
}

class TableDataView {
  constructor(panel, { connId, dbname, schema, table }) {
    Object.assign(this, { connId, dbname, schema, table });
    this.url = `/api/connections/${connId}/db/${encodeURIComponent(dbname)}/tables/${encodeURIComponent(schema)}/${encodeURIComponent(table)}/data`;
    this.limit = 100;
    this.offset = 0;
    this.sortCol = null;
    this.sortDir = 'asc';
    this.exactCount = false;
    this.page = null;
    this.grid = null;
    this.columnsKey = null;
    this.request = null;
    this.rowEditor = null;

    this.info = h('span', { class: 'grid-info', role: 'status' });
    this.editBadge = h('span', { class: 'grid-edit-badge' });
    this.pageInput = h('input', {
      class: 'pager-input',
      type: 'number',
      min: '1',
      value: '1',
      'aria-label': t('Page'),
      on: { change: () => this.goToPage(Number(this.pageInput.value)) },
    });
    this.pageCount = h('span', { class: 'pager-count' });
    this.buttons = {
      first: this._pagerButton(arrows.first, t('First page'), () => this.goToPage(1)),
      prev: this._pagerButton(arrows.prev, t('Previous page'), () => this.goToPage(this.currentPage - 1)),
      next: this._pagerButton(arrows.next, t('Next page'), () => this.goToPage(this.currentPage + 1)),
      last: this._pagerButton(arrows.last, t('Last page'), () => this.goToPage(this.lastPage)),
    };
    this.exactButton = h('button', {
      class: 'btn btn-small',
      type: 'button',
      text: t('Count exactly'),
      title: t('Count rows with COUNT(*) (may take a while for large tables)'),
      on: {
        click: () =>
          this._navigate(() => {
            this.exactCount = true;
          }),
      },
    });
    const sizeSelect = h(
      'select',
      {
        class: 'pager-size',
        'aria-label': t('Rows per page'),
        on: {
          change: (event) =>
            this._navigate(
              () => {
                this.limit = Number(event.target.value);
                this.offset = 0;
              },
              () => {
                event.target.value = String(this.limit);
              },
            ),
        },
      },
      PAGE_SIZES.map((size) => h('option', { value: String(size), text: t('{n} / page', { n: size }), selected: size === this.limit })),
    );

    const toolbar = h(
      'div',
      { class: 'grid-toolbar' },
      h('button', { class: 'btn', type: 'button', text: t('⟳ Refresh'), on: { click: () => this._navigate() } }),
      hasAction('query-tool') ?
        h('button', {
            class: 'btn',
            type: 'button',
            text: t('Open as SQL'),
            title: t('Open a SELECT query in the query tool'),
            on: { click: () => this.openAsSql() },
          }) :
        null,
      (this.editTools = h('span', { class: 'edit-tools' })),
      h('span', { class: 'spacer' }),
      this.editBadge,
      this.info,
      this.exactButton,
      h(
        'span',
        { class: 'pager' },
        this.buttons.first,
        this.buttons.prev,
        this.pageInput,
        this.pageCount,
        this.buttons.next,
        this.buttons.last,
      ),
      sizeSelect,
    );

    this.body = h('div', { class: 'grid-body' });
    panel.classList.add('table-data');
    panel.append(toolbar, this.body);
    this.load();
  }

  destroy() {
    this.request?.abort();
    this.grid?.destroy();
  }

  get currentPage() {
    return Math.floor(this.offset / this.limit) + 1;
  }

  /** Last page if the total is known, otherwise null. */
  get lastPage() {
    const total = this.page?.total;
    return total === null || total === undefined ? null : Math.max(1, Math.ceil(total / this.limit));
  }

  goToPage(page) {
    if (!Number.isFinite(page) || page < 1) page = 1;
    if (this.lastPage && page > this.lastPage && !this.page.total_is_estimate) page = this.lastPage;
    this._navigate(() => {
      this.offset = (Math.floor(page) - 1) * this.limit;
    });
  }

  toggleSort(column) {
    this._navigate(() => {
      if (this.sortCol !== column) {
        this.sortCol = column;
        this.sortDir = 'asc';
      } else if (this.sortDir === 'asc') {
        this.sortDir = 'desc';
      } else {
        this.sortCol = null;
        this.sortDir = 'asc';
      }
      this.offset = 0;
    });
  }

  /**
   * Change paging/sorting and reload, unless unsaved new rows would be lost
   * and the user keeps them (then onCancel runs and the page stays).
   */
  async _navigate(apply = () => {}, onCancel = () => {}) {
    if (this.rowEditor && !(await this.rowEditor.confirmDiscard())) {
      onCancel();
      if (this.page) this._updatePager();
      return;
    }
    apply();
    this.load();
  }

  openAsSql() {
    const order = this.sortCol ? `\nORDER BY ${quoteIdent(this.sortCol)} ${this.sortDir.toUpperCase()}` : '';
    runAction('query-tool', {
      connId: this.connId,
      dbname: this.dbname,
      sql: `SELECT *\nFROM ${quoteIdent(this.schema)}.${quoteIdent(this.table)}${order}\nLIMIT ${this.limit} OFFSET ${this.offset};`,
    });
  }

  async load() {
    this.request?.abort();
    this.request = new AbortController();
    this.info.textContent = t('Loading …');
    const query = { limit: this.limit, offset: this.offset };
    if (this.sortCol) Object.assign(query, { sort_col: this.sortCol, sort_dir: this.sortDir });
    if (this.exactCount) query.count = 'exact';

    try {
      this.page = await api.get(this.url, { query, signal: this.request.signal, toast: false });
    } catch (err) {
      if (err.name === 'AbortError') return;
      this.info.textContent = '';
      this.grid?.destroy();
      this.grid = null;
      this.columnsKey = null;
      this.body.replaceChildren(
        h(
          'div',
          { class: 'result-error', role: 'alert' },
          h('strong', { text: err.message }),
          err.detail ? h('pre', { class: 'mono', text: err.detail }) : null,
        ),
      );
      return;
    } finally {
      this.request = null;
    }
    this._render();
  }

  _render() {
    const page = this.page;
    const key = [page.editable, ...page.pk_columns, '', ...page.columns.map((c) => `${c.name}:${c.type}`)].join('|');
    const data = page.rows.map((row, index) => ({
      _n: page.offset + index + 1,
      ...Object.fromEntries(row.map((value, i) => [`c${i}`, value])),
    }));

    if (this.grid && this.columnsKey === key) {
      this.grid.setColumns(this._columns(page));
      this.grid.replaceData(data);
    } else {
      this.grid?.destroy();
      this.rowEditor = page.editable ?
        new RowEditor({
            url: this.url,
            table: page,
            resultColumns: page.columns,
            rowNumberField: '_n',
            // Reload for current numbering and totals, unless new rows are being entered
            onDeleted: () => {
              if (!this.rowEditor?.drafts.size) this.load();
            },
          }) :
        null;
      this.editTools.replaceChildren(...(this.rowEditor?.toolbarButtons() ?? []));
      const host = h('div', { class: 'result-grid' });
      this.body.replaceChildren(host);
      this.grid = new Tabulator(host, {
        data,
        columns: this._columns(page),
        rowHeader: {
          field: '_n',
          headerSort: false,
          resizable: false,
          hozAlign: 'right',
          cssClass: 'row-number',
          width: 64,
          ...(this.rowEditor ? { contextMenu: this.rowEditor.rowMenu() } : {}),
        },
        layout: 'fitData',
        height: '100%',
        placeholder: t('No rows'),
        ...SELECTION_OPTIONS,
        editTriggerEvent: 'dblclick',
      });
      this.rowEditor?.attach(this.grid);
      this.columnsKey = key;
    }
    this._updatePager();
  }

  _columns(page) {
    return page.columns.map((col, i) => {
      const sorted = this.sortCol === col.name;
      const arrow = sorted ? (this.sortDir === 'asc' ? ' ▲' : ' ▼') : '';
      const editable = Boolean(this.rowEditor?.isEditable(i));
      return {
        title: col.name + arrow,
        field: `c${i}`,
        headerSort: false,
        headerTooltip: [
          `${col.name}: ${col.data_type}`,
          col.nullable ? null : 'NOT NULL',
          col.is_primary_key ? t('Primary key') : null,
          t('Click to sort'),
          editable ? t('Double-click a cell to edit, right-click for NULL') : null,
        ]
          .filter(Boolean)
          .join('\n'),
        headerClick: () => this.toggleSort(col.name),
        cssClass: [col.is_primary_key && 'col-pk', sorted && 'col-sorted', editable && 'col-editable']
          .filter(Boolean)
          .join(' '),
        formatter: formatCell,
        hozAlign: isNumericType(col.type) ? 'right' : 'left',
        maxWidth: 480,
        ...(this.rowEditor ? this.rowEditor.columnOptions(i) : {}),
      };
    });
  }

  _updatePager() {
    const page = this.page;
    this.editBadge.textContent = page.editable ? t('Editable') : t('Read-only');
    this.editBadge.title = page.editable ?
      t('Double-click a cell to edit (saved immediately); click row numbers and press Del to delete; “+ New row” to insert') :
      page.write_permitted === false ?
        t('Your account may not change table data') :
      page.relkind === 'r' || page.relkind === 'p' ?
        t('Without a primary key rows cannot be changed unambiguously') :
        t('Views and materialized views are not editable');
    if (page.hidden_columns) {
      this.editBadge.title += `\n${tn(
        '{n} column is not shown: the database role may not read it',
        '{n} columns are not shown: the database role may not read them',
        page.hidden_columns,
      )}`;
    }
    this.editBadge.className = `grid-edit-badge ${page.editable ? 'is-editable' : 'is-readonly'}`;
    const from = page.row_count ? page.offset + 1 : 0;
    const to = page.offset + page.row_count;
    const total = page.total === null ? null : formatNumber(page.total);
    const totalText = total === null ? t('unknown') : `${page.total_is_estimate ? '≈ ' : ''}${total}`;
    this.info.textContent = t('Rows {from}–{to} of {total} · {ms} ms', {
      from: formatNumber(from),
      to: formatNumber(to),
      total: totalText,
      ms: page.duration_ms,
    });
    this.exactButton.hidden = !page.total_is_estimate;

    const last = this.lastPage;
    const hasMore = page.row_count === page.limit && (last === null || page.total_is_estimate || this.currentPage < last);
    this.pageInput.value = String(this.currentPage);
    this.pageInput.max = last && !page.total_is_estimate ? String(last) : '';
    this.pageCount.textContent = last ? `/ ${page.total_is_estimate ? '≈ ' : ''}${formatNumber(last)}` : '';
    this.buttons.first.disabled = this.buttons.prev.disabled = this.offset === 0;
    this.buttons.next.disabled = !hasMore;
    this.buttons.last.disabled = !last || this.currentPage >= last;
  }

  _pagerButton(text, label, action) {
    return h('button', { class: 'btn btn-small', type: 'button', text, title: label, 'aria-label': label, on: { click: action } });
  }
}

registerAction('table-data', openTableData);

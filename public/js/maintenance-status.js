// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Maintenance status tab of a database or schema (GET .../maintenance/status,
// Controller::Maintenance): dead rows, last (auto)vacuum/analyze runs and when
// autovacuum processes a table next, with hints and VACUUM/ANALYZE for the
// selected tables (maintenance.js).

import { TabulatorFull as Tabulator } from '../vendor/tabulator/tabulator_esm.min.js';
import { api } from './api.js';
import { databasePath } from './ddl.js';
import { h } from './dom.js';
import { formatBytes, formatCount, formatDecimal } from './format.js';
import { locale, t, tn } from './i18n.js';
import { openMaintenance } from './maintenance.js';
import { maintenanceTargets, statusRow } from './maintenance-status-data.js';
import { getTabs } from './workspace.js';

const HINTS = {
  autovacuum_off: () => t('Autovacuum is switched off for this table (autovacuum_enabled = false).'),
  autovacuum_global_off: () => t('Autovacuum is switched off on the server (autovacuum = off).'),
  not_processed: () => t('Autovacuum never processes partitioned and foreign tables – run ANALYZE yourself.'),
  never_analyzed: () => t('Never analyzed – the planner has no statistics.'),
  never_vacuumed: () => t('Never vacuumed.'),
  many_dead: () => t('Many dead rows.'),
  track_counts_off: () => t('track_counts is off – there are no statistics and autovacuum cannot work.'),
  wraparound: () => t('Older than autovacuum_freeze_max_age – autovacuum freezes it to prevent wraparound.'),
};

const KINDS = {
  table: () => '',
  partitioned_table: () => t('partitioned'),
  materialized_view: () => t('materialized view'),
  foreign_table: () => t('foreign table'),
};

/**
 * Open (or activate) the maintenance status of a database or schema.
 * @param {{connId: number|string, dbname: string}} context
 * @param {string|null} schema  null: all user schemas of the database
 */
export function openMaintenanceStatus(context, schema = null) {
  return getTabs().open({
    id: `maintenance-status:${context.connId}:${context.dbname}:${schema ?? ''}`,
    title: schema ?
      t('Maintenance – {schema} ({dbname})', { schema, dbname: context.dbname }) :
      t('Maintenance – {dbname}', { dbname: context.dbname }),
    render: (panel, tab) => {
      tab.data.view = new MaintenanceStatusView(panel, context, schema);
    },
    onClose: (tab) => tab.data.view?.destroy(),
  });
}

const number = (cell) => {
  const value = cell.getValue();
  return value === null || value === undefined ? '–' : formatCount(value);
};

const dateTime = (value) => (value ? new Date(value).toLocaleString(locale) : '–');

/** "1 234 / 2 050" with the counter, marked when autovacuum would act. */
function thresholdCell(counter, threshold, due) {
  if (threshold === null || threshold === undefined) return h('span', { class: 'muted', text: t('never') });
  return h('span', { class: due ? 'maintenance-due' : '', text: `${counter === null || counter === undefined ? '–' : formatCount(counter)} / ${formatCount(threshold)}` });
}

function runCell(run) {
  if (!run) return h('span', { class: 'muted', text: t('never') });
  return h('span', { text: run.auto ? t('{time} (auto)', { time: dateTime(run.at) }) : dateTime(run.at) });
}

class MaintenanceStatusView {
  constructor(panel, context, schema) {
    this.panel = panel;
    this.context = context;
    this.schema = schema;
    this.onlyAttention = false;
    this.rows = [];
    this.columns = [];

    this.info = h('span', { class: 'grid-info', role: 'status' });
    this.vacuumButton = h('button', { class: 'btn', type: 'button', text: t('VACUUM …'), disabled: true, on: { click: () => this._maintain('vacuum') } });
    this.analyzeButton = h('button', { class: 'btn', type: 'button', text: t('ANALYZE …'), disabled: true, on: { click: () => this._maintain('analyze') } });
    const filter = h('input', {
      type: 'search',
      placeholder: t('Filter tables'),
      'aria-label': t('Filter tables'),
      on: { input: (event) => this._filter(event.target.value) },
    });
    const attention = h('input', {
      type: 'checkbox',
      on: {
        change: (event) => {
          this.onlyAttention = event.target.checked;
          this._show();
        },
      },
    });
    const toolbar = h(
      'div',
      { class: 'grid-toolbar' },
      h('button', { class: 'btn', type: 'button', text: t('⟳ Refresh'), on: { click: () => this.refresh() } }),
      filter,
      h('label', { class: 'checkbox-inline' }, attention, h('span', { text: t('Only tables that need attention') })),
      this.vacuumButton,
      this.analyzeButton,
      h('span', { class: 'spacer' }),
      this.info,
    );
    this.notes = h('div', { class: 'maintenance-status-notes' });
    this.error = h('div', { class: 'result-error', role: 'alert', hidden: true });
    this.host = h('div', { class: 'result-grid' });

    panel.classList.add('maintenance-status');
    panel.append(toolbar, this.error, this.notes, this.host);
    this.refresh();
  }

  destroy() {
    this.grid?.destroy();
  }

  async refresh() {
    try {
      const query = this.schema ? { schema: this.schema } : {};
      const status = await api.get(`${databasePath(this.context)}/maintenance/status`, { query, toast: false });
      this.error.hidden = true;
      this.rows = status.tables.map(statusRow);
      this._notes(status);
      if (!this.grid || this.columns.join() !== status.columns.join()) this._createGrid(status.columns);
      this._show();
      this.info.textContent = t('As of {time}', { time: new Date().toLocaleTimeString(locale) });
    } catch (err) {
      this.error.hidden = false;
      this.error.replaceChildren(h('strong', { text: err.message }), err.detail ? h('pre', { class: 'mono', text: err.detail }) : null);
    }
  }

  _notes(status) {
    const settings = status.settings ?? {};
    const warnings = [
      settings.track_counts === 'off' ? HINTS.track_counts_off() : null,
      settings.autovacuum === 'off' ? HINTS.autovacuum_global_off() : null,
      status.truncated ? t('Only the first {n} tables are shown.', { n: status.tables.length }) : null,
    ].filter(Boolean);
    this.notes.replaceChildren(
      ...warnings.map((text) => h('p', { class: 'ai-sql-modifying', text })),
      h('p', {
        class: 'field-hint',
        text: [
          t('The statistics lag behind by up to a second and are reset after a crash.'),
          status.stats_reset ? t('Statistics since {time}.', { time: dateTime(status.stats_reset) }) : null,
          t('Autovacuum runs when a counter exceeds its threshold (threshold + scale factor × rows; storage parameters of the table win).'),
        ]
          .filter(Boolean)
          .join(' '),
      }),
    );
  }

  _createGrid(columns) {
    this.grid?.destroy();
    this.columns = columns;
    this.built = false;
    const has = (name) => columns.includes(name);
    this.grid = new Tabulator(this.host, {
      data: [],
      index: 'id',
      layout: 'fitData',
      height: '100%',
      selectableRows: true,
      placeholder: t('No tables'),
      columns: [
        { formatter: 'rowSelection', titleFormatter: 'rowSelection', headerSort: false, hozAlign: 'center', frozen: true, width: 36 },
        ...(this.schema ? [] : [{ title: t('Schema'), field: 'schema', frozen: true }]),
        { title: t('Table'), field: 'name', frozen: true, formatter: (cell) => h('span', { class: 'mono', text: cell.getValue() }) },
        { title: t('Kind'), field: 'kind', formatter: (cell) => KINDS[cell.getValue()]?.() ?? cell.getValue() },
        { title: t('Size'), field: 'size_bytes', hozAlign: 'right', sorter: 'number', formatter: (cell) => formatBytes(cell.getValue()) },
        { title: t('Live rows'), field: 'n_live_tup', hozAlign: 'right', sorter: 'number', formatter: number },
        { title: t('Dead rows'), field: 'n_dead_tup', hozAlign: 'right', sorter: 'number', formatter: number },
        {
          title: t('Dead %'),
          field: 'dead_share',
          hozAlign: 'right',
          sorter: 'number',
          formatter: (cell) => (cell.getValue() === null ? '–' : `${formatDecimal(cell.getValue())} %`),
        },
        {
          title: t('Autovacuum at dead rows'),
          field: 'n_dead_tup',
          hozAlign: 'right',
          headerTooltip: t('Dead rows / threshold of the next autovacuum'),
          formatter: (cell) => {
            const row = cell.getRow().getData();
            return thresholdCell(row.n_dead_tup, row.autovacuum.enabled ? row.autovacuum.vacuum : null, row.due.vacuum);
          },
        },
        {
          title: t('Autovacuum at inserts'),
          field: 'n_ins_since_vacuum',
          hozAlign: 'right',
          headerTooltip: t('Rows inserted since the last vacuum / threshold of the next autovacuum'),
          formatter: (cell) => {
            const row = cell.getRow().getData();
            return thresholdCell(row.n_ins_since_vacuum, row.autovacuum.enabled ? row.autovacuum.insert : null, row.due.insert);
          },
        },
        {
          title: t('Autoanalyze at changes'),
          field: 'n_mod_since_analyze',
          hozAlign: 'right',
          headerTooltip: t('Rows changed since the last analyze / threshold of the next autoanalyze'),
          formatter: (cell) => {
            const row = cell.getRow().getData();
            return thresholdCell(row.n_mod_since_analyze, row.autovacuum.enabled ? row.autovacuum.analyze : null, row.due.analyze);
          },
        },
        { title: t('Last vacuum'), field: 'last_vacuum_run', sorter: (a, b) => runTime(a) - runTime(b), formatter: (cell) => runCell(cell.getValue()) },
        { title: t('Last analyze'), field: 'last_analyze_run', sorter: (a, b) => runTime(a) - runTime(b), formatter: (cell) => runCell(cell.getValue()) },
        {
          title: t('Vacuums'),
          field: 'autovacuum_count',
          hozAlign: 'right',
          sorter: 'number',
          headerTooltip: t('Manual / automatic'),
          formatter: (cell) => counts(cell.getRow().getData(), 'vacuum_count', 'autovacuum_count'),
        },
        {
          title: t('Analyzes'),
          field: 'autoanalyze_count',
          hozAlign: 'right',
          sorter: 'number',
          headerTooltip: t('Manual / automatic'),
          formatter: (cell) => counts(cell.getRow().getData(), 'analyze_count', 'autoanalyze_count'),
        },
        ...(has('total_vacuum_time') ?
          [
              { title: t('Vacuum time'), field: 'vacuum_time_ms', hozAlign: 'right', sorter: 'number', formatter: (cell) => duration(cell.getValue()) },
              { title: t('Analyze time'), field: 'analyze_time_ms', hozAlign: 'right', sorter: 'number', formatter: (cell) => duration(cell.getValue()) },
            ] :
          []),
        {
          title: t('XID age'),
          field: 'xid_age',
          hozAlign: 'right',
          sorter: 'number',
          headerTooltip: t('Age of relfrozenxid; autovacuum freezes the table from autovacuum_freeze_max_age on'),
          formatter: (cell) => {
            const row = cell.getRow().getData();
            if (row.xid_age === null) return '–';
            return h('span', {
              class: row.due.wraparound ? 'maintenance-due' : '',
              title: `autovacuum_freeze_max_age: ${formatCount(row.autovacuum.freeze_max_age)}`,
              text: formatCount(row.xid_age),
            });
          },
        },
        {
          title: t('Hints'),
          field: 'hints',
          headerSort: false,
          formatter: (cell) => h('span', { class: cell.getRow().getData().attention ? 'maintenance-hint' : 'muted', text: cell.getValue().map((hint) => HINTS[hint]?.() ?? hint).join(' ') }),
        },
      ],
    });
    // Tabulator takes data only once the table is built
    this.gridReady = new Promise((resolve) => {
      this.grid.on('tableBuilt', () => {
        this.built = true;
        resolve();
      });
    });
    this.grid.on('rowSelectionChanged', () => this._selectionChanged());
  }

  async _show() {
    if (!this.grid) return;
    await this.gridReady;
    const selected = new Set(this.grid.getSelectedData().map((row) => row.id));
    this.grid.replaceData(this.onlyAttention ? this.rows.filter((row) => row.attention) : this.rows).then(() => {
      if (selected.size) this.grid.selectRow([...selected].filter((id) => this.grid.getRow(id)));
      this._selectionChanged();
    });
  }

  _filter(text) {
    const needle = text.trim().toLowerCase();
    if (!needle) this.grid?.clearFilter();
    else this.grid?.setFilter((row) => `${row.schema}.${row.name}`.toLowerCase().includes(needle));
  }

  _selectionChanged() {
    if (!this.built) return;
    const rows = this.grid.getSelectedData();
    this.vacuumButton.disabled = !maintenanceTargets(rows, 'vacuum').length;
    this.analyzeButton.disabled = !rows.length;
  }

  _maintain(command) {
    const tables = maintenanceTargets(this.grid.getSelectedData(), command);
    if (!tables.length) return;
    const label = tables.length === 1 ? t('Table {name}', { name: `${tables[0][0]}.${tables[0][1]}` }) : tn('{n} table', '{n} tables', tables.length);
    openMaintenance({ context: this.context, command, target: { tables }, label, onDone: () => this.refresh() });
  }
}

const runTime = (run) => (run ? Date.parse(run.at) : 0);

function counts(row, manual, automatic) {
  return `${formatCount(row[manual] ?? 0)} / ${formatCount(row[automatic] ?? 0)}`;
}

function duration(ms) {
  if (ms === null || ms === undefined) return '–';
  if (ms < 1000) return `${formatDecimal(ms)} ms`;
  return `${formatDecimal(ms / 1000)} s`;
}

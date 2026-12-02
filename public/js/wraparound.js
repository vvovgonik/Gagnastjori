// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Wraparound section of the server monitor (GET .../wraparound,
// Controller::Monitor): ages of datfrozenxid/datminmxid per database against
// the thresholds, what holds back freezing (transactions, prepared
// transactions, replication slots) with confirmed actions, running
// anti-wraparound vacuums, and per database the oldest tables with
// VACUUM (FREEZE).

import { api } from './api.js';
import { can } from './auth.js';
import { databasePath } from './ddl.js';
import { confirmDialog, openDialog } from './dialog.js';
import { h } from './dom.js';
import { formatBytes, formatCount, formatDecimal } from './format.js';
import { statusBox } from './forms.js';
import { locale, t, tn } from './i18n.js';
import { openMaintenance } from './maintenance.js';
import { showToast } from './toast.js';
import { bar, blockerAge } from './wraparound-data.js';

const LEVEL_LABEL = {
  normal: () => t('normal'),
  forced: () => t('autovacuum forced'),
  failsafe: () => t('failsafe'),
  warning: () => t('warning'),
  critical: () => t('critical'),
};

const LEVEL_HINT = {
  normal: () => t('Younger than autovacuum_freeze_max_age.'),
  forced: () => t('Older than autovacuum_freeze_max_age: autovacuum freezes the oldest tables, even where it is switched off.'),
  failsafe: () => t('Older than vacuum_failsafe_age: VACUUM skips index cleanup and cost delays to freeze as fast as possible.'),
  warning: () => t('Fewer than 40 million IDs left: PostgreSQL warns on every new transaction. Run VACUUM on the whole database now.'),
  critical: () => t('Fewer than 3 million IDs left: PostgreSQL assigns no new IDs – no more writes until the database is vacuumed.'),
};

const age = (value) => (value === null || value === undefined ? '–' : formatCount(value));

function duration(seconds) {
  if (seconds === null || seconds === undefined) return '–';
  if (seconds < 60) return `${formatDecimal(seconds)} s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes} min`;
  const hours = Math.floor(minutes / 60);
  return hours < 48 ? `${hours} h ${minutes % 60} min` : tn('{n} day', '{n} days', Math.floor(hours / 24));
}

function levelBadge(level) {
  return h('span', { class: `wrap-level wrap-level-${level}`, title: LEVEL_HINT[level]?.() ?? '', text: LEVEL_LABEL[level]?.() ?? level });
}

/** Bar of an age with markers for autovacuum, failsafe and warning. */
function ageBar(state, limit) {
  const geometry = bar(state, limit);
  if (!geometry) return h('span', { text: '–' });
  // sizes through the CSSOM: the CSP allows no style attributes
  const fill = h('div', { class: `wrap-bar-fill wrap-level-${state.level}` });
  fill.style.width = `${geometry.percent}%`;
  const markers = geometry.markers.map((marker) => {
    const element = h('div', { class: `wrap-bar-marker wrap-marker-${marker.level}`, title: LEVEL_LABEL[marker.level]() });
    element.style.insetInlineStart = `${marker.percent}%`;
    return element;
  });
  return h(
    'div',
    { class: 'wrap-bar-cell', title: t('{age} of about {limit} (wraparound point)', { age: age(state.age), limit: age(limit) }) },
    h('div', { class: 'wrap-bar' }, fill, ...markers),
    h('span', { class: 'wrap-bar-text', text: `${age(state.age)} · ${formatDecimal(geometry.percent)} %` }),
  );
}

function table(header, rows) {
  return h(
    'div',
    { class: 'wrap-table-scroll' },
    h('table', { class: 'wrap-table' }, h('thead', {}, h('tr', {}, ...header.map((text) => h('th', { text })))), h('tbody', {}, ...rows)),
  );
}

export class WraparoundSection {
  /**
   * @param {HTMLElement} host
   * @param {number|string} connId
   */
  constructor(host, connId) {
    this.connId = connId;
    this.status = h('div', { class: 'result-error', role: 'alert', hidden: true });
    this.summary = h('p', { class: 'wrap-summary' });
    this.databases = h('div');
    this.blockers = h('div');
    this.settings = h('div');
    host.append(
      h('h3', { class: 'monitor-heading', text: t('Transaction ID wraparound') }),
      this.status,
      this.summary,
      this.databases,
      h('h3', { class: 'monitor-heading', text: t('What holds back freezing') }),
      this.blockers,
      h('h3', { class: 'monitor-heading', text: t('Autovacuum settings') }),
      this.settings,
    );
  }

  async refresh() {
    try {
      const data = await api.get(`/api/connections/${this.connId}/wraparound`, { toast: false });
      this.status.hidden = true;
      this._render(data);
      this._renderSettings(await api.get(`/api/connections/${this.connId}/settings/autovacuum`, { toast: false }));
    } catch (err) {
      this.status.hidden = false;
      this.status.replaceChildren(h('strong', { text: err.message }), err.detail ? h('pre', { class: 'mono', text: err.detail }) : null);
    }
  }

  _render(data) {
    const settings = data.settings ?? {};
    this.summary.replaceChildren(
      levelBadge(data.level),
      h('span', {
        class: 'muted',
        text: ` ${LEVEL_HINT[data.level]?.() ?? ''} ${t('autovacuum_freeze_max_age: {xid}, autovacuum_multixact_freeze_max_age: {mxid}, vacuum_failsafe_age: {failsafe}', {
          xid: age(Number(settings.autovacuum_freeze_max_age)),
          mxid: age(Number(settings.autovacuum_multixact_freeze_max_age)),
          failsafe: age(Number(settings.vacuum_failsafe_age)),
        })}`,
      }),
    );
    this.databases.replaceChildren(
      table(
        [t('Database'), t('XID age (datfrozenxid)'), t('MultiXact age (datminmxid)'), t('Level'), ''],
        data.databases.map((db) =>
          h(
            'tr',
            { class: `wrap-row-${db.level}` },
            h('td', { text: db.is_template ? `${db.datname} (${t('template')})` : db.datname }),
            h('td', {}, ageBar(db.xid, data.limit)),
            h('td', {}, ageBar(db.mxid, data.limit)),
            h('td', {}, levelBadge(db.level)),
            h(
              'td',
              {},
              db.allow_connections ?
                h('button', { class: 'btn btn-small', type: 'button', text: t('Oldest tables …'), on: { click: () => this._oldestTables(db.datname) } }) :
                null,
            ),
          ),
        ),
      ),
    );
    this._renderBlockers(data);
  }

  _renderBlockers(data) {
    const freezeMax = Number(data.settings?.autovacuum_freeze_max_age ?? 0);
    const old = (row) => (freezeMax && blockerAge(row) > freezeMax ? 'wrap-row-warning' : '');
    const parts = [h('p', { class: 'field-hint', text: t('VACUUM cannot freeze rows newer than the oldest of these – they keep the ages above from going down.') })];
    const section = (title, rows, header, render) => {
      if (rows === null || rows === undefined) return; // no privilege: left out
      parts.push(h('h4', { class: 'wrap-subheading', text: title }));
      parts.push(rows.length ? table(header, rows.map(render)) : h('p', { class: 'muted', text: t('None.') }));
    };
    section(
      t('Running anti-wraparound vacuums'),
      data.vacuums,
      ['PID', t('Database'), t('Running for'), t('Query')],
      (row) =>
        h(
          'tr',
          { class: 'wrap-row-forced' },
          h('td', { text: String(row.pid) }),
          h('td', { text: row.datname ?? '' }),
          h('td', { text: duration(row.seconds) }),
          h('td', {}, h('code', { class: 'query-snippet', text: row.query ?? '' })),
        ),
    );
    section(
      t('Transactions with an XID or snapshot'),
      data.transactions,
      ['PID', t('User'), t('Database'), t('Application'), t('State'), t('Transaction since'), t('XID age'), t('xmin age'), t('Query'), ''],
      (row) =>
        h(
          'tr',
          { class: old(row) },
          h('td', { text: String(row.pid) }),
          h('td', { text: row.username ?? '' }),
          h('td', { text: row.datname ?? '' }),
          h('td', { text: row.application_name || row.backend_type || '' }),
          h('td', { text: row.state ?? '' }),
          h('td', { text: duration(row.xact_seconds) }),
          h('td', { class: 'num', text: age(row.xid_age) }),
          h('td', { class: 'num', text: age(row.xmin_age) }),
          h('td', {}, h('code', { class: 'query-snippet', title: row.query ?? '', text: (row.query ?? '').replaceAll(/\s+/g, ' ') })),
          h(
            'td',
            {},
            row.backend_type === 'client backend' && can('monitor.terminate', { connId: this.connId }) ?
              h('button', { class: 'btn btn-small btn-danger-outline', type: 'button', text: t('Terminate'), on: { click: () => this._terminate(row) } }) :
              null,
          ),
        ),
    );
    section(
      t('Prepared transactions'),
      data.prepared,
      [t('GID'), t('Database'), t('Owner'), t('Prepared'), t('XID age'), ''],
      (row) =>
        h(
          'tr',
          { class: old(row) },
          h('td', { class: 'mono', text: row.gid }),
          h('td', { text: row.datname }),
          h('td', { text: row.owner }),
          h('td', { text: `${new Date(row.prepared).toLocaleString(locale)} (${duration(row.prepared_seconds)})` }),
          h('td', { class: 'num', text: age(row.xid_age) }),
          h(
            'td',
            {},
            can('monitor.repair', { connId: this.connId }) ?
              h('button', { class: 'btn btn-small btn-danger-outline', type: 'button', text: t('ROLLBACK PREPARED …'), on: { click: () => this._rollback(row) } }) :
              null,
          ),
        ),
    );
    section(
      t('Replication slots'),
      data.slots,
      [t('Slot'), t('Type'), t('Database'), t('Active'), t('xmin age'), t('catalog_xmin age'), t('WAL'), ''],
      (row) =>
        h(
          'tr',
          { class: old(row) },
          h('td', { class: 'mono', text: row.slot_name }),
          h('td', { text: row.slot_type }),
          h('td', { text: row.datname ?? '' }),
          h('td', { text: row.active ? t('yes') : t('no') }),
          h('td', { class: 'num', text: age(row.xmin_age) }),
          h('td', { class: 'num', text: age(row.catalog_xmin_age) }),
          h('td', { text: row.wal_status ?? '' }),
          h(
            'td',
            {},
            can('monitor.repair', { connId: this.connId }) ?
              h('button', { class: 'btn btn-small btn-danger-outline', type: 'button', text: t('Delete slot …'), on: { click: () => this._dropSlot(row) } }) :
              null,
          ),
        ),
    );
    this.blockers.replaceChildren(...parts);
  }

  /** Global settings (read-only); tables can override them (table dialog, section Autovacuum). */
  _renderSettings(settings) {
    this.settings.replaceChildren(
      h('p', { class: 'field-hint', text: t('Server-wide values from pg_settings; tables can override most of them with storage parameters (table properties, section Autovacuum).') }),
      table(
        [t('Setting'), t('Value'), t('Source'), t('Description')],
        settings.map((setting) =>
          h(
            'tr',
            {},
            h('td', { class: 'mono', text: setting.name }),
            h('td', { class: 'mono', text: setting.unit ? `${setting.setting} ${setting.unit}` : setting.setting }),
            h('td', { class: setting.source === 'default' ? 'muted' : '', text: setting.source }),
            h('td', { class: 'muted', text: setting.description ?? '' }),
          ),
        ),
      ),
    );
  }

  async _terminate(row) {
    const target = { pid: row.pid, user: row.username ?? '?', db: row.datname ?? '?' };
    const ok = await confirmDialog({
      title: t('Terminate connection'),
      message: t('Really terminate connection {pid} ({user}@{db})? Open transactions will be rolled back.', target),
      confirmLabel: t('Terminate'),
      danger: true,
    });
    if (!ok) return;
    try {
      await api.post(`/api/connections/${this.connId}/pids/${row.pid}/cancel`, { terminate: true }, { toast: false });
      showToast(t('Connection {pid} terminated', target), { type: 'success' });
    } catch (err) {
      showToast(err.message, { type: 'error', detail: err.detail });
    }
    this.refresh();
  }

  async _confirmed(url, body, title, message, confirmLabel, done) {
    let sql;
    try {
      sql = (await api.post(url, { ...body, preview: true }, { toast: false })).sql.join(';\n');
    } catch (err) {
      showToast(err.message, { type: 'error', detail: err.detail });
      return;
    }
    const ok = await confirmDialog({ title, message: `${message}\n\n${sql};`, confirmLabel, danger: true });
    if (!ok) return;
    try {
      await api.post(url, body, { toast: false });
      showToast(done, { type: 'success' });
    } catch (err) {
      showToast(err.message, { type: 'error', detail: err.detail });
    }
    this.refresh();
  }

  _rollback(row) {
    return this._confirmed(
      `${databasePath({ connId: this.connId, dbname: row.datname })}/prepared/rollback`,
      { gid: row.gid },
      t('ROLLBACK PREPARED'),
      t('Roll back the prepared transaction “{gid}”? Its changes are lost; a transaction manager that still wants to commit it will fail.', { gid: row.gid }),
      t('Roll back'),
      t('Prepared transaction “{gid}” rolled back', { gid: row.gid }),
    );
  }

  _dropSlot(row) {
    return this._confirmed(
      `/api/connections/${this.connId}/replication-slots/drop`,
      { slot: row.slot_name },
      t('Delete replication slot'),
      t('Delete the replication slot “{slot}”? The replica or subscriber using it loses its position and has to be rebuilt (or its subscription re-synchronized).', { slot: row.slot_name }),
      t('Delete slot'),
      t('Replication slot “{slot}” deleted', { slot: row.slot_name }),
    );
  }

  /** Dialog: tables of a database with the oldest unfrozen IDs, VACUUM (FREEZE) for one. */
  _oldestTables(dbname) {
    const context = { connId: this.connId, dbname };
    const status = statusBox();
    const tbody = h('tbody');
    const load = async () => {
      try {
        const data = await api.get(`${databasePath(context)}/maintenance/frozen`, { toast: false });
        status.hide();
        tbody.replaceChildren(
          ...data.tables.map((row) =>
            h(
              'tr',
              { class: `wrap-row-${row.level}` },
              h('td', { class: 'mono', text: `${row.schema}.${row.name}` }),
              h('td', { class: 'num', text: age(row.xid_age) }),
              h('td', { class: 'num', text: age(row.mxid_age) }),
              h('td', { class: 'num', text: formatBytes(row.size_bytes) }),
              h('td', { text: lastVacuum(row) }),
              h('td', {}, levelBadge(row.level)),
              h(
                'td',
                {},
                h('button', {
                  class: 'btn btn-small',
                  type: 'button',
                  text: t('VACUUM (FREEZE) …'),
                  on: {
                    click: () =>
                      openMaintenance({
                        context,
                        command: 'vacuum',
                        target: { tables: [[row.schema, row.name]] },
                        label: t('Table {name}', { name: `${row.schema}.${row.name}` }),
                        preset: { freeze: true },
                        onDone: load,
                      }),
                  },
                }),
              ),
            ),
          ),
        );
      } catch (err) {
        status.show('error', err.message, err.detail);
      }
    };
    openDialog({
      title: t('Oldest tables – {dbname}', { dbname }),
      className: 'dialog-index-overview',
      body: h(
        'div',
        { class: 'form-grid index-overview' },
        h('p', { class: 'field-hint', text: t('The tables with the oldest unfrozen transaction IDs (the TOAST table counts too). Autovacuum freezes them first; VACUUM (FREEZE) does it now.') }),
        status.element,
        h(
          'div',
          { class: 'index-overview-scroll' },
          h(
            'table',
            {},
            h('thead', {}, h('tr', {}, ...[t('Table'), t('XID age'), t('MultiXact age'), t('Size'), t('Last vacuum'), t('Level'), ''].map((text) => h('th', { text })))),
            tbody,
          ),
        ),
      ),
      buttons: [{ label: t('Refresh'), action: () => load() }, { label: t('Close') }],
    });
    load();
  }
}

function lastVacuum(row) {
  const times = [row.last_vacuum, row.last_autovacuum].filter(Boolean).map((value) => Date.parse(value));
  return times.length ? new Date(Math.max(...times)).toLocaleString(locale) : t('never');
}

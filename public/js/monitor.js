// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Server monitoring dashboard: sessions (pg_stat_activity), database
// statistics (pg_stat_database), cancel/terminate backends, running
// maintenance with progress (maintenance-progress.js), transaction ID
// wraparound (wraparound.js).

import { TabulatorFull as Tabulator } from '../vendor/tabulator/tabulator_esm.min.js';
import { api } from './api.js';
import { can } from './auth.js';
import { confirmDialog } from './dialog.js';
import { h } from './dom.js';
import { formatBytes, formatDecimal, formatNumber } from './format.js';
import { showToast } from './toast.js';
import { getTabs, registerAction } from './workspace.js';
import { locale, t } from './i18n.js';
import { ProgressSection } from './maintenance-progress.js';
import { WraparoundSection } from './wraparound.js';

const WRAPAROUND_INTERVAL_MS = 30000;

const INTERVALS = [
  [0, t('Off')],
  [2, '2 s'],
  [5, '5 s'],
  [10, '10 s'],
  [30, '30 s'],
];

/** Open (or activate) the monitoring tab of a server. */
export function openMonitor({ connId, name }) {
  const tabs = getTabs();
  return tabs.open({
    id: `monitor:${connId}`,
    title: t('Monitoring – {name}', { name: name ?? connId }),
    render: (panel, tab) => {
      tab.data.view = new MonitorView(panel, connId);
    },
    onActivate: (tab) => tab.data.view?.resume(),
    onClose: (tab) => tab.data.view?.destroy(),
  });
}

function formatDuration(seconds) {
  if (seconds === null || seconds === undefined) return '';
  if (seconds < 1) return `${Math.round(seconds * 1000)} ms`;
  if (seconds < 60) return `${formatDecimal(seconds)} s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes} min ${Math.floor(seconds % 60)} s`;
  return `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
}

class MonitorView {
  constructor(panel, connId) {
    this.panel = panel;
    this.connId = connId;
    this.interval = 5;
    this.hideIdle = true;
    this.hideBackground = true;
    this.timer = null;
    this.loading = false;
    this.previous = null;
    this.destroyed = false;

    const intervalSelect = h(
      'select',
      {
        'aria-label': t('Refresh interval'),
        on: {
          change: (event) => {
            this.interval = Number(event.target.value);
            this._schedule();
          },
        },
      },
      INTERVALS.map(([value, label]) => h('option', { value: String(value), text: label, selected: value === this.interval })),
    );
    const checkbox = (label, checked, onChange) =>
      h(
        'label',
        { class: 'checkbox-inline' },
        h('input', { type: 'checkbox', checked, on: { change: (event) => onChange(event.target.checked) } }),
        h('span', { text: label }),
      );

    this.updated = h('span', { class: 'grid-info', role: 'status' });
    const toolbar = h(
      'div',
      { class: 'grid-toolbar' },
      h(
        'button',
        {
          class: 'btn',
          type: 'button',
          text: t('⟳ Refresh'),
          on: {
            click: () => {
              this.forceWraparound = true;
              this.refresh();
            },
          },
        },
      ),
      h('label', { class: 'checkbox-inline' }, h('span', { text: t('Interval') }), intervalSelect),
      checkbox(t('Hide idle'), this.hideIdle, (value) => {
        this.hideIdle = value;
        this._renderActivity();
      }),
      checkbox(t('Hide background processes'), this.hideBackground, (value) => {
        this.hideBackground = value;
        this._renderActivity();
      }),
      h('span', { class: 'spacer' }),
      this.updated,
    );

    this.cards = h('div', { class: 'monitor-cards' });
    this.serverInfo = h('p', { class: 'monitor-server muted' });
    this.activityHost = h('div', { class: 'result-grid monitor-activity' });
    this.databaseHost = h('div', { class: 'result-grid monitor-databases' });
    this.error = h('div', { class: 'result-error', role: 'alert', hidden: true });
    this.wraparoundHost = h('div', { class: 'monitor-wraparound' });
    this.progressHost = h('div', { class: 'monitor-progress' });

    panel.classList.add('monitor');
    panel.append(
      toolbar,
      h(
        'div',
        { class: 'monitor-body' },
        this.error,
        this.cards,
        this.serverInfo,
        this.progressHost,
        h('h3', { class: 'monitor-heading', text: t('Sessions') }),
        this.activityHost,
        h('h3', { class: 'monitor-heading', text: t('Databases') }),
        this.databaseHost,
        this.wraparoundHost,
      ),
    );
    this.wraparound = new WraparoundSection(this.wraparoundHost, connId);
    this.progress = new ProgressSection(this.progressHost, connId, () => this.refresh());
    this.wraparoundAt = 0;

    this.activityGrid = new Tabulator(this.activityHost, {
      data: [],
      index: 'pid',
      layout: 'fitData',
      height: '320px',
      placeholder: t('No sessions'),
      columns: this._activityColumns(),
    });
    this.databaseGrid = new Tabulator(this.databaseHost, {
      data: [],
      index: 'datname',
      layout: 'fitData',
      placeholder: t('No data'),
      columns: [
        { title: t('Database'), field: 'datname' },
        { title: t('Connections'), field: 'numbackends', hozAlign: 'right' },
        { title: t('Commits'), field: 'xact_commit', hozAlign: 'right', formatter: (c) => formatNumber(c.getValue()) },
        { title: t('Rollbacks'), field: 'xact_rollback', hozAlign: 'right', formatter: (c) => formatNumber(c.getValue()) },
        {
          title: t('Cache hit'),
          field: 'cache_hit_ratio',
          hozAlign: 'right',
          formatter: (c) => (c.getValue() === null ? '–' : `${formatDecimal(c.getValue(), 2)} %`),
        },
        { title: t('Deadlocks'), field: 'deadlocks', hozAlign: 'right' },
        { title: t('Temp data'), field: 'temp_bytes', hozAlign: 'right', formatter: (c) => formatBytes(c.getValue()) },
        {
          title: t('Statistics since'),
          field: 'stats_reset',
          formatter: (c) => (c.getValue() ? new Date(c.getValue()).toLocaleString(locale) : '–'),
        },
      ],
    });

    this.refresh();
  }

  destroy() {
    this.destroyed = true;
    clearTimeout(this.timer);
    this.activityGrid.destroy();
    this.databaseGrid.destroy();
  }

  /** Called when the tab becomes active again. */
  resume() {
    if (!this.timer && this.interval) this.refresh();
  }

  async refresh() {
    clearTimeout(this.timer);
    this.timer = null;
    if (this.destroyed || this.loading) return;
    this.loading = true;
    try {
      const stats = await api.get(`/api/connections/${this.connId}/stats`, { toast: false });
      this.error.hidden = true;
      this._render(stats);
      // ages change slowly: at most every 30 s (or on the refresh button)
      if (Date.now() - this.wraparoundAt > WRAPAROUND_INTERVAL_MS || this.forceWraparound) {
        this.wraparoundAt = Date.now();
        this.forceWraparound = false;
        await this.wraparound.refresh();
      }
    } catch (err) {
      this.error.hidden = false;
      this.error.replaceChildren(
        h('strong', { text: t('Statistics not available: {message}', { message: err.message }) }),
        err.detail ? h('pre', { class: 'mono', text: err.detail }) : null,
      );
    } finally {
      this.loading = false;
      this._schedule();
    }
  }

  _schedule() {
    clearTimeout(this.timer);
    this.timer = null;
    // Pause while the tab is not visible; resume() restarts on activation
    if (this.destroyed || !this.interval || this.panel.hidden) return;
    this.timer = setTimeout(() => this.refresh(), this.interval * 1000);
  }

  _render(stats) {
    const now = performance.now();
    const totals = stats.totals;
    let tps = null;
    let rollbacks = null;
    if (this.previous) {
      const seconds = (now - this.previous.at) / 1000;
      const commits = totals.xact_commit - this.previous.totals.xact_commit;
      const aborted = totals.xact_rollback - this.previous.totals.xact_rollback;
      if (seconds > 0) {
        tps = (commits + aborted) / seconds;
        rollbacks = aborted / seconds;
      }
    }
    this.previous = { at: now, totals };
    this.stats = stats;

    const states = totals.sessions_by_state ?? {};
    const card = (label, value, hint, tone = '') =>
      h('div', { class: `monitor-card ${tone}`.trim(), title: hint ?? '' }, h('span', { class: 'monitor-card-value', text: value }), h('span', { class: 'monitor-card-label', text: label }));
    const usage = stats.server.connections / stats.server.max_connections;
    this.cards.replaceChildren(
      card(t('Connections'), `${stats.server.connections} / ${stats.server.max_connections}`, t('Client connections / max_connections'), usage > 0.8 ? 'warn' : ''),
      card(t('Active'), String(states.active ?? 0), t('Sessions in state active')),
      card(t('Idle in transaction'), String((states['idle in transaction'] ?? 0) + (states['idle in transaction (aborted)'] ?? 0)), t('Open transactions without a running query'), states['idle in transaction'] ? 'warn' : ''),
      card(t('Blocked'), String(totals.waiting), t('Sessions waiting for locks held by others'), totals.waiting ? 'warn' : ''),
      card(t('Transactions/s'), tps === null ? '…' : formatDecimal(tps), t('Commits + rollbacks per second (all databases)')),
      card(t('Rollbacks/s'), rollbacks === null ? '…' : formatDecimal(rollbacks), t('Rollbacks per second')),
      card(t('Cache hit'), totals.cache_hit_ratio === null ? '–' : `${formatDecimal(totals.cache_hit_ratio, 2)} %`, t('Share of blocks read from shared buffers'), totals.cache_hit_ratio !== null && totals.cache_hit_ratio < 90 ? 'warn' : ''),
    );
    this.serverInfo.textContent = t('{version} · started {time}', {
      version: stats.server.version,
      time: new Date(stats.server.started_at).toLocaleString(locale),
    });
    this.updated.textContent = t('As of {time}', { time: new Date().toLocaleTimeString(locale) });

    this._renderActivity();
    this.progress.render(stats.maintenance);
    this.databaseGrid.replaceData(stats.databases);
  }

  _renderActivity() {
    if (!this.stats) return;
    const rows = this.stats.activity.filter(
      (s) =>
        !(this.hideIdle && s.state === 'idle') &&
        !(this.hideBackground && s.backend_type && s.backend_type !== 'client backend'),
    );
    this.activityGrid.replaceData(rows);
  }

  _activityColumns() {
    const text = (cell) => h('span', { text: cell.getValue() ?? '' });
    return [
      { title: 'PID', field: 'pid', hozAlign: 'right', frozen: true },
      {
        title: t('Actions'),
        field: 'pid',
        headerSort: false,
        frozen: true,
        formatter: (cell) => this._actions(cell.getRow().getData()),
      },
      {
        title: t('State'),
        field: 'state',
        formatter: (cell) => {
          const state = cell.getValue() ?? '';
          return h('span', { class: `state-badge state-${state.replaceAll(/[^a-z]+/g, '-')}`, text: state || '–' });
        },
      },
      { title: t('Duration'), field: 'query_seconds', hozAlign: 'right', sorter: 'number', formatter: (c) => formatDuration(c.getValue()) },
      { title: t('User'), field: 'username', formatter: text },
      { title: t('Database'), field: 'datname', formatter: text },
      {
        title: t('Application'),
        field: 'application_name',
        formatter: (cell) =>
          h('span', { class: cell.getRow().getData().is_gagnastjori ? 'app-self' : '', text: cell.getValue() ?? '' }),
      },
      { title: t('Client'), field: 'client_addr', formatter: text },
      {
        title: t('Waiting for'),
        field: 'wait_event',
        formatter: (cell) => {
          const data = cell.getRow().getData();
          return h('span', { text: data.wait_event ? `${data.wait_event_type}: ${data.wait_event}` : '' });
        },
      },
      {
        title: t('Blocked by'),
        field: 'blocked_by',
        formatter: (cell) => h('span', { class: cell.getValue()?.length ? 'blocked' : '', text: (cell.getValue() ?? []).join(', ') }),
      },
      {
        title: t('Query'),
        field: 'query',
        maxWidth: 600,
        tooltip: (_event, cell) => cell.getValue() ?? '',
        formatter: (cell) => h('code', { class: 'query-snippet', text: (cell.getValue() ?? '').replaceAll(/\s+/g, ' ') }),
      },
      { title: t('Type'), field: 'backend_type', formatter: text },
    ];
  }

  _actions(session) {
    if (session.backend_type && session.backend_type !== 'client backend') return '';
    const button = (label, terminate) =>
      h('button', {
        class: `btn btn-small${terminate ? ' btn-danger-outline' : ''}`,
        type: 'button',
        text: label,
        on: {
          click: (event) => {
            event.stopPropagation();
            this._signal(session, terminate);
          },
        },
      });
    return h(
      'span',
      { class: 'row-actions' },
      can('monitor.cancel', { connId: this.connId }) ? button(t('Cancel'), false) : null,
      can('monitor.terminate', { connId: this.connId }) ? button(t('Terminate'), true) : null,
    );
  }

  async _signal(session, terminate) {
    const what = terminate ? t('Terminate connection') : t('Cancel query');
    const target = { pid: session.pid, user: session.username ?? '?', db: session.datname ?? '?' };
    const ok = await confirmDialog({
      title: what,
      message: terminate ?
        t('Really terminate connection {pid} ({user}@{db})? Open transactions will be rolled back.', target) :
        t('Cancel the running query of session {pid} ({user}@{db})?', target),
      confirmLabel: terminate ? t('Terminate') : t('Cancel query'),
      danger: true,
    });
    if (!ok) return;
    try {
      await api.post(`/api/connections/${this.connId}/pids/${session.pid}/cancel`, { terminate }, { toast: false });
      showToast(terminate ? t('Connection {pid} terminated', target) : t('Query of {pid} cancelled', target), { type: 'success' });
    } catch (err) {
      showToast(t('{action} failed: {message}', { action: what, message: err.message }), { type: 'error', detail: err.detail });
    }
    this.refresh();
  }
}

registerAction('monitor', openMonitor);

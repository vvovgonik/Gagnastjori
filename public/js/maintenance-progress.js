// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// "Running maintenance" in the server monitor (stats.maintenance of
// GET .../stats, Service::Progress): VACUUM, ANALYZE, CREATE INDEX /
// REINDEX, CLUSTER / VACUUM FULL / REPACK of all sessions - started here,
// by autovacuum or by other clients - with phase and progress; anti-
// wraparound vacuums are highlighted. Cancelling uses pg_cancel_backend.

import { api } from './api.js';
import { confirmDialog } from './dialog.js';
import { h } from './dom.js';
import { formatCount, formatDecimal } from './format.js';
import { t } from './i18n.js';
import { showToast } from './toast.js';

const STARTED_BY = {
  manual: () => t('manual'),
  autovacuum: () => t('autovacuum'),
  autovacuum_wraparound: () => t('anti-wraparound'),
};

const UNITS = { blocks: () => t('blocks'), tuples: () => t('rows') };

const DETAILS = {
  indexes: () => t('indexes'),
  index_vacuums: () => t('index passes'),
  child_tables: () => t('child tables'),
  extended_statistics: () => t('extended statistics'),
  lockers: () => t('waiting for transactions'),
  partitions: () => t('partitions'),
  tuples_scanned: () => t('rows read'),
  tuples_written: () => t('rows written'),
  indexes_rebuilt: () => t('indexes rebuilt'),
};

function duration(seconds) {
  if (seconds === null || seconds === undefined) return '–';
  if (seconds < 60) return `${formatDecimal(seconds)} s`;
  const minutes = Math.floor(seconds / 60);
  return minutes < 60 ? `${minutes} min ${Math.floor(seconds % 60)} s` : `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
}

function progressCell(entry) {
  if (entry.percent === null || entry.percent === undefined) return h('span', { class: 'muted', text: entry.done ? `${formatCount(entry.done)} ${UNITS[entry.unit]?.() ?? ''}` : '–' });
  const fill = h('div', { class: `wrap-bar-fill ${entry.wraparound ? 'wrap-level-warning' : ''}`.trim() });
  fill.style.width = `${Math.min(100, entry.percent)}%`; // CSSOM: the CSP allows no style attributes
  return h(
    'div',
    { class: 'wrap-bar-cell' },
    h('div', { class: 'wrap-bar' }, fill),
    h('span', { class: 'wrap-bar-text', text: `${formatDecimal(entry.percent)} % · ${formatCount(entry.done)} / ${formatCount(entry.total)} ${UNITS[entry.unit]?.() ?? ''}` }),
  );
}

function details(entry) {
  const parts = (entry.details ?? []).map(([label, done, total]) => `${DETAILS[label]?.() ?? label}: ${formatCount(done)}${total === null ? '' : ` / ${formatCount(total)}`}`);
  if (entry.mode) parts.unshift(t('mode: {mode}', { mode: entry.mode }));
  if (entry.delay_ms) parts.push(t('cost delay: {time}', { time: duration(entry.delay_ms / 1000) }));
  return parts.join(' · ');
}

export class ProgressSection {
  /**
   * @param {HTMLElement} host
   * @param {number|string} connId
   * @param {() => void} onChange  after a cancel (refresh the monitor)
   */
  constructor(host, connId, onChange) {
    this.connId = connId;
    this.onChange = onChange;
    this.body = h('div');
    host.append(h('h3', { class: 'monitor-heading', text: t('Running maintenance') }), this.body);
  }

  /** @param {Array<object>|null|undefined} entries  stats.maintenance */
  render(entries) {
    if (entries === null || entries === undefined) {
      this.body.replaceChildren(h('p', { class: 'muted', text: t('The progress of running maintenance is not available.') }));
      return;
    }
    if (!entries.length) {
      this.body.replaceChildren(h('p', { class: 'muted', text: t('No maintenance running.') }));
      return;
    }
    const header = ['PID', t('Command'), t('Started by'), t('Database'), t('Object'), t('Phase'), t('Progress'), t('Details'), t('Running for'), ''];
    this.body.replaceChildren(
      h(
        'div',
        { class: 'wrap-table-scroll' },
        h(
          'table',
          { class: 'wrap-table' },
          h('thead', {}, h('tr', {}, ...header.map((text) => h('th', { text })))),
          h(
            'tbody',
            {},
            ...entries.map((entry) =>
              h(
                'tr',
                { class: entry.wraparound ? 'wrap-row-warning' : '' },
                h('td', { text: String(entry.pid) }),
                h('td', { class: 'mono', text: entry.command ?? '' }),
                h('td', {}, h('span', { class: `wrap-level ${entry.wraparound ? 'wrap-level-warning' : entry.started_by === 'manual' ? 'wrap-level-normal' : 'wrap-level-forced'}`, text: STARTED_BY[entry.started_by]?.() ?? entry.started_by })),
                h('td', { text: entry.datname ?? '' }),
                h('td', { class: 'mono', title: entry.query ?? '', text: entry.relation ? [entry.relation, entry.index].filter(Boolean).join(' · ') : (entry.query ?? '').replaceAll(/\s+/g, ' ') }),
                h('td', { text: entry.phase ?? '' }),
                h('td', {}, progressCell(entry)),
                h('td', { class: 'muted', text: details(entry) }),
                h('td', { class: 'num', text: duration(entry.seconds) }),
                h('td', {}, h('button', { class: 'btn btn-small', type: 'button', text: t('Cancel'), on: { click: () => this._cancel(entry) } })),
              ),
            ),
          ),
        ),
      ),
    );
  }

  async _cancel(entry) {
    const ok = await confirmDialog({
      title: t('Cancel maintenance'),
      message: [
        t('Cancel {command} of session {pid}? The work done so far is lost.', { command: entry.command, pid: entry.pid }),
        entry.wraparound ? t('An anti-wraparound vacuum starts again soon – PostgreSQL needs it to prevent wraparound.') : null,
        entry.started_by === 'autovacuum' ? t('Autovacuum starts it again later.') : null,
      ]
        .filter(Boolean)
        .join('\n\n'),
      confirmLabel: t('Cancel query'),
      danger: true,
    });
    if (!ok) return;
    try {
      await api.post(`/api/connections/${this.connId}/pids/${entry.pid}/cancel`, { terminate: false }, { toast: false });
      showToast(t('Query of {pid} cancelled', { pid: entry.pid }), { type: 'success' });
    } catch (err) {
      showToast(err.message, { type: 'error', detail: err.detail });
    }
    this.onChange?.();
  }
}

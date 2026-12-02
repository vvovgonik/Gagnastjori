// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Server log tab (GET .../log, .../log/files, .../log/files/:name,
// POST .../log/rotate; Controller::ServerLog): log settings with hints from
// the PostgreSQL documentation, the files of the log directory, the end of
// a file loaded block by block (older blocks on demand, new lines while
// following), filters by severity and text, csvlog/jsonlog as a table.
// Logs may hold sensitive data - the tab says so.

import { api } from './api.js';
import { can } from './auth.js';
import { confirmDialog } from './dialog.js';
import { h } from './dom.js';
import { formatBytes } from './format.js';
import { locale, t, tn } from './i18n.js';
import { filterEntries, logEntries } from './log-parse.js';
import { showToast } from './toast.js';
import { getTabs, registerAction } from './workspace.js';

const FOLLOW_INTERVAL_MS = 5000;
const MAX_TEXT = 4 * 1024 * 1024; // characters kept in the tab; older ones go first

const HINTS = {
  sensitive: () => t('Server logs can contain sensitive data – passwords of DDL statements, row values in error messages, query texts.'),
  no_collector: () =>
    t('logging_collector is off: the server writes to stderr, which the service manager or a redirect handles. PostgreSQL rotates nothing and there are no files in log_directory to read here.'),
  no_rotation: () => t('log_rotation_age and log_rotation_size are 0: the log file is never rotated automatically.'),
  not_deleted: () =>
    t('PostgreSQL does not delete old log files. Use a cyclic log_filename (e.g. postgresql-%a.log) with log_truncate_on_rotation = on, or remove old files with an external tool (logrotate, cron).'),
  other_destination: () => t('log_destination writes to syslog or the event log only – there are no log files to read here.'),
  all_statements: () => t('Every (changing) statement is logged (log_statement or log_min_duration_statement = 0): large logs, and the statements may contain sensitive data.'),
};

const SETTINGS = [
  'logging_collector', 'log_destination', 'log_directory', 'log_filename', 'log_rotation_age', 'log_rotation_size',
  'log_truncate_on_rotation', 'log_min_messages', 'log_min_error_statement', 'log_min_duration_statement',
  'log_statement', 'log_autovacuum_min_duration', 'log_line_prefix', 'lc_messages',
];

/** Open (or activate) the server log tab of a connection. */
export function openServerLog({ connId, name }) {
  return getTabs().open({
    id: `server-log:${connId}`,
    title: t('Server log – {name}', { name: name ?? connId }),
    render: (panel, tab) => {
      tab.data.view = new LogView(panel, connId);
    },
    onActivate: (tab) => tab.data.view?.resume(),
    onClose: (tab) => tab.data.view?.destroy(),
  });
}

class LogView {
  constructor(panel, connId) {
    this.panel = panel;
    this.connId = connId;
    this.base = `/api/connections/${connId}/log`;
    this.file = null; // {name, format, size, start, end, text}
    this.timer = null;
    this.destroyed = false;

    this.fileSelect = h('select', { 'aria-label': t('Log file'), on: { change: () => this._open(this.fileSelect.value) } });
    this.severity = h(
      'select',
      { 'aria-label': t('Severity'), on: { change: () => this._render() } },
      h('option', { value: '', text: t('All messages') }),
      h('option', { value: 'WARNING', text: t('Warnings and worse') }),
      h('option', { value: 'ERROR', text: t('Errors and worse') }),
    );
    this.search = h('input', { type: 'search', placeholder: t('Filter text'), 'aria-label': t('Filter text'), on: { input: () => this._render() } });
    this.follow = h('input', { type: 'checkbox', on: { change: () => this._schedule() } });
    this.olderButton = h('button', { class: 'btn', type: 'button', text: t('Load older'), disabled: true, on: { click: () => this._older() } });
    this.rotateButton = h('button', { class: 'btn', type: 'button', text: t('Rotate log …'), hidden: true, on: { click: () => this._rotate() } });
    this.info = h('span', { class: 'grid-info', role: 'status' });
    const toolbar = h(
      'div',
      { class: 'grid-toolbar' },
      h('button', { class: 'btn', type: 'button', text: t('⟳ Refresh'), on: { click: () => this.refresh() } }),
      this.fileSelect,
      this.olderButton,
      h('label', { class: 'checkbox-inline' }, this.follow, h('span', { text: t('Follow') })),
      this.severity,
      this.search,
      this.rotateButton,
      h('span', { class: 'spacer' }),
      this.info,
    );
    this.settings = h('details', { class: 'log-settings' });
    this.notice = h('div', { class: 'log-notice', hidden: true });
    this.output = h('div', { class: 'log-output mono', role: 'log' });
    panel.classList.add('server-log');
    panel.append(toolbar, this.settings, this.notice, this.output);
    this.refresh();
  }

  destroy() {
    this.destroyed = true;
    clearTimeout(this.timer);
  }

  resume() {
    this._schedule();
  }

  async refresh() {
    try {
      this.state = await api.get(this.base, { toast: false });
    } catch (err) {
      this._notice(err.message, err.detail);
      return;
    }
    this._renderSettings();
    this.rotateButton.hidden = !this.state.privileges.rotate || !can('serverlog.rotate', { connId: this.connId });
    if (!this.state.privileges.list) {
      this._notice(t('Your role may not list the log files: that needs superuser or pg_monitor (pg_ls_logdir).'));
      return;
    }
    let files;
    try {
      files = await api.get(`${this.base}/files`, { toast: false });
    } catch (err) {
      this._notice(err.message, [err.detail, err.hint].filter(Boolean).join('\n'));
      return;
    }
    if (!files.files.length) {
      this._notice(files.missing ? t('There is no log directory (log_directory) – see the notes on the settings above.') : t('The log directory is empty.'));
      this.fileSelect.replaceChildren();
      return;
    }
    if (!this.state.privileges.read) {
      this._notice(t('Your role may list but not read the log files: that needs superuser, pg_read_server_files or EXECUTE on pg_read_binary_file.'));
    } else {
      this.notice.hidden = true;
    }
    const current = this.file?.name ?? this._currentName(files.files);
    this.fileSelect.replaceChildren(
      ...files.files.map((file) =>
        h('option', {
          value: file.name,
          selected: file.name === current,
          text: `${file.name} – ${formatBytes(file.size)} – ${new Date(file.modified).toLocaleString(locale)}`,
        }),
      ),
    );
    if (this.state.privileges.read) await this._open(this.fileSelect.value, this.file?.name === this.fileSelect.value);
  }

  /** The file the server writes to now (pg_current_logfile), else the newest. */
  _currentName(files) {
    const current = this.state.current_logfile?.split('/').pop();
    return files.some((file) => file.name === current) ? current : files[0].name;
  }

  _notice(message, detail = null) {
    this.notice.hidden = false;
    this.notice.replaceChildren(h('strong', { text: message }), detail ? h('pre', { class: 'mono', text: detail }) : null);
  }

  _renderSettings() {
    const settings = this.state.settings ?? {};
    const hints = this.state.hints ?? [];
    this.settings.replaceChildren(
      h('summary', { text: tn('Log settings ({n} note)', 'Log settings ({n} notes)', hints.length) }),
      ...hints.map((code) => h('p', { class: code === 'sensitive' ? 'ai-sql-modifying' : 'field-hint', text: HINTS[code]?.() ?? code })),
      h(
        'table',
        { class: 'wrap-table' },
        h(
          'tbody',
          {},
          ...SETTINGS.filter((name) => Object.hasOwn(settings, name)).map((name) =>
            h('tr', {}, h('td', { class: 'mono', text: name }), h('td', { class: 'mono', text: settings[name] })),
          ),
        ),
      ),
      this.state.current_logfile ? h('p', { class: 'field-hint', text: t('Current log file: {file}', { file: this.state.current_logfile }) }) : null,
    );
  }

  /** Load the end of a file (keep = continue a file already shown). */
  async _open(name, keep = false) {
    if (!name) return;
    if (keep && this.file) return this._newer();
    try {
      const block = await api.get(`${this.base}/files/${encodeURIComponent(name)}`, { toast: false });
      this.file = { ...block };
      this._render();
      this.output.scrollTop = this.output.scrollHeight;
    } catch (err) {
      this._notice(err.message, [err.detail, err.hint].filter(Boolean).join('\n'));
    }
    this._schedule();
  }

  async _older() {
    if (!this.file || this.file.start <= 0) return;
    const before = this.output.scrollHeight;
    try {
      const length = Math.min(this.file.start, 256 * 1024);
      const block = await api.get(`${this.base}/files/${encodeURIComponent(this.file.name)}`, {
        query: { offset: this.file.start - length, length },
        toast: false,
      });
      this.file.text = block.text + this.file.text;
      this.file.start = block.start;
      this._render();
      this.output.scrollTop += this.output.scrollHeight - before; // keep the lines in view
    } catch (err) {
      showToast(err.message, { type: 'error', detail: err.detail });
    }
  }

  async _newer() {
    if (!this.file) return;
    try {
      const block = await api.get(`${this.base}/files/${encodeURIComponent(this.file.name)}`, {
        query: { offset: this.file.end },
        toast: false,
      });
      if (block.size < this.file.end) return this._open(this.file.name); // truncated or replaced: start over
      if (block.end === this.file.end) return;
      const atBottom = this.output.scrollTop + this.output.clientHeight >= this.output.scrollHeight - 20;
      this.file.text += block.text;
      this.file.end = block.end;
      this.file.size = block.size;
      if (this.file.text.length > MAX_TEXT) {
        const cut = this.file.text.indexOf('\n', this.file.text.length - MAX_TEXT);
        this.file.start += new TextEncoder().encode(this.file.text.slice(0, cut + 1)).length;
        this.file.text = this.file.text.slice(cut + 1);
      }
      this._render();
      if (atBottom) this.output.scrollTop = this.output.scrollHeight;
    } catch {
      // the next round tries again
    }
  }

  _schedule() {
    clearTimeout(this.timer);
    this.timer = null;
    if (this.destroyed || !this.follow.checked || this.panel.hidden) return;
    this.timer = setTimeout(async () => {
      await this._newer();
      this._schedule();
    }, FOLLOW_INTERVAL_MS);
  }

  _render() {
    if (!this.file) return;
    const entries = filterEntries(logEntries(this.file.format, this.file.text), { minimum: this.severity.value, text: this.search.value });
    const structured = this.file.format !== 'text';
    this.output.replaceChildren(
      ...entries.map((entry) =>
        h(
          'div',
          { class: `log-entry log-${(entry.severity ?? 'none').toLowerCase()}` },
          structured ?
            h(
              'span',
              { class: 'log-meta', text: [entry.time, entry.severity, [entry.user, entry.database].filter(Boolean).join('@'), entry.pid && `[${entry.pid}]`].filter(Boolean).join('  ') },
            ) :
            null,
          h('span', { class: 'log-text', text: entry.text }),
        ),
      ),
    );
    this.olderButton.disabled = this.file.start <= 0;
    this.info.textContent = t('{shown} of {size} shown · {n} entries', {
      shown: formatBytes(this.file.end - this.file.start),
      size: formatBytes(this.file.size),
      n: entries.length,
    });
  }

  async _rotate() {
    const ok = await confirmDialog({
      title: t('Rotate log'),
      message: t('Start a new log file now (pg_rotate_logfile)? The server keeps writing to the new file; the old one stays.'),
      confirmLabel: t('Rotate'),
    });
    if (!ok) return;
    try {
      const answer = await api.post(`${this.base}/rotate`, {}, { toast: false });
      showToast(answer.rotated ? t('Log rotated') : t('Not rotated – logging_collector is off'), { type: answer.rotated ? 'success' : 'info' });
      this.file = null;
      this.refresh();
    } catch (err) {
      showToast(err.message, { type: 'error', detail: [err.detail, err.hint].filter(Boolean).join('\n') });
    }
  }
}

registerAction('server-log', openServerLog);

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Query tool: SQL editor (CodeMirror 6) with result grid (Tabulator).

import * as cm from '../vendor/codemirror.js';
import { TabulatorFull as Tabulator } from '../vendor/tabulator/tabulator_esm.min.js';
import { aiAvailable } from './ai.js';
import { aiPromptFor, explainedRange, explainRequest, indexDialogValues, insertion, replacement, statementChange } from './ai-sql.js';
import { FixView, fixButton } from './ai-fix.js';
import { SqlAssistantPanel } from './ai-sql-panel.js';
import { api, ApiError } from './api.js';
import { formatCell, isNumericType } from './cells.js';
import { showContextMenu } from './contextmenu.js';
import { cspNonce } from './csp.js';
import { openDialog } from './dialog.js';
import { h } from './dom.js';
import { icon } from './icons.js';
import { RowEditor, SELECTION_OPTIONS } from './rowedit.js';
import { showToast } from './toast.js';
import { getTabs, hasAction, registerAction, runAction } from './workspace.js';
import { locale, t, tn } from './i18n.js';

let queryCounter = 0;

// ---- Error highlighting ---------------------------------------------------

// Messages of the backend (Controller::Query) in the user's language
const NOTICES = {
  'Open transaction was rolled back; run COMMIT in the same script to keep changes': t(
    'Open transaction was rolled back; run COMMIT in the same script to keep changes',
  ),
  'The password was sent to PostgreSQL in plain text and may show up in its server log; the role dialog sends a SCRAM-SHA-256 hash instead':
    t('The password was sent to PostgreSQL in plain text and may show up in its server log; the role dialog sends a SCRAM-SHA-256 hash instead'),
};
const ERRORS = {
  'Masked password': [t('Masked password'), t('The statement contains PASSWORD \'***\' from the query history; enter the password again.')],
};

/** The history shows passwords as PASSWORD '***' (see SQLScript::redact_passwords). */
const MASKED_PASSWORD = /\bpassword\s*=?\s*(?:E|U&)?'\*\*\*'/i;

const setErrorMark = cm.StateEffect.define();

const errorMarkField = cm.StateField.define({
  create: () => cm.Decoration.none,
  update(marks, tr) {
    let next = tr.docChanged ? cm.Decoration.none : marks.map(tr.changes);
    for (const effect of tr.effects) {
      if (!effect.is(setErrorMark)) continue;
      next = cm.Decoration.none;
      if (effect.value) {
        const { from, to } = effect.value;
        const line = tr.state.doc.lineAt(from);
        next = cm.Decoration.set([
          cm.Decoration.line({ class: 'cm-error-line' }).range(line.from),
          cm.Decoration.mark({ class: 'cm-error-mark' }).range(from, Math.max(to, from + 1)),
        ]);
      }
    }
    return next;
  },
  provide: (field) => cm.EditorView.decorations.from(field),
});

/** Mark the token at a 0-based document offset and move the cursor there. */
function markError(view, offset) {
  const doc = view.state.doc;
  const from = Math.min(Math.max(offset, 0), Math.max(doc.length - 1, 0));
  const rest = doc.sliceString(from, Math.min(from + 200, doc.length));
  const token = rest.match(/^("[^"]*"|[\w$]+|\S)/u)?.[0] ?? '';
  const to = Math.min(from + Math.max(token.length, 1), doc.length);
  view.dispatch({
    effects: setErrorMark.of(doc.length ? { from, to } : null),
    selection: cm.EditorSelection.cursor(from),
    scrollIntoView: true,
  });
}

function clearError(view) {
  view.dispatch({ effects: setErrorMark.of(null) });
}

// ---- Query tab ---------------------------------------------------------------

/** Status line of a result: rows (or affected rows), duration, statement count. */
function statusText(result) {
  const parts = [];
  if (result.columns.length) {
    parts.push(tn('{n} row', '{n} rows', result.row_count));
  } else if (result.rows_affected !== null && result.rows_affected !== undefined) {
    parts.push(tn('{n} affected', '{n} affected', result.rows_affected));
  }
  parts.push(`${result.duration_ms} ms`);
  if (result.statement_count > 1) parts.push(tn('{n} statement', '{n} statements', result.statement_count));
  return parts.join(' · ');
}

/**
 * Open a query tool tab.
 * @param {{connId: number, dbname: string, sql?: string}} context
 */
export function openQueryTool({ connId, dbname, sql = '' }) {
  queryCounter += 1;
  const tabs = getTabs();
  return tabs.open({
    id: `query-${connId}-${queryCounter}`,
    title: t('Query {number} – {database}', { number: queryCounter, database: dbname }),
    render: (panel, tab) => new QueryTool(panel, tab, { connId, dbname, sql }),
    onClose: (tab) => tab.data.tool?.destroy(),
  });
}

class QueryTool {
  constructor(panel, tab, { connId, dbname, sql }) {
    this.connId = connId;
    this.dbname = dbname;
    this.base = `/api/connections/${connId}/db/${encodeURIComponent(dbname)}`;
    this.running = null;
    this.grid = null;
    this.rowEditor = null;
    this.assistant = null;
    this.aiOrigin = null; // {prompt, sql} of the generated SQL inserted last
    this.fix = null; // error analysis below a failed run (FixView)
    tab.data.tool = this;

    this.runButton = h('button', {
      class: 'btn btn-primary',
      type: 'button',
      title: t('Run (Ctrl+Enter / F5); only the selection if there is one'),
      text: t('▶ Run'),
      on: { click: () => this.run() },
    });
    this.target = h('span', { class: 'query-target', text: dbname, title: t('Database {name}', { name: dbname }) });
    this.status = h('span', { class: 'query-status', role: 'status' });

    const toolbar = h(
      'div',
      { class: 'query-toolbar' },
      this.runButton,
      (this.cancelButton = h('button', {
        class: 'btn btn-danger-outline',
        type: 'button',
        text: t('■ Cancel'),
        title: t('Cancel the running query on the server'),
        hidden: true,
        on: { click: () => this.cancel() },
      })),
      h('button', { class: 'btn', type: 'button', text: t('History'), on: { click: () => this.showHistory() } }),
      aiAvailable() ?
        (this.assistantButton = h('button', {
            class: 'btn',
            type: 'button',
            text: t('Assistant'),
            title: t('Generate SQL from a question with the AI assistant (Ctrl+K)'),
            'aria-pressed': 'false',
            on: { click: () => this.toggleAssistant() },
          })) :
        null,
      aiAvailable() ?
        h('button', {
            class: 'btn',
            type: 'button',
            text: t('Explain'),
            title: t('Explain the selection, or the statement at the cursor, with the AI assistant'),
            on: { click: () => this.explainSql() },
          }) :
        null,
      aiAvailable() ?
        h('button', {
            class: 'btn',
            type: 'button',
            text: t('Optimize'),
            title: t('Optimize the selection, or the statement at the cursor, with its execution plan and index suggestions (AI assistant)'),
            on: { click: () => this.optimizeSql() },
          }) :
        null,
      hasAction('create-view') ?
        h('button', {
            class: 'btn',
            type: 'button',
            text: t('Save as view …'),
            title: t('Create a view from the query (the selection, if there is one)'),
            on: { click: () => this.saveAsView() },
          }) :
        null,
      h('span', { class: 'spacer' }),
      this.status,
      this.target,
    );

    const editorHost = h('div', { class: 'query-editor' });
    this.results = h('div', { class: 'query-results' });
    this.body = h('div', { class: 'query-body' }, h('div', { class: 'query-main' }, editorHost, this.results));
    panel.classList.add('query-tool');
    panel.append(toolbar, this.body);
    this._showMessage(t('Enter a query and run it with Ctrl+Enter.'));

    const runKeys = [
      { key: 'Mod-Enter', run: () => (this.run(), true), preventDefault: true },
      { key: 'F5', run: () => (this.run(), true), preventDefault: true },
      ...(aiAvailable() ? [{ key: 'Mod-k', run: () => (this.toggleAssistant(), true), preventDefault: true }] : []),
    ];
    this.view = new cm.EditorView({
      parent: editorHost,
      state: cm.EditorState.create({
        doc: sql,
        extensions: [
          cm.EditorView.cspNonce.of(cspNonce()),
          cm.Prec.highest(cm.keymap.of(runKeys)),
          cm.lineNumbers(),
          cm.highlightActiveLineGutter(),
          cm.highlightActiveLine(),
          cm.history(),
          cm.drawSelection(),
          cm.indentOnInput(),
          cm.bracketMatching(),
          cm.closeBrackets(),
          cm.autocompletion(),
          cm.highlightSelectionMatches(),
          cm.syntaxHighlighting(cm.classHighlighter),
          cm.sql({ dialect: cm.PostgreSQL, upperCaseKeywords: true }),
          cm.placeholder('SELECT …'),
          cm.keymap.of([
            ...cm.closeBracketsKeymap,
            ...cm.defaultKeymap,
            ...cm.searchKeymap,
            ...cm.historyKeymap,
            ...cm.completionKeymap,
            cm.indentWithTab,
          ]),
          errorMarkField,
        ],
      }),
    });

    api
      .get(`/api/connections/${connId}`, { toast: false })
      .then((conn) => {
        this.target.textContent = `${dbname} @ ${conn.name}`;
        this.target.title = `${conn.host}:${conn.port}/${dbname}`;
      })
      .catch(() => {});

    if (aiAvailable()) {
      editorHost.addEventListener('contextmenu', (event) => {
        if (event.shiftKey) return; // Shift: the menu of the browser
        event.preventDefault();
        showContextMenu(event.clientX, event.clientY, this._editorMenu());
      });
    }

    requestAnimationFrame(() => this.view.focus());
  }

  destroy() {
    this.fix?.abort();
    this.assistant?.destroy();
    this.running?.abort();
    this.grid?.destroy();
    this.view.destroy();
  }

  /** The side panel of the AI assistant (created on first use). */
  _assistantPanel() {
    if (!this.assistant) {
      this.assistant = new SqlAssistantPanel({
        connId: this.connId,
        dbname: this.dbname,
        onInsert: (sql, mode, prompt) => this.insertSql(sql, mode, prompt),
        onClose: () => {
          this.assistantButton?.setAttribute('aria-pressed', 'false');
          this.view.focus();
        },
      });
      this.body.append(this.assistant.element);
    }
    return this.assistant;
  }

  /** Open or close the side panel "Generate SQL" (AI assistant). */
  toggleAssistant() {
    const panel = this._assistantPanel();
    panel.toggle();
    this.assistantButton?.setAttribute('aria-pressed', String(panel.open));
  }

  /** Explain the selection, else the statement at the cursor, in the side panel. */
  explainSql() {
    const target = this._statementTarget();
    if (!target) {
      showToast(t('There is no SQL to explain.'), { type: 'info' });
      return;
    }
    this._explain(target.spec);
  }

  /**
   * Optimize the selection, else the statement at the cursor, in the side
   * panel: with the execution plan; the improved statement replaces the
   * original (Apply), index suggestions open the index dialog.
   */
  optimizeSql() {
    const target = this._statementTarget();
    if (!target) {
      showToast(t('There is no SQL to optimize.'), { type: 'info' });
      return;
    }
    const context = { connId: this.connId, dbname: this.dbname };
    this._assistantPanel().optimize({
      context,
      ...target.spec,
      onApply: ({ original, sql, statement }) => this._applySuggestion(target.request.offset, original, sql, statement, t('Improved statement applied – check it before running it.')),
      onCreateIndex: (index) =>
        runAction('create-index', { ...context, schema: index.schema, table: index.table, initial: indexDialogValues(index) }),
    });
    this.assistantButton?.setAttribute('aria-pressed', 'true');
  }

  /**
   * What explain and optimize work on: the selection, else the whole text
   * with the cursor (the backend picks the statement there); null if empty.
   */
  _statementTarget() {
    const doc = this.view.state.doc.toString();
    const { from, to } = this.view.state.selection.main;
    const request = explainRequest(doc, from, to);
    if (!request) return null;
    const lineOf = (offset) => this.view.state.doc.lineAt(Math.min(offset, doc.length)).number;
    const lines = (range) => {
      const first = lineOf(range.from);
      const last = lineOf(Math.max(range.to - 1, range.from));
      return first === last ? t('line {line}', { line: first }) : t('lines {from}–{to}', { from: first, to: last });
    };
    return {
      request,
      spec: {
        sql: request.sql,
        cursor: request.cursor,
        subject: request.cursor === undefined ?
          t('Selection, {lines}', { lines: lines(explainedRange(request, null)) }) :
          t('Statement at the cursor'),
        onStatement: (statement) =>
          t('Statement {number} of {count}, {lines}', { number: statement.number, count: statement.count, lines: lines(explainedRange(request, statement)) }),
      },
    };
  }

  _explain(spec) {
    this._assistantPanel().explain({ context: { connId: this.connId, dbname: this.dbname }, source: 'query', ...spec });
    this.assistantButton?.setAttribute('aria-pressed', 'true');
  }

  /**
   * Put generated SQL into the editor: at the cursor (in place of the
   * selection) or instead of the whole content. Not executed.
   */
  insertSql(sql, mode, prompt) {
    const state = this.view.state;
    const doc = state.doc.toString();
    const { from, to } = state.selection.main;
    const change = mode === 'replace' ? replacement(doc, sql) : insertion(doc, from, to, sql);
    this.view.dispatch({
      changes: { from: change.from, to: change.to, insert: change.insert },
      selection: cm.EditorSelection.cursor(change.cursor),
      scrollIntoView: true,
    });
    clearError(this.view);
    this.aiOrigin = { prompt, sql };
    this.view.focus();
  }

  /** Context menu of the editor (Shift + right click: the browser's). */
  _editorMenu() {
    const view = this.view;
    const { from, to } = view.state.selection.main;
    const selected = view.state.sliceDoc(from, to);
    const clipboard = navigator.clipboard;
    const failed = () => showToast(t('Copying is not allowed by the browser'), { type: 'error' });
    return [
      { label: from !== to ? t('Run selection') : t('Run'), action: () => this.run() },
      { label: t('Generate SQL with the assistant … (Ctrl+K)'), action: () => this.toggleAssistant() },
      { label: from !== to ? t('Explain the selection') : t('Explain the statement at the cursor'), action: () => this.explainSql() },
      { label: from !== to ? t('Optimize the selection') : t('Optimize the statement at the cursor'), action: () => this.optimizeSql() },
      '-',
      {
        label: t('Cut'),
        disabled: from === to,
        action: () => clipboard.writeText(selected).then(() => view.dispatch({ changes: { from, to, insert: '' } }), failed),
      },
      { label: t('Copy'), disabled: from === to, action: () => clipboard.writeText(selected).catch(failed) },
      {
        label: t('Paste'),
        action: () =>
          clipboard.readText().then(
            (text) => view.dispatch(view.state.replaceSelection(text)),
            () => showToast(t('Pasting is not allowed by the browser; use Ctrl+V'), { type: 'error' }),
          ),
      },
      { label: t('Select all'), action: () => view.dispatch({ selection: { anchor: 0, head: view.state.doc.length } }) },
    ].map((item) => (item === '-' ? item : { ...item, action: () => (item.action(), view.focus()) }));
  }

  /** Run the selection, or the whole document. */
  async run() {
    if (this.running) return;
    const { from, to } = this.view.state.selection.main;
    const hasSelection = from !== to;
    const sql = hasSelection ? this.view.state.sliceDoc(from, to) : this.view.state.doc.toString();
    const offset = hasSelection ? from : 0;
    if (!sql.trim()) return;
    if (this.rowEditor && !(await this.rowEditor.confirmDiscard())) return;

    cm.closeCompletion(this.view);
    clearError(this.view);
    this.running = new AbortController();
    this.runId = crypto.randomUUID();
    this.runButton.disabled = true;
    this.cancelButton.hidden = false;
    this.cancelButton.disabled = false;
    this.status.textContent = t('Running …');
    this.status.className = 'query-status running';
    const started = performance.now();

    try {
      const aiPrompt = aiPromptFor(this.aiOrigin, sql);
      const result = await api.post(
        `${this.base}/query`,
        { sql, run_id: this.runId, ...(aiPrompt ? { ai_prompt: aiPrompt } : {}) },
        { toast: false, signal: this.running.signal },
      );
      this._showResult(result);
    } catch (err) {
      if (err.name === 'AbortError') return;
      this._showError(err, offset, sql);
      if (err instanceof ApiError && err.position) markError(this.view, offset + err.position - 1);
    } finally {
      this.running = null;
      this.runId = null;
      this.runButton.disabled = false;
      this.cancelButton.hidden = true;
      if (this.status.classList.contains('running')) {
        this.status.textContent = `${Math.round(performance.now() - started)} ms`;
        this.status.className = 'query-status';
      }
    }
  }

  /** Open the "create view" dialog with the query (or the selection). */
  saveAsView() {
    const { from, to } = this.view.state.selection.main;
    const definition = from !== to ? this.view.state.sliceDoc(from, to) : this.view.state.doc.toString();
    runAction('create-view', { connId: this.connId, dbname: this.dbname, definition: definition.trim() });
  }

  /** Cancel the running query on the server (pg_cancel_backend). */
  async cancel() {
    if (!this.runId) return;
    this.cancelButton.disabled = true;
    this.status.textContent = t('Cancelling …');
    try {
      await api.post(`${this.base}/query/cancel`, { run_id: this.runId }, { toast: false });
    } catch (err) {
      // 404: the query finished in the meantime
      if (err.status !== 404) this.status.textContent = t('Cancelling failed: {message}', { message: err.message });
    }
  }

  _showResult(result) {
    this.fix?.abort();
    this.fix = null;
    this.status.textContent = statusText(result);
    this.status.className = 'query-status ok';

    const info = h('div', { class: 'result-info' }, h('span', { class: 'result-command mono', text: result.command ?? '' }));
    if (result.truncated) {
      info.append(
        h('span', {
          class: 'result-warning',
          text: tn(
            'Limited to {n} row – use LIMIT/OFFSET for more data',
            'Limited to {n} rows – use LIMIT/OFFSET for more data',
            result.row_count,
          ),
        }),
      );
    }
    for (const notice of result.notices ?? []) info.append(h('span', { class: 'result-notice', text: NOTICES[notice] ?? notice }));

    this.grid?.destroy();
    this.grid = null;
    this.rowEditor = null;

    if (!result.columns.length) {
      this.results.replaceChildren(
        info,
        h('p', { class: 'result-message', text: t('Executed successfully: {command}', { command: result.command ?? 'OK' }) }),
      );
      return;
    }

    const edit = result.edit;
    const editor = edit ?
      new RowEditor({
          url: `${this.base}/tables/${encodeURIComponent(edit.schema)}/${encodeURIComponent(edit.table)}/data`,
          table: edit,
          resultColumns: result.columns,
          onDeleted: (count) => updateCount(-count),
          onInserted: (count) => updateCount(count),
        }) :
      null;
    this.rowEditor = editor;
    // Rows inserted or deleted in the grid: keep status and command in step
    const updateCount = (delta) => {
      result.row_count += delta;
      info.querySelector('.result-command').textContent = `SELECT ${result.row_count}`;
      this.status.textContent = statusText(result);
    };
    info.prepend(
      h('span', {
        class: `grid-edit-badge ${edit ? 'is-editable' : 'is-readonly'}`,
        text: edit ? t('Editable: {table}', { table: `${edit.schema}.${edit.table}` }) : t('Read-only'),
        title: edit ?
          t(
              'Double-click a cell to edit (saved immediately); click row numbers and press Del to delete; ' +
                'new rows only appear in this result – they need not match the query’s conditions',
            ) :
          t(
              'Only results whose columns come unchanged from exactly one table with a primary key ' +
                '(including all primary key columns) are editable',
            ),
      }),
      ...(editor?.toolbarButtons() ?? []),
    );

    const gridHost = h('div', { class: 'result-grid' });
    this.results.replaceChildren(info, gridHost);
    this.grid = new Tabulator(gridHost, {
      data: result.rows.map((row) => Object.fromEntries(row.map((value, i) => [`c${i}`, value]))),
      // Row numbers double as range-selection header (spreadsheet-like copy with Ctrl+C)
      rowHeader: {
        formatter: 'rownum',
        headerSort: false,
        resizable: false,
        hozAlign: 'right',
        cssClass: 'row-number',
        width: 56,
        ...(editor ? { contextMenu: editor.rowMenu() } : {}),
      },
      columns: [
        ...result.columns.map((col, i) => ({
          title: col.name,
          field: `c${i}`,
          headerTooltip: `${col.name} (${col.type})`,
          cssClass: editor?.isEditable(i) ? 'col-editable' : undefined,
          formatter: formatCell,
          hozAlign: isNumericType(col.type) ? 'right' : 'left',
          sorter: isNumericType(col.type) ? 'number' : 'string',
          maxWidth: 480,
          ...(editor ? editor.columnOptions(i) : {}),
        })),
      ],
      layout: 'fitData',
      height: '100%',
      placeholder: t('No rows'),
      columnDefaults: { headerSortTristate: true },
      headerSortClickElement: 'icon',
      ...SELECTION_OPTIONS,
      editTriggerEvent: 'dblclick',
    });
    editor?.attach(this.grid);
  }

  _showError(err, offset, sql) {
    this.grid?.destroy();
    this.grid = null;
    this.fix?.abort();
    this.fix = null;
    this.status.textContent = t('Error');
    this.status.className = 'query-status error';

    const [message, detail] = ERRORS[err.message] ?? [err.message, err.detail];
    const box = h(
      'div',
      { class: 'result-error', role: 'alert' },
      h('strong', { text: message }),
      detail ? h('pre', { class: 'mono', text: detail }) : null,
      err.hint ? h('p', { text: t('Hint: {hint}', { hint: err.hint }) }) : null,
      h(
        'p',
        { class: 'muted' },
        [
          err.sqlstate && `SQLSTATE ${err.sqlstate}`,
          err.statement && t('Statement {number}', { number: err.statement }),
          err.position && t('Position {position}', { position: offset + err.position }),
        ]
          .filter(Boolean)
          .join(' · '),
      ),
      fixButton(err, () => this._fixError(err, offset, sql, box)),
    );
    this.results.replaceChildren(h('div', { class: 'result-error-area' }, box));
  }

  /** Ask the assistant about the error of the last run (below the error). */
  _fixError(err, offset, sql, box) {
    this.fix?.abort();
    this.fix?.element.remove();
    const view = new FixView({
      context: { connId: this.connId, dbname: this.dbname },
      sql,
      statement: err.statement ?? 1,
      error: { message: err.message, detail: err.detail, hint: err.hint, sqlstate: err.sqlstate, position: err.position },
      onApply: ({ original, sql: corrected, statement }) =>
        this._applySuggestion(offset, original, corrected, statement, t('Correction applied – check it and run it again.')),
      onDiscard: () => {
        if (this.fix === view) this.fix = null;
      },
    });
    this.fix = view;
    box.after(view.element);
    view.run();
  }

  /**
   * Replace a statement (the failed one, or the optimized one) with the
   * assistant's version; offset: where the sent SQL starts in the editor.
   * The error mark goes.
   */
  _applySuggestion(offset, original, corrected, statement, message) {
    const doc = this.view.state.doc.toString();
    const from = offset + (statement?.offset ?? 0);
    const change = statementChange(doc, { from, to: from + original.length }, original, corrected);
    if (!change) {
      showToast(t('The statement was changed in the editor meanwhile; the suggestion was not applied.'), { type: 'error' });
      return false;
    }
    this.view.dispatch({
      changes: change,
      selection: cm.EditorSelection.range(change.from, change.from + change.insert.length),
      effects: setErrorMark.of(null),
      scrollIntoView: true,
    });
    this.view.focus();
    showToast(message, { type: 'success' });
    return true;
  }

  _showMessage(text) {
    this.results.replaceChildren(h('p', { class: 'result-message muted', text }));
  }

  async showHistory() {
    let entries;
    try {
      entries = await api.get(`${this.base}/history`, { query: { limit: 100 } });
    } catch {
      return;
    }
    const list = h('ul', { class: 'history-list' });
    const { close } = openDialog({
      title: t('History – {database}', { database: this.dbname }),
      className: 'dialog-history',
      body: entries.length ? list : h('p', { class: 'muted', text: t('No queries yet.') }),
      buttons: [{ label: t('Close') }],
    });
    list.append(...entries.map((entry) => this._historyEntry(entry, close)));
  }

  /** One entry of the history dialog: copies its SQL into the editor. */
  _historyEntry(entry, close) {
    const copy = () => {
      this.view.dispatch({ changes: { from: 0, to: this.view.state.doc.length, insert: entry.sql } });
      close();
      this.view.focus();
      if (MASKED_PASSWORD.test(entry.sql)) {
        showToast(t('The query history does not keep passwords: replace PASSWORD \'***\' before running the statement.'), { type: 'info' });
      }
    };
    const when = new Date(entry.executed_at).toLocaleString(locale);
    const explain = aiAvailable() ?
      h(
          'button',
          {
            type: 'button',
            class: 'btn btn-ghost btn-icon btn-small ai-explain-button',
            title: t('Explain SQL with the AI assistant'),
            'aria-label': t('Explain SQL with the AI assistant'),
            on: {
              click: () => {
                close();
                this._explain({ sql: entry.sql, subject: t('Query from the history ({time})', { time: when }) });
              },
            },
          },
          icon('assistant'),
        ) :
      null;
    return h(
      'li',
      { class: 'history-item' },
      h(
        'button',
        { type: 'button', class: `history-entry${entry.error ? ' has-error' : ''}`, title: t('Copy into the editor'), on: { click: copy } },
        entry.ai_prompt ?
          h(
            'span',
            { class: 'history-ai' },
            h('span', { class: 'history-ai-badge', text: t('AI'), title: t('Generated by the AI assistant') }),
            h('span', { class: 'history-ai-prompt', text: entry.ai_prompt.split('\n').join(' → '), title: entry.ai_prompt }),
          ) :
          null,
        h('code', { class: 'history-sql', text: entry.sql }),
        h('span', {
          class: 'history-meta',
          text: [
            when,
            entry.error ? t('Error: {message}', { message: entry.error }) : tn('{n} row', '{n} rows', entry.row_count ?? 0),
            `${entry.duration_ms} ms`,
          ].join(' · '),
        }),
      ),
      explain,
    );
  }
}

registerAction('query-tool', openQueryTool);

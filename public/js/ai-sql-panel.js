// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Side panel of the query tool with the AI assistant, two modes:
// - "Generate SQL": the user describes the query in words, the answer's SQL
//   is shown read-only and can be inserted at the cursor, replace the editor
//   content or be copied; follow-ups refine it. Never executed here.
// - "Explain SQL": the explanation of the selection or the statement at the
//   cursor (ExplainView of ai-explain.js).
// - "Optimize": review of the selection or the statement at the cursor with
//   its execution plan and index suggestions (OptimizeView of ai-optimize.js).

import * as cm from '../vendor/codemirror.js';
import { api } from './api.js';
import { askAssistant, errorMessage, openAssistantSettings, renderAnswer, usageLine } from './ai.js';
import { ExplainView } from './ai-explain.js';
import { OptimizeView } from './ai-optimize.js';
import { SqlConversation, explanationOf, scopeChoices, scopePayload } from './ai-sql.js';
import { cspNonce } from './csp.js';
import { confirmDialog } from './dialog.js';
import { h } from './dom.js';
import { t, tn } from './i18n.js';
import { icon } from './icons.js';
import { showToast } from './toast.js';
import { getTree } from './workspace.js';

const REMEMBER_KEY = 'gagnastjori.ai.rememberQuestion';

function rememberQuestion() {
  try {
    return localStorage.getItem(REMEMBER_KEY) !== '0';
  } catch {
    return true; // storage unavailable (private mode)
  }
}

export class SqlAssistantPanel {
  /**
   * @param {{connId: number, dbname: string, onInsert: (sql: string, mode: 'insert'|'replace', prompt: string) => void,
   *   onClose?: () => void}} options
   */
  constructor({ connId, dbname, onInsert, onClose }) {
    this.context = { connId, dbname };
    this.onInsert = onInsert;
    this.onClose = onClose;
    this.conversation = new SqlConversation();
    this.result = null; // {sql, modifying, statements}
    this.running = null;
    this.code = null;
    this.choices = [];
    this.mode = 'generate';
    this.explainView = null;
    this.optimizeView = null;

    this.question = h('textarea', {
      class: 'ai-sql-question',
      rows: 3,
      maxLength: 10000,
      placeholder: t('Describe the query, e.g. “customers with more than 5 orders this year”'),
      'aria-label': t('Question to the assistant'),
      on: {
        keydown: (event) => {
          if (event.key === 'Enter' && (event.ctrlKey || event.metaKey)) {
            event.preventDefault();
            this.ask();
          } else if (event.key === 'Escape' && !this.running) {
            event.preventDefault();
            this.close();
          }
        },
      },
    });
    this.scope = h('select', { class: 'ai-sql-scope', 'aria-label': t('What the assistant sees') });
    this.provider = h('span', { class: 'ai-sql-provider muted' });
    this.turns = h('ol', { class: 'ai-sql-turns', hidden: true });
    this.askButton = h('button', { class: 'btn btn-primary', type: 'button', text: t('Generate'), on: { click: () => this.ask() } });
    this.cancelButton = h('button', { class: 'btn', type: 'button', text: t('Cancel'), hidden: true, on: { click: () => this.running?.abort() } });
    this.newButton = h('button', {
      class: 'btn btn-ghost',
      type: 'button',
      text: t('New conversation'),
      hidden: true,
      on: { click: () => this.discard() },
    });
    this.remember = h('input', {
      type: 'checkbox',
      checked: rememberQuestion(),
      on: {
        change: () => {
          try {
            localStorage.setItem(REMEMBER_KEY, this.remember.checked ? '1' : '0');
          } catch {
            // storage unavailable (private mode) - ignore
          }
        },
      },
    });
    this.status = h('p', { class: 'ai-sql-status muted', role: 'status' });
    this.output = h('div', { class: 'ai-sql-result', hidden: true });

    this.generateTab = h('button', {
      class: 'btn btn-ghost btn-small',
      type: 'button',
      text: t('Generate'),
      title: t('Generate SQL'),
      on: { click: () => this.show('generate') },
    });
    this.explainTab = h('button', {
      class: 'btn btn-ghost btn-small',
      type: 'button',
      text: t('Explain'),
      title: t('Explain SQL'),
      disabled: true,
      on: { click: () => this.show('explain') },
    });
    this.optimizeTab = h('button', {
      class: 'btn btn-ghost btn-small',
      type: 'button',
      text: t('Optimize'),
      title: t('Optimize SQL'),
      disabled: true,
      on: { click: () => this.show('optimize') },
    });
    this.generateBody = h(
      'div',
      { class: 'ai-sql-body' },
      this.turns,
      this.question,
      h('label', { class: 'ai-sql-field' }, h('span', { text: t('Schema context') }), this.scope),
      h(
        'label',
        { class: 'checkbox', title: t('Stored with the query in the history when you run the inserted SQL') },
        this.remember,
        h('span', { text: t('Keep the question in the query history') }),
      ),
      h('div', { class: 'ai-sql-actions' }, this.askButton, this.cancelButton, h('span', { class: 'spacer' }), this.newButton),
      h('small', { class: 'muted', text: t('Ctrl+Enter sends · generated SQL is never run automatically') }),
      this.status,
      this.output,
    );
    this.explainBody = h('div', { class: 'ai-sql-body', hidden: true });
    this.optimizeBody = h('div', { class: 'ai-sql-body', hidden: true });

    this.element = h(
      'aside',
      { class: 'ai-sql-panel', hidden: true, 'aria-label': t('AI assistant') },
      h(
        'header',
        { class: 'ai-sql-header' },
        icon('assistant'),
        h('div', { class: 'ai-sql-modes' }, this.generateTab, this.explainTab, this.optimizeTab),
        h('span', { class: 'spacer' }),
        h('button', {
          class: 'btn btn-ghost btn-small',
          type: 'button',
          text: t('Settings'),
          title: t('Settings of the AI assistant'),
          on: { click: () => openAssistantSettings({ onSaved: () => this._loadSettings() }) },
        }),
        h('button', {
          class: 'btn btn-ghost btn-icon',
          type: 'button',
          title: t('Close'),
          'aria-label': t('Close'),
          text: '×',
          on: { click: () => this.close() },
        }),
      ),
      this.provider,
      this.generateBody,
      this.explainBody,
      this.optimizeBody,
    );

    this._onTreeSelect = () => this._updateScope();
  }

  get open() {
    return !this.element.hidden;
  }

  /**
   * Show the panel in a mode ("generate" focuses the question).
   * @param {'generate'|'explain'|'optimize'} [mode]
   */
  show(mode = 'generate') {
    if (!this.open) {
      this.element.hidden = false;
      getTree()?.addEventListener('select', this._onTreeSelect);
      this._updateScope();
      this._loadSettings();
    }
    const views = { explain: this.explainView, optimize: this.optimizeView };
    this.mode = views[mode] ? mode : 'generate';
    this.generateBody.hidden = this.mode !== 'generate';
    this.explainBody.hidden = this.mode !== 'explain';
    this.optimizeBody.hidden = this.mode !== 'optimize';
    this.generateTab.setAttribute('aria-pressed', String(this.mode === 'generate'));
    this.explainTab.setAttribute('aria-pressed', String(this.mode === 'explain'));
    this.optimizeTab.setAttribute('aria-pressed', String(this.mode === 'optimize'));
    this.explainTab.disabled = !this.explainView;
    this.optimizeTab.disabled = !this.optimizeView;
    if (this.mode === 'generate') requestAnimationFrame(() => this.question.focus());
  }

  /**
   * Explain SQL in the panel (replaces an earlier explanation).
   * @param {import('./ai-explain.js').ExplainSpec} spec
   */
  explain(spec) {
    this.explainView?.abort();
    this.explainView = new ExplainView(spec);
    this.explainBody.replaceChildren(this.explainView.element);
    this.show('explain');
    this.explainView.run();
  }

  /**
   * Optimize SQL in the panel (replaces an earlier review).
   * @param {import('./ai-optimize.js').OptimizeSpec} spec
   */
  optimize(spec) {
    this.optimizeView?.abort();
    this.optimizeView = new OptimizeView(spec);
    this.optimizeBody.replaceChildren(this.optimizeView.element);
    this.show('optimize');
    this.optimizeView.run();
  }

  close() {
    if (!this.open) return;
    this.running?.abort();
    this.explainView?.abort();
    this.optimizeView?.abort();
    this.element.hidden = true;
    getTree()?.removeEventListener('select', this._onTreeSelect);
    this.onClose?.();
  }

  /** Ctrl+K: open "Generate SQL", or close it. */
  toggle() {
    if (this.open && this.mode === 'generate') this.close();
    else this.show('generate');
  }

  destroy() {
    this.close();
    this.code?.destroy();
  }

  /** Scope choices from the tree selection; keeps the chosen kind if possible. */
  _updateScope() {
    const previous = this.choices[this.scope.selectedIndex]?.id;
    this.choices = scopeChoices(getTree()?.selected, this.context);
    const labels = {
      tables: (c) => t('Table {name}', { name: `${c.schema}.${c.table}` }),
      schema: (c) => t('Schema {name}', { name: c.schema }),
      database: () => t('Whole database'),
    };
    this.scope.replaceChildren(...this.choices.map((choice, i) => new Option(labels[choice.id](choice), String(i))));
    const keep = this.choices.findIndex((choice) => choice.id === previous);
    this.scope.selectedIndex = keep >= 0 ? keep : 0;
  }

  async _loadSettings() {
    try {
      const settings = await api.get('/api/ai/settings', { toast: false });
      const provider = settings.providers.find((p) => p.id === (settings.provider ?? settings.providers[0]?.id));
      const model = settings.model ?? (provider?.id === 'claude-api' ? settings.default_model : provider?.models?.[0]);
      this.provider.textContent = [provider?.label, model].filter(Boolean).join(' · ');
    } catch {
      this.provider.textContent = '';
    }
  }

  /** Send the question (a follow-up when there is a conversation). */
  async ask() {
    const question = this.question.value.trim();
    if (!question || this.running) return;
    const payload = this.conversation.payload(question, scopePayload(this.choices[this.scope.selectedIndex]));
    this.running = new AbortController();
    this._busy(true);
    try {
      const result = await askAssistant(this.context, 'sql', payload, { signal: this.running.signal });
      this.conversation.add(question, result.sql);
      this.question.value = '';
      this._showResult(result);
    } catch (err) {
      if (err.name === 'AbortError') {
        this.status.textContent = t('Cancelled.');
        return;
      }
      this.status.textContent = '';
      showToast(errorMessage(err), { type: 'error', detail: err.detail });
    } finally {
      this.running = null;
      this._busy(false);
      this.question.focus();
    }
  }

  _busy(busy) {
    this.askButton.disabled = busy;
    this.cancelButton.hidden = !busy;
    this.question.readOnly = busy;
    this.element.classList.toggle('is-busy', busy);
    if (busy) {
      this.status.textContent = t('The assistant is thinking …');
      this.status.className = 'ai-sql-status running';
    } else {
      this.status.className = 'ai-sql-status muted';
    }
  }

  _showTurns() {
    this.turns.replaceChildren(...this.conversation.turns.map((turn) => h('li', { text: turn.question, title: turn.sql ?? t('No SQL') })));
    this.turns.hidden = !this.conversation.length;
    this.newButton.hidden = !this.conversation.length;
    this.askButton.textContent = this.conversation.length ? t('Refine') : t('Generate');
    this.question.placeholder = this.conversation.length ?
      t('Follow-up, e.g. “only active customers” or “sort by revenue”') :
      t('Describe the query, e.g. “customers with more than 5 orders this year”');
  }

  _showResult(result) {
    this._showTurns();
    this.code?.destroy();
    this.code = null;
    this.result = result.sql ? { sql: result.sql, modifying: result.modifying, statements: result.statements } : null;
    this.status.textContent = [usageLine(result.usage), result.model].filter(Boolean).join(' · ');

    const explanation = h('div', { class: 'ai-sql-explanation' });
    renderAnswer(explanation, explanationOf(result.answer, result.sql));
    const parts = [];
    if (result.truncated) parts.push(h('p', { class: 'result-warning', text: t('The answer was cut off.') }));
    if (this.result) {
      if (result.modifying) {
        parts.push(
          h('p', {
            class: 'ai-sql-modifying',
            role: 'alert',
            text: t('Changes data or the structure of the database – check it carefully before running it.'),
          }),
        );
      }
      const host = h('div', { class: `ddl-sql-editor ai-sql-code${result.modifying ? ' is-modifying' : ''}` });
      this.code = new cm.EditorView({
        parent: host,
        state: cm.EditorState.create({
          doc: result.sql,
          extensions: [
            cm.EditorView.cspNonce.of(cspNonce()),
            cm.EditorState.readOnly.of(true),
            cm.EditorView.lineWrapping,
            cm.syntaxHighlighting(cm.classHighlighter),
            cm.sql({ dialect: cm.PostgreSQL, upperCaseKeywords: true }),
          ],
        }),
      });
      parts.push(
        host,
        h(
          'div',
          { class: 'ai-sql-actions' },
          h('button', {
            class: 'btn btn-primary btn-small',
            type: 'button',
            text: t('Insert'),
            title: t('Insert at the cursor of the editor'),
            on: { click: () => this._insert('insert') },
          }),
          h('button', {
            class: 'btn btn-small',
            type: 'button',
            text: t('Replace'),
            title: t('Replace the content of the editor'),
            on: { click: () => this._insert('replace') },
          }),
          h('button', { class: 'btn btn-small', type: 'button', text: t('Copy'), on: { click: () => this._copy() } }),
          h('span', { class: 'spacer' }),
          h('button', { class: 'btn btn-ghost btn-small', type: 'button', text: t('Discard'), on: { click: () => this.discard() } }),
        ),
      );
    }
    parts.push(explanation);
    this.output.replaceChildren(...parts);
    this.output.hidden = false;
  }

  async _insert(mode) {
    const result = this.result;
    if (!result) return;
    if (result.modifying) {
      const ok = await confirmDialog({
        title: t('Insert modifying SQL?'),
        message: tn(
          'The generated SQL changes data or the structure of the database ({n} statement). It is not run automatically; check it before running it.',
          'The generated SQL changes data or the structure of the database ({n} statements). It is not run automatically; check it before running it.',
          result.statements,
        ),
        confirmLabel: mode === 'replace' ? t('Replace') : t('Insert'),
        danger: true,
      });
      if (!ok) return;
    }
    this.onInsert(result.sql, mode, this.remember.checked ? this.conversation.prompt() : null);
  }

  async _copy() {
    if (!this.result) return;
    try {
      await navigator.clipboard.writeText(this.result.sql);
      showToast(t('SQL copied'), { type: 'success' });
    } catch {
      showToast(t('Copying is not allowed by the browser'), { type: 'error' });
    }
  }

  /** Drop the answer and the conversation. */
  discard() {
    this.running?.abort();
    this.conversation.reset();
    this.code?.destroy();
    this.code = null;
    this.result = null;
    this.output.replaceChildren();
    this.output.hidden = true;
    this.status.textContent = '';
    this._showTurns();
    this.question.focus();
  }
}

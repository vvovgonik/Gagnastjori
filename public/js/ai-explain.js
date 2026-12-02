// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// "Explain SQL" with the AI assistant: the explanation view (shown in the
// query tool's side panel or in a dialog), the dialog and the small icon
// button offered wherever SQL is shown (view and function definitions,
// trigger definitions, query history).

import { aiAvailable, askAssistant, errorMessage, renderAnswer, usageLine } from './ai.js';
import { openDialog } from './dialog.js';
import { h } from './dom.js';
import { t } from './i18n.js';
import { icon } from './icons.js';
import { showToast } from './toast.js';

const DETAIL_KEY = 'gagnastjori.ai.explainDetail';

function storedDetail() {
  try {
    return localStorage.getItem(DETAIL_KEY) === 'full' ? 'full' : 'short';
  } catch {
    return 'short'; // storage unavailable (private mode)
  }
}

/**
 * @typedef {object} ExplainSpec
 * @property {{connId: number|string, dbname: string}} context
 * @property {string} sql                 the SQL (or the whole editor text with cursor)
 * @property {number} [cursor]            explain only the statement at this offset
 * @property {'query'|'view'|'materialized_view'|'function'|'procedure'|'trigger'} [source]
 * @property {string} [name]              e.g. the qualified name of the view
 * @property {string} [subject]           what is explained, shown above the explanation
 * @property {(statement: {offset: number, length: number, number: number, count: number}) => ?string} [onStatement]
 *   the backend chose a statement (cursor given); may return a better subject
 */

/** Explanation of one piece of SQL: detail level, (re)run, cancel, answer. */
export class ExplainView {
  /** @param {ExplainSpec} spec */
  constructor(spec) {
    this.spec = spec;
    this.running = null;
    this.subject = h('p', { class: 'ai-explain-subject', text: spec.subject ?? '' });
    this.detail = h(
      'select',
      {
        class: 'ai-explain-detail',
        'aria-label': t('Level of detail'),
        on: {
          change: () => {
            try {
              localStorage.setItem(DETAIL_KEY, this.detail.value);
            } catch {
              // storage unavailable (private mode) - ignore
            }
            this.run();
          },
        },
      },
      new Option(t('Short'), 'short'),
      new Option(t('Step by step'), 'full'),
    );
    this.detail.value = storedDetail();
    this.again = h('button', { class: 'btn btn-small', type: 'button', text: t('Explain again'), on: { click: () => this.run() } });
    this.cancel = h('button', { class: 'btn btn-small', type: 'button', text: t('Cancel'), hidden: true, on: { click: () => this.running?.abort() } });
    this.code = h('code');
    this.sqlBox = h('details', { class: 'ai-explain-sql' }, h('summary', { text: t('Explained SQL') }), h('pre', { class: 'ai-code mono' }, this.code));
    this.status = h('p', { class: 'ai-sql-status muted', role: 'status' });
    this.answer = h('div', { class: 'ai-explain-answer ai-answer' });
    this.code.textContent = spec.cursor === undefined ? spec.sql.trim() : '';
    this.sqlBox.hidden = spec.cursor !== undefined;
    this.element = h(
      'div',
      { class: 'ai-explain' },
      this.subject,
      h('div', { class: 'ai-sql-actions' }, h('label', { class: 'ai-explain-detail-label' }, h('span', { text: t('Detail') }), this.detail), this.again, this.cancel),
      this.sqlBox,
      this.status,
      this.answer,
    );
  }

  /** Ask the assistant (again, e.g. with another level of detail). */
  async run() {
    this.running?.abort();
    const running = new AbortController();
    this.running = running;
    const { context, sql, cursor, source, name } = this.spec;
    const payload = { sql, detail: this.detail.value };
    if (cursor !== undefined) payload.cursor = cursor;
    if (source) payload.source = source;
    if (name) payload.name = name;
    this._busy(true);
    try {
      const result = await askAssistant(context, 'explain', payload, { signal: running.signal });
      if (result.statement) {
        const { offset, length } = result.statement;
        this.code.textContent = sql.slice(offset, offset + length);
        this.sqlBox.hidden = false;
        const subject = this.spec.onStatement?.(result.statement);
        if (subject) this.subject.textContent = subject;
      }
      renderAnswer(this.answer, result.answer);
      this.status.textContent = [usageLine(result.usage), result.model].filter(Boolean).join(' · ');
    } catch (err) {
      if (err.name === 'AbortError') {
        if (this.running === running) this.status.textContent = t('Cancelled.');
        return;
      }
      this.status.textContent = '';
      showToast(errorMessage(err), { type: 'error', detail: err.detail });
    } finally {
      if (this.running === running) {
        this.running = null;
        this._busy(false);
      }
    }
  }

  abort() {
    this.running?.abort();
  }

  _busy(busy) {
    this.again.disabled = busy;
    this.cancel.hidden = !busy;
    this.element.classList.toggle('is-busy', busy);
    if (busy) {
      this.status.textContent = t('The assistant is thinking …');
      this.status.className = 'ai-sql-status running';
    } else {
      this.status.className = 'ai-sql-status muted';
    }
  }
}

/**
 * Explain SQL in a dialog (where there is no side panel, e.g. from another
 * dialog).
 * @param {ExplainSpec} spec
 */
export function explainInDialog(spec) {
  if (!spec.sql?.trim()) {
    showToast(t('There is no SQL to explain.'), { type: 'info' });
    return null;
  }
  const view = new ExplainView(spec);
  openDialog({
    title: t('Explain SQL'),
    className: 'dialog-ai-explain',
    body: view.element,
    buttons: [{ label: t('Close') }],
    onClose: () => view.abort(),
  });
  view.run();
  return view;
}

/**
 * Small icon button "Explain SQL" (null when the assistant is switched off).
 * @param {() => ExplainSpec} spec  read when clicked (e.g. the current editor text)
 */
export function explainButton(spec) {
  if (!aiAvailable()) return null;
  return h(
    'button',
    {
      class: 'btn btn-ghost btn-icon btn-small ai-explain-button',
      type: 'button',
      title: t('Explain SQL with the AI assistant'),
      'aria-label': t('Explain SQL with the AI assistant'),
      on: {
        click: (event) => {
          event.preventDefault();
          event.stopPropagation();
          explainInDialog(spec());
        },
      },
    },
    icon('assistant'),
  );
}

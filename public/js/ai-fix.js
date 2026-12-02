// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// "Explain error" with the AI assistant: cause of a failed statement and a
// corrected statement, shown as a word diff against the original. Applying
// (query tool only) replaces exactly the failed statement; nothing is run.

import { aiAvailable, askAssistant, errorMessage, renderAnswer, usageLine } from './ai.js';
import { diffWords, hasChanges } from './ai-diff.js';
import { explanationOf, fixedStatement } from './ai-sql.js';
import { openDialog } from './dialog.js';
import { h } from './dom.js';
import { t } from './i18n.js';
import { icon } from './icons.js';
import { showToast } from './toast.js';

/**
 * @typedef {object} FixSpec
 * @property {{connId: number|string, dbname: string}} context
 * @property {string} sql          the executed script (or the failed statement)
 * @property {number} [statement]  1-based number of the failed statement in sql
 * @property {{message: string, detail?: string, hint?: string, sqlstate?: string, position?: number}} error
 * @property {(fix: {original: string, sql: string, statement: ?object}) => boolean} [onApply]
 *   apply the corrected statement; returns false if it could not be applied
 * @property {() => void} [onDiscard]
 */

/** Error analysis of one failed statement. */
export class FixView {
  /** @param {FixSpec} spec */
  constructor(spec) {
    this.spec = spec;
    this.running = null;
    this.result = null;
    this.status = h('p', { class: 'ai-sql-status muted', role: 'status' });
    this.cancel = h('button', { class: 'btn btn-small', type: 'button', text: t('Cancel'), hidden: true, on: { click: () => this.running?.abort() } });
    this.output = h('div', { class: 'ai-fix-output' });
    this.element = h(
      'section',
      { class: 'ai-fix', 'aria-label': t('Error analysis') },
      h('header', { class: 'ai-fix-header' }, icon('assistant'), h('strong', { text: t('Error analysis') }), h('span', { class: 'spacer' }), this.cancel),
      this.status,
      this.output,
    );
  }

  async run() {
    this.running?.abort();
    const running = new AbortController();
    this.running = running;
    const { context, sql, statement, error } = this.spec;
    const payload = { sql, error: Object.fromEntries(Object.entries(error).filter(([, value]) => value !== undefined && value !== null)) };
    if (statement) payload.statement = statement;
    this._busy(true);
    try {
      this.result = await askAssistant(context, 'fix', payload, { signal: running.signal });
      this._show();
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

  /** The statement that was sent (the failed one of the script). */
  get original() {
    const statement = this.result?.statement;
    return statement ? this.spec.sql.slice(statement.offset, statement.offset + statement.length) : this.spec.sql.trim();
  }

  _busy(busy) {
    this.cancel.hidden = !busy;
    if (busy) {
      this.status.textContent = t('The assistant is thinking …');
      this.status.className = 'ai-sql-status running';
    } else {
      this.status.className = 'ai-sql-status muted';
    }
  }

  _show() {
    const result = this.result;
    this.status.textContent = [usageLine(result.usage), result.model].filter(Boolean).join(' · ');
    const cause = h('div', { class: 'ai-fix-cause' });
    renderAnswer(cause, explanationOf(result.answer, result.sql));
    const parts = [cause];
    if (!result.suggestion) {
      parts.push(h('p', { class: 'muted', text: t('The error is not in the SQL itself, so there is no corrected statement.') }));
    } else if (!result.sql) {
      parts.push(h('p', { class: 'muted', text: t('The assistant did not suggest a corrected statement.') }));
    } else {
      // compared with what Apply would put in place of the statement
      const diff = diffWords(this.original, fixedStatement(this.original, result.sql, true));
      parts.push(
        h('p', { class: 'ai-fix-label', text: hasChanges(diff) ? t('Corrected statement (changes marked):') : t('The corrected statement is the same as the original.') }),
        diffElement(diff),
      );
      if (result.modifying && this.spec.onApply) {
        parts.push(h('p', { class: 'ai-sql-modifying', text: t('Changes data or the structure of the database – check it carefully before running it.') }));
      }
    }
    const actions = h('div', { class: 'ai-sql-actions' });
    if (result.suggestion && result.sql && this.spec.onApply) {
      actions.append(
        h('button', {
          class: 'btn btn-primary btn-small',
          type: 'button',
          text: t('Apply'),
          title: t('Replace the failed statement in the editor (not run)'),
          on: {
            click: () => {
              if (this.spec.onApply({ original: this.original, sql: result.sql, statement: result.statement ?? null }) !== false) this.discard();
            },
          },
        }),
      );
    }
    if (result.suggestion && result.sql) {
      actions.append(h('button', { class: 'btn btn-small', type: 'button', text: t('Copy'), on: { click: () => copySql(result.sql) } }));
    }
    if (this.spec.onDiscard) {
      actions.append(h('span', { class: 'spacer' }), h('button', { class: 'btn btn-ghost btn-small', type: 'button', text: t('Discard'), on: { click: () => this.discard() } }));
    }
    if (actions.childElementCount) parts.push(actions);
    this.output.replaceChildren(...parts);
  }

  discard() {
    this.abort();
    this.element.remove();
    this.spec.onDiscard?.();
  }
}

/** Word diff (diffWords of ai-diff.js) as marked-up text. */
export function diffElement(diff) {
  return h(
    'pre',
    { class: 'ai-diff mono' },
    diff.map((part) =>
      part.type === 'same' ?
        document.createTextNode(part.text) :
        h(part.type === 'add' ? 'ins' : 'del', { class: `ai-diff-${part.type}`, text: part.text }),
    ),
  );
}

/** Copy SQL to the clipboard (toast on success or failure). */
export async function copySql(text) {
  try {
    await navigator.clipboard.writeText(text);
    showToast(t('SQL copied'), { type: 'success' });
  } catch {
    showToast(t('Copying is not allowed by the browser'), { type: 'error' });
  }
}

/** Error analysis in a dialog (DDL dialogs: explain only, no applying). */
export function fixInDialog(spec) {
  const view = new FixView({ ...spec, onApply: undefined, onDiscard: undefined });
  openDialog({
    title: t('Explain error'),
    className: 'dialog-ai-explain',
    body: view.element,
    buttons: [{ label: t('Close') }],
    onClose: () => view.abort(),
  });
  view.run();
  return view;
}

/**
 * Button "Explain error" for an API error of a statement (null without
 * assistant or without SQLSTATE, i.e. not an error of PostgreSQL).
 * @param {import('./api.js').ApiError} err
 * @param {() => void} onClick
 */
export function fixButton(err, onClick) {
  if (!aiAvailable() || !err?.sqlstate) return null;
  return h(
    'button',
    { class: 'btn btn-small ai-fix-button', type: 'button', on: { click: onClick } },
    icon('assistant'),
    h('span', { text: t('Explain error') }),
  );
}

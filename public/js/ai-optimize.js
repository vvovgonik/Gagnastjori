// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// "Optimize" with the AI assistant (query tool side panel): the assistant
// reviews one statement with its execution plan, the indexes and the
// statistics of the tables involved. The answer: an assessment, the improved
// statement as a word diff against the original (apply or copy) and index
// suggestions, which open the index dialog prefilled (run only there).

import { askAssistant, errorMessage, renderAnswer, usageLine } from './ai.js';
import { diffWords, hasChanges } from './ai-diff.js';
import { can } from './auth.js';
import { copySql, diffElement } from './ai-fix.js';
import { fixedStatement, withoutSqlBlocks } from './ai-sql.js';
import { confirmDialog } from './dialog.js';
import { h } from './dom.js';
import { t } from './i18n.js';
import { showToast } from './toast.js';

/**
 * @typedef {object} IndexSuggestion
 * @property {string} sql
 * @property {string} [reason]
 * @property {?string} [schema]
 * @property {string} [table]
 * @property {boolean} dialog         the index dialog can express it
 * @property {string[]} [unsupported] what the dialog cannot express
 */

/**
 * @typedef {object} OptimizeSpec
 * @property {{connId: number|string, dbname: string}} context
 * @property {string} sql                 the selection, or the whole editor text with cursor
 * @property {number} [cursor]            optimize the statement at this offset
 * @property {string} [subject]
 * @property {(statement: {offset: number, length: number, number: number, count: number}) => ?string} [onStatement]
 * @property {(fix: {original: string, sql: string, statement: ?object}) => boolean} [onApply]
 *   put the improved statement in place of the original; false if it could not be applied
 * @property {(index: IndexSuggestion) => void} [onCreateIndex]  open the index dialog
 */

const PLAN_LABELS = {
  explain: () => t('EXPLAIN (estimates, not executed)'),
  analyze: () => t('EXPLAIN ANALYZE (executes the statement)'),
  none: () => t('Without execution plan'),
};

const analyzeWarning = () =>
  t(
    'EXPLAIN ANALYZE executes the statement to measure it. It runs in a transaction that is rolled back afterwards, ' +
      'but it takes as long and locks the same rows as a real run; sequences and other effects outside the transaction remain.',
  );

const UNSUPPORTED = {
  syntax: () => t('not understood'),
  'operator class': () => t('operator class'),
  COLLATE: () => 'COLLATE',
  ONLY: () => 'ONLY',
  'NULLS DISTINCT': () => 'NULLS DISTINCT',
  'NULLS NOT DISTINCT': () => 'NULLS NOT DISTINCT',
  'WITH (...)': () => t('storage parameters (WITH)'),
};

/** Review of one statement: plan mode, (re)run, cancel, answer. */
export class OptimizeView {
  /** @param {OptimizeSpec} spec */
  constructor(spec) {
    this.spec = spec;
    this.running = null;
    this.result = null;
    this.subject = h('p', { class: 'ai-explain-subject', text: spec.subject ?? '' });
    this.mode = h(
      'select',
      { class: 'ai-optimize-plan', 'aria-label': t('Execution plan'), on: { change: () => this._showModeWarning() } },
      // EXPLAIN ANALYZE runs the statement: only for users who may run SQL
      ...['explain', ...(can('query.run') ? ['analyze'] : []), 'none'].map((mode) => new Option(PLAN_LABELS[mode](), mode)),
    );
    this.modeWarning = h('p', {
      class: 'ai-sql-modifying',
      hidden: true,
      text: analyzeWarning(),
    });
    this.again = h('button', { class: 'btn btn-small', type: 'button', text: t('Optimize again'), on: { click: () => this.run() } });
    this.cancel = h('button', { class: 'btn btn-small', type: 'button', text: t('Cancel'), hidden: true, on: { click: () => this.running?.abort() } });
    this.status = h('p', { class: 'ai-sql-status muted', role: 'status' });
    this.output = h('div', { class: 'ai-optimize-output' });
    this.element = h(
      'div',
      { class: 'ai-explain ai-optimize' },
      this.subject,
      h('div', { class: 'ai-sql-actions' }, h('label', { class: 'ai-explain-detail-label' }, h('span', { text: t('Plan') }), this.mode), this.again, this.cancel),
      this.modeWarning,
      this.status,
      this.output,
    );
  }

  _showModeWarning() {
    this.modeWarning.hidden = this.mode.value !== 'analyze';
  }

  /** Ask the assistant (again, e.g. with another plan mode). */
  async run() {
    const mode = this.mode.value;
    if (mode === 'analyze') {
      const ok = await confirmDialog({
        title: t('Execute the statement?'),
        message: analyzeWarning(),
        confirmLabel: t('Execute and optimize'),
        danger: true,
      });
      if (!ok) return;
    }
    this.running?.abort();
    const running = new AbortController();
    this.running = running;
    const { context, sql, cursor } = this.spec;
    const payload = { sql, plan_mode: mode };
    if (cursor !== undefined) payload.cursor = cursor;
    this._busy(true, mode);
    try {
      this.result = await askAssistant(context, 'optimize', payload, { signal: running.signal });
      if (this.result.statement) {
        const subject = this.spec.onStatement?.(this.result.statement);
        if (subject) this.subject.textContent = subject;
      }
      this._show();
    } catch (err) {
      if (err.name === 'AbortError') {
        if (this.running === running) this.status.textContent = t('Cancelled.');
        return;
      }
      this.status.textContent = '';
      const where = err.position ? t('Position {position}', { position: err.position }) : null;
      showToast(errorMessage(err), { type: 'error', detail: [err.detail, err.hint, where].filter(Boolean).join('\n') || undefined });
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

  /** The statement that was sent (the one at the cursor, or the selection). */
  get original() {
    const statement = this.result?.statement;
    return statement ? this.spec.sql.slice(statement.offset, statement.offset + statement.length) : this.spec.sql.trim();
  }

  _busy(busy, mode) {
    this.again.disabled = busy;
    this.mode.disabled = busy;
    this.cancel.hidden = !busy;
    this.element.classList.toggle('is-busy', busy);
    if (busy) {
      this.status.textContent = mode === 'none' ? t('The assistant is thinking …') : t('Reading the execution plan, then the assistant is thinking …');
      this.status.className = 'ai-sql-status running';
    } else {
      this.status.className = 'ai-sql-status muted';
    }
  }

  _show() {
    const result = this.result;
    this.status.textContent = [usageLine(result.usage), result.model].filter(Boolean).join(' · ');
    const parts = [];
    if (result.truncated) parts.push(h('p', { class: 'result-warning', text: t('The answer was cut off.') }));
    if (result.kind === 'dml') {
      parts.push(
        h('p', {
          class: 'ai-sql-modifying',
          text: result.plan_mode === 'analyze' ?
            t('The statement changes data. It was executed for the plan and rolled back.') :
            t('The statement changes data. It was only planned, not executed.'),
        }),
      );
    }
    const assessment = h('div', { class: 'ai-optimize-assessment' });
    renderAnswer(assessment, withoutSqlBlocks(result.answer));
    parts.push(assessment, ...this._improved(), ...this._indexes());
    if (result.plan) {
      parts.push(
        h(
          'details',
          { class: 'ai-explain-sql' },
          h('summary', { text: result.plan_mode === 'analyze' ? t('Execution plan (EXPLAIN ANALYZE)') : t('Execution plan (EXPLAIN)') }),
          h('pre', { class: 'ai-code mono' }, h('code', { text: JSON.stringify(result.plan, null, 2) })),
        ),
      );
    }
    this.output.replaceChildren(...parts);
  }

  _improved() {
    const result = this.result;
    if (!result.sql) return [h('p', { class: 'muted', text: t('The assistant did not suggest a rewritten statement.') })];
    const diff = diffWords(this.original, fixedStatement(this.original, result.sql, true));
    const actions = h('div', { class: 'ai-sql-actions' });
    if (this.spec.onApply && hasChanges(diff)) {
      actions.append(
        h('button', {
          class: 'btn btn-primary btn-small',
          type: 'button',
          text: t('Apply'),
          title: t('Replace the statement in the editor (not run)'),
          on: { click: () => this.spec.onApply({ original: this.original, sql: result.sql, statement: result.statement ?? null }) },
        }),
      );
    }
    actions.append(h('button', { class: 'btn btn-small', type: 'button', text: t('Copy'), on: { click: () => copySql(result.sql) } }));
    return [
      h('p', { class: 'ai-fix-label', text: hasChanges(diff) ? t('Improved statement (changes marked):') : t('The improved statement is the same as the original.') }),
      diffElement(diff),
      ...(result.modifying && result.kind !== 'dml' ?
        [h('p', { class: 'ai-sql-modifying', text: t('Changes data or the structure of the database – check it carefully before running it.') })] :
        []),
      actions,
    ];
  }

  _indexes() {
    const indexes = this.result.indexes ?? [];
    if (!indexes.length) return [];
    return [
      h('h4', { class: 'ai-optimize-heading', text: t('Index suggestions') }),
      h(
        'ul',
        { class: 'ai-optimize-indexes' },
        indexes.map((index) => {
          const canOpen = Boolean(index.dialog && index.schema && index.table && this.spec.onCreateIndex);
          const note = !index.dialog ?
            t('The index dialog cannot express this ({what}); copy it instead.', {
              what: (index.unsupported ?? []).map((what) => UNSUPPORTED[what]?.() ?? what).join(', '),
            }) :
            !index.schema ?
              t('The table is not among the tables of the statement; copy it instead.') :
              null;
          return h(
            'li',
            { class: 'ai-optimize-index' },
            index.reason ? h('p', { class: 'ai-optimize-reason', text: index.reason }) : null,
            h('pre', { class: 'ai-code mono' }, h('code', { text: `${index.sql};` })),
            note ? h('p', { class: 'muted ai-optimize-note', text: note }) : null,
            h(
              'div',
              { class: 'ai-sql-actions' },
              canOpen ?
                h('button', {
                  class: 'btn btn-primary btn-small',
                  type: 'button',
                  text: t('Create index …'),
                  title: t('Open the index dialog with this suggestion (SQL preview, run only there)'),
                  on: { click: () => this.spec.onCreateIndex(index) },
                }) :
                null,
              h('button', { class: 'btn btn-small', type: 'button', text: t('Copy'), on: { click: () => copySql(`${index.sql};`) } }),
            ),
          );
        }),
      ),
    ];
  }
}

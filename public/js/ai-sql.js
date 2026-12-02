// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// SQL from a question (AI assistant, task "sql"): conversation state, scope
// and the text changes for inserting generated SQL into the query editor.
// No DOM here, so it can be tested in Node; the panel is ai-sql-panel.js.

/** Earlier turns sent along with a follow-up (the backend accepts 5). */
export const MAX_ROUNDS = 5;

/** Length limit of a question (backend: 10 000 characters). */
export const MAX_QUESTION = 10000;

/** Node types of the object tree whose metadata names a table or view. */
const RELATION_TYPES = new Set(['table', 'partitioned_table', 'view', 'materialized_view']);

/**
 * A short conversation: the questions asked so far and the SQL each answer
 * contained. Kept in the state of the query tool tab only.
 */
export class SqlConversation {
  constructor(maxRounds = MAX_ROUNDS) {
    this.maxRounds = maxRounds;
    this.turns = [];
  }

  get length() {
    return this.turns.length;
  }

  /** SQL of the newest answer that contained one (or null). */
  get lastSql() {
    for (let i = this.turns.length - 1; i >= 0; i -= 1) if (this.turns[i].sql) return this.turns[i].sql;
    return null;
  }

  /**
   * Request body of the next question: the question, the scope and the
   * earlier turns (at most maxRounds, the newest).
   * @param {string} question
   * @param {{schema?: string, tables?: Array<[string, string]>}} [scope]
   */
  payload(question, scope = {}) {
    const body = { question: question.trim(), ...scope };
    const history = this.turns.slice(-this.maxRounds).map((turn) => (turn.sql ? { question: turn.question, sql: turn.sql } : { question: turn.question }));
    if (history.length) body.history = history;
    return body;
  }

  /** Remember an answered question. */
  add(question, sql) {
    this.turns.push({ question: question.trim(), sql: sql ?? null });
  }

  reset() {
    this.turns = [];
  }

  /** All questions of the conversation as one text (for the query history). */
  prompt() {
    return this.turns
      .map((turn) => turn.question)
      .join('\n')
      .slice(0, MAX_QUESTION);
  }
}

/**
 * What the assistant may look at, derived from the node selected in the tree:
 * the table (if a table or view of this database is selected), its schema and
 * always the whole database. The first choice is the default.
 * @param {?{type: string, metadata?: object}} node
 * @param {{connId: number|string, dbname: string}} context
 * @returns {Array<{id: 'tables'|'schema'|'database', schema?: string, table?: string}>}
 */
export function scopeChoices(node, { connId, dbname }) {
  const m = node?.metadata;
  const here = m && String(m.conn_id) === String(connId) && m.dbname === dbname;
  const choices = [];
  if (here && m.schema && m.table && RELATION_TYPES.has(node.type)) {
    choices.push({ id: 'tables', schema: m.schema, table: m.table });
  }
  if (here && m.schema) choices.push({ id: 'schema', schema: m.schema });
  choices.push({ id: 'database' });
  return choices;
}

/** Request fields of a scope choice. */
export function scopePayload(choice) {
  if (choice?.id === 'tables') return { tables: [[choice.schema, choice.table]] };
  if (choice?.id === 'schema') return { schema: choice.schema };
  return {};
}

const FENCES = [/```[ \t]*sql[ \t]*\r?\n[\s\S]*?(?:```|$)/iu, /```[ \t]*\r?\n[\s\S]*?(?:```|$)/u];

/**
 * The answer without the code block the SQL was taken from (the backend takes
 * the first ```sql block, else the first unnamed one): the explanation.
 * @param {string} answer
 * @param {?string} sql
 */
export function explanationOf(answer, sql) {
  const text = String(answer ?? '');
  if (!sql) return text.trim();
  for (const fence of FENCES) {
    const match = fence.exec(text);
    if (match) return (text.slice(0, match.index) + text.slice(match.index + match[0].length)).replace(/\n{3,}/gu, '\n\n').trim();
  }
  return text.trim();
}

/** SQL as inserted: trimmed, ending with a semicolon. */
export function normaliseSql(sql) {
  const text = String(sql ?? '').trim();
  return !text || text.endsWith(';') ? text : `${text};`;
}

/**
 * Change that puts sql in place of the selection from..to of doc, separated
 * from the text around it by a blank line.
 * @returns {{from: number, to: number, insert: string, cursor: number}}
 */
export function insertion(doc, from, to, sql) {
  const before = doc.slice(0, from);
  const after = doc.slice(to);
  const text = normaliseSql(sql);
  let prefix = '';
  if (before.trim()) prefix = before.endsWith('\n\n') ? '' : before.endsWith('\n') ? '\n' : '\n\n';
  let suffix = '';
  if (after.trim()) suffix = after.startsWith('\n\n') ? '' : after.startsWith('\n') ? '\n' : '\n\n';
  return { from, to, insert: prefix + text + suffix, cursor: from + prefix.length + text.length };
}

/** Change that replaces the whole of doc with sql. */
export function replacement(doc, sql) {
  const text = normaliseSql(sql);
  return { from: 0, to: doc.length, insert: text, cursor: text.length };
}

const compact = (sql) =>
  String(sql ?? '')
    .replace(/\s+/gu, ' ')
    .replace(/[\s;]+$/u, '')
    .trim();

/**
 * The question to store with a run in the query history: that of the
 * generated SQL inserted last, if the executed SQL still contains it
 * (whitespace and the final semicolon do not matter).
 * @param {?{prompt: string, sql: string}} origin
 * @param {string} sql  the executed SQL
 * @returns {?string}
 */
export function aiPromptFor(origin, sql) {
  if (!origin?.prompt || !origin.sql) return null;
  const generated = compact(origin.sql);
  return generated && compact(sql).includes(generated) ? origin.prompt : null;
}

/**
 * What "Explain SQL" in the editor sends: the selection, else the whole text
 * with the cursor position (the backend explains the statement there, split
 * like a run). null if there is nothing to explain.
 * @param {string} doc
 * @param {number} from  selection start (the cursor if empty)
 * @param {number} to    selection end
 * @returns {?{sql: string, cursor?: number, offset: number}}  offset: where sql starts in doc
 */
export function explainRequest(doc, from, to) {
  const selected = doc.slice(from, to);
  if (from !== to && selected.trim()) return { sql: selected, offset: from };
  if (!doc.trim()) return null;
  return { sql: doc, cursor: from, offset: 0 };
}

/**
 * Range of the explained SQL in the editor text: the statement the backend
 * chose ({offset, length} within the sent SQL) or the whole sent SQL.
 * @param {{sql: string, offset: number}} request
 * @param {?{offset: number, length: number}} statement
 * @returns {{from: number, to: number}}
 */
export function explainedRange(request, statement) {
  if (statement) return { from: request.offset + statement.offset, to: request.offset + statement.offset + statement.length };
  return { from: request.offset, to: request.offset + request.sql.length };
}

// Comments and blank lines in front of a statement
const LEADING_COMMENTS = /^(?:\s*(?:--[^\n]*(?:\n|$)|\/\*[\s\S]*?\*\/))*\s*/u;

/**
 * Text that replaces a failed statement: the corrected SQL, keeping the
 * comments in front of the original statement (the assistant usually drops
 * them) and without a final semicolon when the script has one after the
 * statement.
 * @param {string} original    the statement as in the editor (without its semicolon)
 * @param {string} suggestion  the corrected SQL of the assistant
 * @param {boolean} semicolonFollows
 */
export function fixedStatement(original, suggestion, semicolonFollows) {
  let text = String(suggestion ?? '').trim();
  if (semicolonFollows) text = text.replace(/\s*;+$/u, '');
  const comments = LEADING_COMMENTS.exec(original)[0];
  if (comments.trim() && !text.startsWith(comments.trim())) text = comments + text;
  return text;
}

/**
 * Change that replaces exactly the failed statement range.from..range.to of
 * doc with the corrected SQL; null if the editor no longer holds the original
 * statement there.
 * @param {string} doc
 * @param {{from: number, to: number}} range
 * @param {string} original    the statement text sent to the assistant
 * @param {string} suggestion
 * @returns {?{from: number, to: number, insert: string}}
 */
export function statementChange(doc, range, original, suggestion) {
  if (doc.slice(range.from, range.to) !== original) return null;
  const semicolonFollows = /^\s*;/u.test(doc.slice(range.to));
  return { from: range.from, to: range.to, insert: fixedStatement(original, suggestion, semicolonFollows) };
}

const ALL_FENCES = /```[ \t]*(?:sql)?[ \t]*\r?\n[\s\S]*?(?:```|$)/giu;

/**
 * The answer without any of its SQL blocks (task "optimize": the improved
 * statement and the index suggestions are shown separately).
 * @param {string} answer
 */
export function withoutSqlBlocks(answer) {
  return String(answer ?? '')
    .replace(ALL_FENCES, '')
    .replace(/\n{3,}/gu, '\n\n')
    .trim();
}

/**
 * Initial values of the index dialog (createIndex in structure.js) for an
 * index suggestion of the assistant (Service::AI::Suggestion).
 * @param {{name?: string, key_lines: string[], unique?: boolean, method?: string, include?: string[],
 *   where?: string, tablespace?: string, concurrently?: boolean}} index
 * @returns {Record<string, string|boolean>}
 */
export function indexDialogValues(index) {
  return {
    name: index.name ?? '',
    keys: (index.key_lines ?? []).join('\n'),
    unique: Boolean(index.unique),
    method: index.method ?? '',
    include: (index.include ?? []).join(', '),
    where: index.where ?? '',
    tablespace: index.tablespace ?? '',
    concurrently: Boolean(index.concurrently),
  };
}

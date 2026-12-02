// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Entries of PostgreSQL server log files for the log viewer (log-viewer.js):
// stderr text, csvlog and jsonlog; no DOM here, so it can be tested in Node.

/** Columns of csvlog (PostgreSQL 14+; older files simply have fewer). */
export const CSV_COLUMNS = [
  'log_time', 'user_name', 'database_name', 'process_id', 'connection_from', 'session_id', 'session_line_num',
  'command_tag', 'session_start_time', 'virtual_transaction_id', 'transaction_id', 'error_severity',
  'sql_state_code', 'message', 'detail', 'hint', 'internal_query', 'internal_query_pos', 'context', 'query',
  'query_pos', 'location', 'application_name', 'backend_type', 'leader_pid', 'query_id',
];

/** Severities, mildest first (as log_min_messages orders them for the server log). */
export const SEVERITIES = ['DEBUG', 'INFO', 'NOTICE', 'WARNING', 'ERROR', 'LOG', 'FATAL', 'PANIC'];

// Severity words of translated servers (lc_messages) → the English ones
const TRANSLATED = {
  FEHLER: 'ERROR',
  WARNUNG: 'WARNING',
  HINWEIS: 'NOTICE',
  PANIK: 'PANIC',
  ERREUR: 'ERROR',
  ATTENTION: 'WARNING',
  ERRORE: 'ERROR',
  ATTENZIONE: 'WARNING',
};

// Lines that continue the entry before them
const SECONDARY = ['DETAIL', 'HINT', 'CONTEXT', 'STATEMENT', 'QUERY', 'LOCATION', 'TIPP', 'ZUSAMMENHANG', 'ANWEISUNG', 'ANFRAGE', 'ORT'];

const SEVERITY_WORD = /(?:^|\s)([A-ZÄÖÜ]+[1-5]?):\s{2}/u;

/** English severity of a word ("DEBUG2" → DEBUG, "FEHLER" → ERROR), or null. */
export function severityOf(word) {
  if (!word) return null;
  const upper = word.toUpperCase().replace(/^DEBUG[1-5]$/u, 'DEBUG');
  const english = TRANSLATED[upper] ?? upper;
  return SEVERITIES.includes(english) ? english : null;
}

/**
 * Entries of a stderr log: a line with a severity word starts an entry,
 * DETAIL/HINT/STATEMENT … lines and indented lines belong to it.
 * @returns {Array<{severity: string|null, text: string}>}
 */
export function textEntries(text) {
  const entries = [];
  for (const line of text.split('\n')) {
    if (line === '') continue;
    const word = SEVERITY_WORD.exec(line)?.[1] ?? null;
    const continues = /^\s/u.test(line) || (word !== null && SECONDARY.includes(word.toUpperCase()));
    if (continues && entries.length) {
      entries[entries.length - 1].text += `\n${line}`;
    } else {
      entries.push({ severity: severityOf(word), text: line });
    }
  }
  return entries;
}

/** Rows of CSV text (quotes, doubled quotes and line breaks within fields). */
export function parseCsv(text) {
  const rows = [];
  let row = [];
  let field = '';
  let quoted = false;
  for (let i = 0; i < text.length; i++) {
    const char = text[i];
    if (quoted) {
      if (char === '"' && text[i + 1] === '"') {
        field += '"';
        i++;
      } else if (char === '"') {
        quoted = false;
      } else {
        field += char;
      }
    } else if (char === '"') {
      quoted = true;
    } else if (char === ',') {
      row.push(field);
      field = '';
    } else if (char === '\n') {
      row.push(field);
      rows.push(row);
      row = [];
      field = '';
    } else if (char !== '\r') {
      field += char;
    }
  }
  if (field !== '' || row.length) {
    row.push(field);
    rows.push(row);
  }
  return rows;
}

/** Entries of a csvlog block: {severity, time, user, database, pid, message, detail, hint, query, …}. */
export function csvEntries(text) {
  return parseCsv(text).map((fields) => {
    const record = Object.fromEntries(CSV_COLUMNS.map((name, index) => [name, fields[index] ?? '']));
    return normalized({
      time: record.log_time,
      user: record.user_name,
      database: record.database_name,
      pid: record.process_id,
      severity: record.error_severity,
      sqlstate: record.sql_state_code,
      message: record.message,
      detail: record.detail,
      hint: record.hint,
      context: record.context,
      query: record.query,
      application: record.application_name,
    });
  });
}

/** Entries of a jsonlog block (one JSON object per line; broken lines kept as text). */
export function jsonEntries(text) {
  const entries = [];
  for (const line of text.split('\n')) {
    if (!line.trim()) continue;
    let record;
    try {
      record = JSON.parse(line);
    } catch {
      entries.push(normalized({ message: line }));
      continue;
    }
    entries.push(
      normalized({
        time: record.timestamp,
        user: record.user,
        database: record.dbname,
        pid: record.pid,
        severity: record.error_severity,
        sqlstate: record.state_code,
        message: record.message,
        detail: record.detail,
        hint: record.hint,
        context: record.context,
        query: record.statement,
        application: record.application_name,
      }),
    );
  }
  return entries;
}

function normalized(entry) {
  const severity = severityOf(entry.severity);
  const text = [entry.message, entry.detail && `DETAIL:  ${entry.detail}`, entry.hint && `HINT:  ${entry.hint}`, entry.query && `STATEMENT:  ${entry.query}`]
    .filter(Boolean)
    .join('\n');
  return { ...entry, severity, text };
}

/** Entries of a block in the format of its file ('csv' | 'json' | 'text'). */
export function logEntries(format, text) {
  if (format === 'csv') return csvEntries(text);
  if (format === 'json') return jsonEntries(text);
  return textEntries(text);
}

/**
 * Entries matching the filter.
 * @param {Array<{severity: string|null, text: string}>} entries
 * @param {{minimum?: string, text?: string}} filter  minimum: e.g. 'WARNING' (WARNING and worse; LOG counts as informational)
 */
export function filterEntries(entries, { minimum = '', text = '' } = {}) {
  const needle = text.trim().toLowerCase();
  const rank = (severity) => {
    // LOG is informational for reading, although the server ranks it high
    if (severity === 'LOG') return SEVERITIES.indexOf('INFO');
    return SEVERITIES.indexOf(severity);
  };
  return entries.filter(
    (entry) =>
      (!minimum || (entry.severity !== null && rank(entry.severity) >= rank(minimum))) &&
      (!needle || entry.text.toLowerCase().includes(needle)),
  );
}

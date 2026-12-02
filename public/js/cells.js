// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Cell rendering shared by the query result grid and the table data grid.

import { h } from './dom.js';

const NUMERIC_TYPES = new Set(['int2', 'int4', 'int8', 'float4', 'float8', 'numeric', 'oid', 'money']);

export function isNumericType(type) {
  return NUMERIC_TYPES.has(type);
}

/** Tabulator formatter: NULL, booleans and JSON values rendered safely (no HTML). */
export function formatCell(cell) {
  const value = cell.getValue();
  if (value === null || value === undefined) return h('span', { class: 'cell-null', text: 'NULL' });
  if (typeof value === 'boolean') return h('span', { class: 'cell-bool', text: value ? 'true' : 'false' });
  if (typeof value === 'object') return h('span', { class: 'cell-json', text: JSON.stringify(value) });
  return h('span', { text: String(value) });
}

/** Quote an SQL identifier like PostgreSQL's quote_ident (always quoted). */
export function quoteIdent(name) {
  return `"${String(name).replaceAll('"', '""')}"`;
}

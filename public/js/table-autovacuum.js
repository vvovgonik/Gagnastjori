// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Autovacuum storage parameters of the table dialog (tables.js); no DOM
// here, so it can be tested in Node.

/**
 * Keys of the dialog: each parameter for the table and, where PostgreSQL
 * has one, for its TOAST table ("toast." + name).
 * @param {Array<{name: string, toast: boolean}>} parameters  from .../ddl/table/options
 * @param {boolean} hasToast  the table has a TOAST table
 */
export function autovacuumKeys(parameters, hasToast) {
  return parameters.flatMap((parameter) => [parameter.name, ...(hasToast && parameter.toast ? [`toast.${parameter.name}`] : [])]);
}

/**
 * Changes for ALTER TABLE ... SET / RESET: only what differs from the
 * stored parameters; an emptied field resets the parameter (null).
 * @param {string[]} keys
 * @param {Record<string, string>} stored  props.autovacuum (pg_class.reloptions)
 * @param {Record<string, string>} current  values of the dialog ('' = not set)
 * @returns {Record<string, string|null>|''}  '' when nothing changed (no request part)
 */
export function autovacuumChanges(keys, stored, current) {
  const changes = {};
  for (const key of keys) {
    const before = String(stored[key] ?? '').trim();
    const now = String(current[key] ?? '').trim();
    if (before !== now) changes[key] = now === '' ? null : now;
  }
  return Object.keys(changes).length ? changes : '';
}

/** Placeholder of a field: the global value of the server setting (with unit). */
export function globalPlaceholder(parameter) {
  if (parameter.global === null || parameter.global === undefined) return '';
  if (parameter.type === 'bool') return parameter.global === 'on' ? 'on' : 'off';
  return parameter.unit ? `${parameter.global} ${parameter.unit}` : String(parameter.global);
}

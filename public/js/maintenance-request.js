// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Request body of the VACUUM/ANALYZE/REINDEX dialog (maintenance.js); no DOM
// here, so it can be tested in Node.

/** Options PostgreSQL refuses or ignores together with FULL. */
export const NOT_WITH_FULL = ['parallel', 'index_cleanup', 'truncate', 'process_toast', 'disable_page_skipping'];

/** REINDEX options PostgreSQL refuses for the system catalogs. */
export const NOT_WITH_SYSTEM = ['concurrently', 'tablespace'];

/**
 * Request body of the dialog's values (only options that differ from the
 * defaults, so the statement stays short).
 * @param {Array<{name: string, type: string, default?: boolean}>} specs
 * @param {Record<string, string|boolean>} values  checkbox → boolean, others → text
 * @param {{tables?: Array<[string, string]>, schema?: string, system?: boolean}} target
 * @param {string} [columns]  comma-separated column names (ANALYZE of one table)
 */
export function maintenanceRequest(specs, values, target, columns = '') {
  const options = {};
  for (const spec of specs) {
    const value = values[spec.name];
    if (spec.type === 'bool') {
      if (Boolean(value) !== Boolean(spec.default)) options[spec.name] = Boolean(value);
    } else if (spec.type === 'integer') {
      if (String(value ?? '').trim() !== '') options[spec.name] = Number(value);
    } else if (String(value ?? '').trim() !== '') {
      options[spec.name] = String(value).trim();
    }
  }
  if (options.full) for (const name of NOT_WITH_FULL) delete options[name];
  if (target.system) for (const name of NOT_WITH_SYSTEM) delete options[name];
  const body = { ...target, options };
  const list = String(columns ?? '')
    .split(',')
    .map((name) => name.trim())
    .filter(Boolean);
  if (list.length) body.columns = list;
  return body;
}


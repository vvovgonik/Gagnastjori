// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Rows of the maintenance status tab (maintenance-status.js) from the answer
// of GET .../maintenance/status; no DOM here, so it can be tested in Node.

/** Hints that call for action (others, like never_vacuumed, only inform). */
export const WARNING_HINTS = ['autovacuum_off', 'autovacuum_global_off', 'not_processed', 'many_dead', 'track_counts_off', 'wraparound'];

/** The later of a manual and an automatic run: {at, auto} or null. */
export function lastRun(manual, automatic) {
  if (!manual && !automatic) return null;
  if (!automatic || (manual && Date.parse(manual) >= Date.parse(automatic))) return { at: manual, auto: false };
  return { at: automatic, auto: true };
}

const sum = (...values) => (values.every((value) => value === null || value === undefined) ? null : values.reduce((total, value) => total + (value ?? 0), 0));

/**
 * Grid row of a table of the status answer.
 * @param {object} table  one entry of `tables`
 * @returns {object} the table plus id, dead_share (0–100 or null), last_vacuum_run, last_analyze_run,
 *   vacuum_time_ms, analyze_time_ms, attention (any hint that calls for action or a due run)
 */
export function statusRow(table) {
  const live = table.n_live_tup;
  const dead = table.n_dead_tup;
  const total = (live ?? 0) + (dead ?? 0);
  const due = table.due ?? {};
  return {
    ...table,
    id: `${table.schema}.${table.name}`,
    dead_share: dead === null || dead === undefined || total === 0 ? null : (dead / total) * 100,
    last_vacuum_run: lastRun(table.last_vacuum, table.last_autovacuum),
    last_analyze_run: lastRun(table.last_analyze, table.last_autoanalyze),
    vacuum_time_ms: sum(table.total_vacuum_time, table.total_autovacuum_time),
    analyze_time_ms: sum(table.total_analyze_time, table.total_autoanalyze_time),
    attention: Boolean(due.vacuum || due.insert || due.analyze || due.wraparound) || (table.hints ?? []).some((hint) => WARNING_HINTS.includes(hint)),
  };
}

/** Tables to maintain: [[schema, name], ...] of the rows the command can process (VACUUM: no foreign tables). */
export function maintenanceTargets(rows, command) {
  return rows.filter((row) => command !== 'vacuum' || row.kind !== 'foreign_table').map((row) => [row.schema, row.name]);
}

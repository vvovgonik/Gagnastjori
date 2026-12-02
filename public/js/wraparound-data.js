// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Transaction ID / MultiXact wraparound (GET .../wraparound, Service::Wraparound)
// for the monitor and the object tree; no DOM here, so it can be tested in Node.

/** Levels from harmless to severe. */
export const LEVELS = ['normal', 'forced', 'failsafe', 'warning', 'critical'];

/** Levels from which PostgreSQL itself warns or refuses new IDs. */
export function isAlarming(level) {
  return level === 'warning' || level === 'critical';
}

/**
 * Bar of an age against the wraparound point.
 * @param {{age: number, thresholds: Record<string, number>}|null} state  from wraparound_state
 * @param {number} limit  wraparound point (ages)
 * @returns {{percent: number, markers: Array<{level: string, percent: number}>}|null}
 */
export function bar(state, limit) {
  if (!state || !limit) return null;
  const percent = (value) => Math.min(100, Math.max(0, (value / limit) * 100));
  return {
    percent: percent(state.age),
    markers: ['forced', 'failsafe', 'warning'].map((level) => ({ level, percent: percent(state.thresholds[level]) })),
  };
}

/** Age that holds back freezing: the oldest of the XIDs of a transaction, prepared transaction or slot. */
export function blockerAge(row) {
  const ages = [row.xid_age, row.xmin_age, row.catalog_xmin_age].filter((age) => age !== null && age !== undefined);
  return ages.length ? Math.max(...ages) : null;
}

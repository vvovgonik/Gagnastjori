// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// State of an index for the tree and the index overview; no DOM here, so it
// can be tested in Node.

/** Leftovers of a failed REINDEX CONCURRENTLY are named …_ccnew, …_ccold (maybe with a number). */
export const LEFTOVER_NAME = /_cc(?:new|old)\d*$/u;

/**
 * @param {{name?: string, is_valid: boolean, is_leftover?: boolean, scans?: number|null,
 *   is_unique?: boolean, is_primary?: boolean, has_constraint?: boolean}} index
 * @returns {'leftover'|'invalid'|'unused'|'valid'}
 *   unused: no scans since the statistics reset and no constraint or uniqueness to enforce
 */
export function indexStatus(index) {
  if (!index.is_valid) return (index.is_leftover ?? LEFTOVER_NAME.test(index.name ?? '')) ? 'leftover' : 'invalid';
  if (index.scans === 0 && !index.is_unique && !index.is_primary && !index.has_constraint) return 'unused';
  return 'valid';
}

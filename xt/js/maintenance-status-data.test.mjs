// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Rows of the maintenance status tab (public/js/maintenance-status-data.js):
// run with `node --test xt/js/` or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { lastRun, maintenanceTargets, statusRow } from '../../public/js/maintenance-status-data.js';

describe('lastRun', () => {
  it('takes the later run', () => {
    assert.equal(lastRun(null, null), null);
    assert.deepEqual(lastRun('2026-11-29T10:00:00Z', null), { at: '2026-11-29T10:00:00Z', auto: false });
    assert.deepEqual(lastRun(null, '2026-11-29T10:00:00Z'), { at: '2026-11-29T10:00:00Z', auto: true });
    assert.deepEqual(lastRun('2026-11-29T09:00:00Z', '2026-11-29T10:00:00Z'), { at: '2026-11-29T10:00:00Z', auto: true });
    assert.deepEqual(lastRun('2026-11-29T11:00:00+01:00', '2026-11-29T09:59:00Z'), { at: '2026-11-29T11:00:00+01:00', auto: false });
  });
});

describe('statusRow', () => {
  const table = {
    schema: 'shop', name: 'orders', kind: 'table', n_live_tup: 750, n_dead_tup: 250,
    total_vacuum_time: 10, total_autovacuum_time: 5.5, hints: [], due: { vacuum: false, insert: false, analyze: false, wraparound: false },
  };

  it('adds share of dead rows, times and the id', () => {
    const row = statusRow(table);
    assert.equal(row.id, 'shop.orders');
    assert.equal(row.dead_share, 25);
    assert.equal(row.vacuum_time_ms, 15.5);
    assert.equal(row.analyze_time_ms, null, 'no times before PostgreSQL 18');
    assert.equal(row.attention, false);
    assert.equal(statusRow({ ...table, n_live_tup: 0, n_dead_tup: 0 }).dead_share, null, 'empty table');
    assert.equal(statusRow({ ...table, n_dead_tup: null }).dead_share, null, 'no statistics');
  });

  it('needs attention when a run is due or a hint warns', () => {
    assert.equal(statusRow({ ...table, due: { ...table.due, analyze: true } }).attention, true);
    assert.equal(statusRow({ ...table, hints: ['autovacuum_off'] }).attention, true);
    assert.equal(statusRow({ ...table, hints: ['never_vacuumed'] }).attention, false, 'information only');
  });
});

describe('maintenanceTargets', () => {
  const rows = [{ schema: 's', name: 'a', kind: 'table' }, { schema: 's', name: 'f', kind: 'foreign_table' }, { schema: 's', name: 'p', kind: 'partitioned_table' }];

  it('VACUUM leaves out foreign tables', () => {
    assert.deepEqual(maintenanceTargets(rows, 'vacuum'), [['s', 'a'], ['s', 'p']]);
  });

  it('ANALYZE takes them', () => {
    assert.equal(maintenanceTargets(rows, 'analyze').length, 3);
  });
});

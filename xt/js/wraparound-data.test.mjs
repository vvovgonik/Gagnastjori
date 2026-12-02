// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Wraparound helpers (public/js/wraparound-data.js):
// run with `node --test xt/js/` or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { bar, blockerAge, isAlarming } from '../../public/js/wraparound-data.js';

const limit = 2_147_483_647;
const thresholds = { forced: 200_000_000, failsafe: 1_600_000_000, warning: limit - 40_000_000, critical: limit - 3_000_000 };

describe('bar', () => {
  it('places the age and the thresholds', () => {
    const result = bar({ age: limit / 2, thresholds }, limit);
    assert.equal(result.percent, 50);
    assert.deepEqual(result.markers.map((m) => m.level), ['forced', 'failsafe', 'warning']);
    assert.ok(Math.abs(result.markers[0].percent - 9.31) < 0.01);
  });

  it('stays within 0–100 %', () => {
    assert.equal(bar({ age: limit * 2, thresholds }, limit).percent, 100);
    assert.equal(bar(null, limit), null);
  });
});

describe('blockerAge', () => {
  it('takes the oldest ID', () => {
    assert.equal(blockerAge({ xid_age: 10, xmin_age: 30 }), 30);
    assert.equal(blockerAge({ xmin_age: null, catalog_xmin_age: 7 }), 7);
    assert.equal(blockerAge({}), null);
  });
});

describe('isAlarming', () => {
  it('from the warning level on', () => {
    assert.deepEqual(['normal', 'forced', 'failsafe', 'warning', 'critical'].map(isAlarming), [false, false, false, true, true]);
  });
});

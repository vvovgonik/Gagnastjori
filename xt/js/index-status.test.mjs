// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// State of an index (public/js/index-status.js):
// run with `node --test xt/js/` or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { indexStatus } from '../../public/js/index-status.js';

describe('indexStatus', () => {
  it('tells invalid indexes from leftovers', () => {
    assert.equal(indexStatus({ name: 'dups_v', is_valid: false, is_leftover: false }), 'invalid');
    assert.equal(indexStatus({ name: 'dups_v_ccnew', is_valid: false, is_leftover: true }), 'leftover');
    assert.equal(indexStatus({ name: 'dups_v_ccold2', is_valid: false }), 'leftover', 'by name without the flag');
    assert.equal(indexStatus({ name: 'x_ccnew', is_valid: true }), 'valid', 'a valid index is no leftover');
  });

  it('finds unused indexes that enforce nothing', () => {
    assert.equal(indexStatus({ is_valid: true, scans: 0 }), 'unused');
    assert.equal(indexStatus({ is_valid: true, scans: 0, is_unique: true }), 'valid');
    assert.equal(indexStatus({ is_valid: true, scans: 0, has_constraint: true }), 'valid');
    assert.equal(indexStatus({ is_valid: true, scans: 3 }), 'valid');
    assert.equal(indexStatus({ is_valid: true, scans: null }), 'valid', 'no statistics');
  });
});

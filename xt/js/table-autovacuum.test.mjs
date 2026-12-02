// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Autovacuum parameters of the table dialog (public/js/table-autovacuum.js):
// run with `node --test xt/js/` or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { autovacuumChanges, autovacuumKeys, globalPlaceholder } from '../../public/js/table-autovacuum.js';

const parameters = [
  { name: 'autovacuum_enabled', type: 'bool', toast: true, global: 'on' },
  { name: 'autovacuum_analyze_threshold', type: 'integer', toast: false, global: '50' },
  { name: 'autovacuum_vacuum_cost_delay', type: 'real', toast: true, global: '2', unit: 'ms' },
];

describe('autovacuumKeys', () => {
  it('adds the TOAST variants where there are some', () => {
    assert.deepEqual(autovacuumKeys(parameters, true), [
      'autovacuum_enabled',
      'toast.autovacuum_enabled',
      'autovacuum_analyze_threshold',
      'autovacuum_vacuum_cost_delay',
      'toast.autovacuum_vacuum_cost_delay',
    ]);
    assert.equal(autovacuumKeys(parameters, false).length, 3, 'no TOAST table');
  });
});

describe('autovacuumChanges', () => {
  const keys = autovacuumKeys(parameters, true);

  it('sends only changes, empty fields reset', () => {
    const stored = { autovacuum_enabled: 'false', autovacuum_analyze_threshold: '500' };
    const current = { autovacuum_enabled: 'false', autovacuum_analyze_threshold: '', 'toast.autovacuum_vacuum_cost_delay': ' 0.5 ' };
    assert.deepEqual(autovacuumChanges(keys, stored, current), { autovacuum_analyze_threshold: null, 'toast.autovacuum_vacuum_cost_delay': '0.5' });
  });

  it('nothing changed', () => {
    assert.equal(autovacuumChanges(keys, { autovacuum_enabled: 'false' }, { autovacuum_enabled: 'false' }), '');
  });
});

describe('globalPlaceholder', () => {
  it('shows the server setting', () => {
    assert.equal(globalPlaceholder(parameters[0]), 'on');
    assert.equal(globalPlaceholder(parameters[1]), '50');
    assert.equal(globalPlaceholder(parameters[2]), '2 ms');
    assert.equal(globalPlaceholder({ type: 'integer', global: null }), '');
  });
});

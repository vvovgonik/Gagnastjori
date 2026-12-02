// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Request body of the VACUUM/ANALYZE/REINDEX dialog (public/js/maintenance-request.js):
// run with `node --test xt/js/` or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { maintenanceRequest } from '../../public/js/maintenance-request.js';

const specs = [
  { name: 'full', type: 'bool', default: false },
  { name: 'verbose', type: 'bool', default: false },
  { name: 'analyze', type: 'bool', default: false },
  { name: 'index_cleanup', type: 'choice', choices: ['auto', 'on', 'off'] },
  { name: 'truncate', type: 'bool', default: true },
  { name: 'parallel', type: 'integer', min: 0, max: 1024 },
  { name: 'buffer_usage_limit', type: 'size' },
];

describe('maintenanceRequest', () => {
  it('sends only what differs from the defaults', () => {
    const values = { full: false, verbose: true, analyze: false, index_cleanup: '', truncate: true, parallel: '', buffer_usage_limit: ' ' };
    assert.deepEqual(maintenanceRequest(specs, values, { tables: [['public', 'orders']] }), {
      tables: [['public', 'orders']],
      options: { verbose: true },
    });
  });

  it('sends switched-off defaults, choices, numbers and sizes', () => {
    const values = { truncate: false, index_cleanup: 'off', parallel: '4', buffer_usage_limit: ' 256kB ' };
    assert.deepEqual(maintenanceRequest(specs, values, { schema: 'shop' }).options, {
      index_cleanup: 'off',
      truncate: false,
      parallel: 4,
      buffer_usage_limit: '256kB',
    });
    assert.equal(maintenanceRequest(specs, { parallel: '0' }, {}).options.parallel, 0, 'PARALLEL 0 is a value');
  });

  it('leaves out what FULL does not take', () => {
    const values = { full: true, truncate: false, index_cleanup: 'on', parallel: '2', buffer_usage_limit: '1MB' };
    assert.deepEqual(maintenanceRequest(specs, values, {}).options, { full: true, buffer_usage_limit: '1MB' });
  });

  it('adds the columns', () => {
    assert.deepEqual(maintenanceRequest(specs, { analyze: true }, { tables: [['public', 'a']] }, ' id, , Total ').columns, ['id', 'Total']);
    assert.equal(maintenanceRequest(specs, {}, {}, '').columns, undefined);
  });

  const reindex = [
    { name: 'concurrently', type: 'bool', default: false, initial: true },
    { name: 'tablespace', type: 'name', choices: ['pg_default', 'fast'] },
    { name: 'verbose', type: 'bool', default: false },
  ];

  it('sends CONCURRENTLY and the tablespace of REINDEX', () => {
    assert.deepEqual(maintenanceRequest(reindex, { concurrently: true, tablespace: 'fast', verbose: false }, { schema: 'shop' }), {
      schema: 'shop',
      options: { concurrently: true, tablespace: 'fast' },
    });
    assert.deepEqual(maintenanceRequest(reindex, { concurrently: false, tablespace: '' }, {}).options, {});
  });

  it('leaves out what REINDEX SYSTEM does not take', () => {
    assert.deepEqual(maintenanceRequest(reindex, { concurrently: true, tablespace: 'fast', verbose: true }, { system: true }), {
      system: true,
      options: { verbose: true },
    });
  });
});

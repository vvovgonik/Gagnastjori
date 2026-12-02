// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Word diff (public/js/ai-diff.js): run with `node --test xt/js/` or
// `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { MAX_DIFF_TOKENS, diffWords, hasChanges, tokens } from '../../public/js/ai-diff.js';

describe('diffWords', () => {
  it('marks changed words', () => {
    assert.deepEqual(diffWords('SELEC name FROM customer', 'SELECT name FROM customer'), [
      { type: 'del', text: 'SELEC' },
      { type: 'add', text: 'SELECT' },
      { type: 'same', text: ' name FROM customer' },
    ]);
  });

  it('finds insertions and deletions in the middle', () => {
    const parts = diffWords('SELECT a, b FROM t WHERE x = 1', 'SELECT a FROM t WHERE x = 1 ORDER BY a');
    assert.deepEqual(parts, [
      { type: 'same', text: 'SELECT a' },
      { type: 'del', text: ', b' },
      { type: 'same', text: ' FROM t WHERE x = 1' },
      { type: 'add', text: ' ORDER BY a' },
    ]);
    assert.equal(parts.filter((p) => p.type !== 'add').map((p) => p.text).join(''), 'SELECT a, b FROM t WHERE x = 1', 'original restored');
    assert.equal(parts.filter((p) => p.type !== 'del').map((p) => p.text).join(''), 'SELECT a FROM t WHERE x = 1 ORDER BY a', 'new text restored');
  });

  it('handles identical, empty and non-ASCII texts', () => {
    assert.deepEqual(diffWords('SELECT 1', 'SELECT 1'), [{ type: 'same', text: 'SELECT 1' }]);
    assert.deepEqual(diffWords('', 'SELECT 1'), [{ type: 'add', text: 'SELECT 1' }]);
    assert.deepEqual(diffWords('SELECT größe', ''), [{ type: 'del', text: 'SELECT größe' }]);
    assert.deepEqual(tokens('a.größe>=1'), ['a', '.', 'größe', '>', '=', '1']);
  });

  it('tells whitespace-only changes apart', () => {
    assert.equal(hasChanges(diffWords('SELECT 1', 'SELECT  1')), false);
    assert.equal(hasChanges(diffWords('SELECT 1', 'SELECT 2')), true);
  });

  it('gives up on very long texts', () => {
    const long = 'x '.repeat(MAX_DIFF_TOKENS);
    assert.deepEqual(diffWords(long, 'y').map((p) => p.type), ['del', 'add']);
  });
});

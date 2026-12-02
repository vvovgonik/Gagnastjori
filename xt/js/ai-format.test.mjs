// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Answers of the AI assistant (public/js/ai-format.js): run with
// `node --test xt/js/` or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { parseAnswer, parseInline } from '../../public/js/ai-format.js';

describe('parseAnswer', () => {
  it('splits paragraphs, code blocks, headings and lists', () => {
    const blocks = parseAnswer(
      '## Result\nThe query\nlists names.\n\n```SQL\nSELECT name\n  FROM customer;\n```\n- first\n- second\n  continued\n1. one\n2) two\n\nend',
    );
    assert.deepEqual(
      blocks.map((b) => b.type),
      ['heading', 'paragraph', 'code', 'list', 'list', 'paragraph'],
    );
    assert.deepEqual(blocks[0], { type: 'heading', level: 2, parts: [{ type: 'text', text: 'Result' }] });
    assert.deepEqual(blocks[1].parts, [{ type: 'text', text: 'The query lists names.' }]);
    assert.deepEqual(blocks[2], { type: 'code', lang: 'sql', text: 'SELECT name\n  FROM customer;' });
    assert.equal(blocks[3].ordered, false);
    assert.deepEqual(blocks[3].items[1], [
      { type: 'text', text: 'second' },
      { type: 'text', text: ' ' },
      { type: 'text', text: 'continued' },
    ]);
    assert.equal(blocks[4].ordered, true);
    assert.equal(blocks[4].items.length, 2);
  });

  it('keeps an unclosed code block and CRLF line ends', () => {
    assert.deepEqual(parseAnswer('a\r\n```\r\nSELECT 1'), [
      { type: 'paragraph', parts: [{ type: 'text', text: 'a' }] },
      { type: 'code', lang: '', text: 'SELECT 1' },
    ]);
  });

  it('never interprets HTML', () => {
    assert.deepEqual(parseAnswer('<img src=x onerror=alert(1)>'), [
      { type: 'paragraph', parts: [{ type: 'text', text: '<img src=x onerror=alert(1)>' }] },
    ]);
  });

  it('handles empty input', () => {
    assert.deepEqual(parseAnswer(''), []);
    assert.deepEqual(parseAnswer(null), []);
  });
});

describe('parseInline', () => {
  it('finds code, strong and emphasis', () => {
    assert.deepEqual(parseInline('Use `id` and **not** *name* or _x_.'), [
      { type: 'text', text: 'Use ' },
      { type: 'code', text: 'id' },
      { type: 'text', text: ' and ' },
      { type: 'strong', text: 'not' },
      { type: 'text', text: ' ' },
      { type: 'em', text: 'name' },
      { type: 'text', text: ' or ' },
      { type: 'em', text: 'x' },
      { type: 'text', text: '.' },
    ]);
  });

  it('leaves identifiers with underscores and multiplication alone', () => {
    assert.deepEqual(parseInline('customer_id_x and 2 * 3 * 4'), [{ type: 'text', text: 'customer_id_x and 2 * 3 * 4' }]);
  });
});

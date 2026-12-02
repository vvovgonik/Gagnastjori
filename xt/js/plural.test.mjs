// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Plural-Forms parser (public/js/plural.js): run with `node --test xt/js/`
// or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { compilePluralForms } from '../../public/js/plural.js';

// Plural-Forms headers as found in gettext catalogs, with a reference
// implementation of the same rule written directly in JavaScript.
const LANGUAGES = {
  ja: ['nplurals=1; plural=0;', () => 0],
  de: ['nplurals=2; plural=(n != 1);', (n) => (n !== 1 ? 1 : 0)],
  fr: ['nplurals=2; plural=(n > 1);', (n) => (n > 1 ? 1 : 0)],
  ru: [
    'nplurals=3; plural=(n%10==1 && n%100!=11 ? 0 : n%10>=2 && n%10<=4 && (n%100<10 || n%100>=20) ? 1 : 2);',
    (n) => (n % 10 === 1 && n % 100 !== 11 ? 0 : n % 10 >= 2 && n % 10 <= 4 && (n % 100 < 10 || n % 100 >= 20) ? 1 : 2),
  ],
  pl: [
    'nplurals=3; plural=(n==1 ? 0 : n%10>=2 && n%10<=4 && (n%100<10 || n%100>=20) ? 1 : 2);',
    (n) => (n === 1 ? 0 : n % 10 >= 2 && n % 10 <= 4 && (n % 100 < 10 || n % 100 >= 20) ? 1 : 2),
  ],
  cs: ['nplurals=3; plural=(n==1) ? 0 : (n>=2 && n<=4) ? 1 : 2;', (n) => (n === 1 ? 0 : n >= 2 && n <= 4 ? 1 : 2)],
  lt: [
    'nplurals=3; plural=(n%10==1 && n%100!=11 ? 0 : n%10>=2 && (n%100<10 || n%100>=20) ? 1 : 2);',
    (n) => (n % 10 === 1 && n % 100 !== 11 ? 0 : n % 10 >= 2 && (n % 100 < 10 || n % 100 >= 20) ? 1 : 2),
  ],
  ro: [
    'nplurals=3; plural=(n==1 ? 0 : (n==0 || (n%100 > 0 && n%100 < 20)) ? 1 : 2);',
    (n) => (n === 1 ? 0 : n === 0 || (n % 100 > 0 && n % 100 < 20) ? 1 : 2),
  ],
  sl: [
    'nplurals=4; plural=(n%100==1 ? 0 : n%100==2 ? 1 : n%100==3 || n%100==4 ? 2 : 3);',
    (n) => (n % 100 === 1 ? 0 : n % 100 === 2 ? 1 : n % 100 === 3 || n % 100 === 4 ? 2 : 3),
  ],
  gd: [
    'nplurals=4; plural=(n==1 || n==11) ? 0 : (n==2 || n==12) ? 1 : (n > 2 && n < 20) ? 2 : 3;',
    (n) => (n === 1 || n === 11 ? 0 : n === 2 || n === 12 ? 1 : n > 2 && n < 20 ? 2 : 3),
  ],
  he: [
    'nplurals=4; plural=(n==1 ? 0 : n==2 ? 1 : n>10 && n%10==0 ? 2 : 3);',
    (n) => (n === 1 ? 0 : n === 2 ? 1 : n > 10 && n % 10 === 0 ? 2 : 3),
  ],
  ga: [
    'nplurals=5; plural=n==1 ? 0 : n==2 ? 1 : (n>2 && n<7) ? 2 :(n>6 && n<11) ? 3 : 4;',
    (n) => (n === 1 ? 0 : n === 2 ? 1 : n > 2 && n < 7 ? 2 : n > 6 && n < 11 ? 3 : 4),
  ],
  ar: [
    'nplurals=6; plural=n==0 ? 0 : n==1 ? 1 : n==2 ? 2 : n%100>=3 && n%100<=10 ? 3 : n%100>=11 ? 4 : 5;',
    (n) => (n === 0 ? 0 : n === 1 ? 1 : n === 2 ? 2 : n % 100 >= 3 && n % 100 <= 10 ? 3 : n % 100 >= 11 ? 4 : 5),
  ],
};

const COUNTS = [...Array(1001).keys(), 1011, 1021, 1101, 10_000, 100_001, 1_000_002];

const plural = (expression) => compilePluralForms(`nplurals=9; plural=${expression};`);

describe('gettext plural rules', () => {
  for (const [language, [header, reference]] of Object.entries(LANGUAGES)) {
    it(`${language}: ${header}`, () => {
      const rule = compilePluralForms(header);
      assert.equal(typeof rule, 'function');
      const nplurals = Number(/nplurals=(\d+)/u.exec(header)[1]);
      for (const n of COUNTS) {
        const index = rule(n);
        assert.equal(index, reference(n), `n = ${n}`);
        assert.ok(index >= 0 && index < nplurals, `index in range for n = ${n}`);
      }
    });
  }

  it('known values', () => {
    const ru = compilePluralForms(LANGUAGES.ru[0]);
    assert.deepEqual([1, 2, 5, 11, 12, 21, 22, 25, 111, 112].map(ru), [0, 1, 2, 2, 2, 0, 1, 2, 2, 2]);
    const ar = compilePluralForms(LANGUAGES.ar[0]);
    assert.deepEqual([0, 1, 2, 3, 10, 11, 99, 100, 101, 103].map(ar), [0, 1, 2, 3, 3, 4, 4, 5, 5, 3]);
  });
});

describe('operators', () => {
  const cases = [
    ['1+2*3', 7],
    ['(1+2)*3', 9],
    ['10-2-3', 5, 'left associative'],
    ['100/10/5', 2, 'left associative division'],
    ['7/2', 3, 'integer division'],
    ['7%3', 1],
    ['2*3%4', 2, 'same precedence, left to right'],
    ['-3+5', 2, 'unary minus'],
    ['--3', 3],
    ['!0', 1],
    ['!5', 0],
    ['!!5', 1],
    ['!0+1', 2, 'unary binds tighter than +'],
    ['2<3==1', 1, 'relational before equality'],
    ['3>2>1', 0, '(3>2)>1'],
    ['1 || 0 && 0', 1, '&& before ||'],
    ['(1 || 0) && 0', 0],
    ['0 && 1/0', 0],
    ['1+1==2 && 2*2==4', 1],
    ['0 ? 1 : 0 ? 2 : 3', 3, '?: is right associative'],
    ['1 ? 0 ? 5 : 6 : 7', 6, 'nested in the then branch'],
    ['1 < 2 ? 4 : 5', 4, '?: has the lowest precedence'],
    ['(((4)))', 4],
    ['  1 +\t2 ', 3, 'whitespace'],
  ];
  for (const [expression, expected, note] of cases) {
    it(`${expression} = ${expected}${note ? ` (${note})` : ''}`, () => {
      assert.equal(plural(expression)(0), expected);
    });
  }

  it('uses n', () => {
    const rule = plural('n*2+1');
    assert.deepEqual([0, 1, 5].map(rule), [1, 3, 11]);
  });

  it('booleans become 0 or 1', () => {
    assert.deepEqual([0, 1, 2].map(plural('n==1')), [0, 1, 0]);
  });
});

describe('invalid headers', () => {
  const invalid = [
    null,
    undefined,
    '',
    'nplurals=2;',
    'nplurals=2; plural=;',
    'plural=alert(1)',
    'plural=n==',
    'plural=n==;',
    'plural=(n',
    'plural=n)',
    'plural=n ? 1',
    'plural=n ? 1 : ',
    'plural=n $ 1',
    'plural=n.5',
    'plural=1e3',
    'plural=n,1',
    'plural=n = 1',
    'plural=n & 1',
    'plural=n | 1',
    'plural=x',
    'plural=1 2',
    'plural=constructor',
  ];
  for (const header of invalid) {
    it(JSON.stringify(header) ?? 'undefined', () => {
      assert.equal(compilePluralForms(header), null);
    });
  }

  it('division by zero does not throw', () => {
    const rule = plural('n/0');
    assert.equal(typeof rule, 'function');
    assert.doesNotThrow(() => rule(1));
  });
});

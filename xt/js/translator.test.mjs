// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Message lookup (public/js/translator.js): run with `node --test xt/js/`
// or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { createTranslator } from '../../public/js/translator.js';

const RUSSIAN = 'nplurals=3; plural=(n%10==1 && n%100!=11 ? 0 : n%10>=2 && n%10<=4 && (n%100<10 || n%100>=20) ? 1 : 2);';

describe('t and tc', () => {
  const { t, tc } = createTranslator({
    messages: {
      Save: 'Speichern',
      'Server “{name}” saved': 'Server „{name}“ gespeichert',
      'verb\u0004Open': 'Öffnen',
      Open: 'Offen',
      '{n} row': ['{n} Zeile', '{n} Zeilen'],
    },
    locale: 'de',
  });

  it('translates', () => assert.equal(t('Save'), 'Speichern'));
  it('falls back to the msgid', () => assert.equal(t('Cancel'), 'Cancel'));
  it('replaces placeholders', () => assert.equal(t('Server “{name}” saved', { name: 'local' }), 'Server „local“ gespeichert'));
  it('keeps unknown placeholders', () => assert.equal(t('Hello {who} and {other}', { who: 'you' }), 'Hello you and {other}'));
  it('placeholders in untranslated texts', () => assert.equal(t('{a} + {b}', { a: 1, b: 0 }), '1 + 0'));
  it('ignores plural entries', () => assert.equal(t('{n} row'), '{n} row'));
  it('uses the context', () => {
    assert.equal(tc('verb', 'Open'), 'Öffnen');
    assert.equal(t('Open'), 'Offen');
    assert.equal(tc('noun', 'Open'), 'Open', 'unknown context falls back to the msgid');
  });
});

describe('tn', () => {
  it('chooses the form from the catalog rule', () => {
    const { tn } = createTranslator({
      messages: { '{n} file': ['{n} файл', '{n} файла', '{n} файлов'] },
      pluralForms: RUSSIAN,
      locale: 'ru',
    });
    assert.deepEqual(
      [1, 2, 5, 11, 21, 22].map((n) => tn('{n} file', '{n} files', n)),
      ['1 файл', '2 файла', '5 файлов', '11 файлов', '21 файл', '22 файла'],
    );
  });

  it('formats {n} for the locale', () => {
    const de = createTranslator({ messages: { '{n} row': ['{n} Zeile', '{n} Zeilen'] }, locale: 'de' });
    const en = createTranslator({ locale: 'en' });
    assert.equal(de.tn('{n} row', '{n} rows', 1234567), '1.234.567 Zeilen');
    assert.equal(en.tn('{n} row', '{n} rows', 1234567), '1,234,567 rows');
  });

  it('falls back to English without a catalog entry', () => {
    const { tn } = createTranslator({ pluralForms: RUSSIAN, locale: 'ru' });
    assert.equal(tn('{n} row', '{n} rows', 1), '1 row');
    assert.equal(tn('{n} row', '{n} rows', 0), '0 rows');
    assert.equal(tn('{n} row', '{n} rows', 21), '21 rows', 'English rule, not the catalog rule');
  });

  it('uses the last form if the catalog has too few', () => {
    const { tn } = createTranslator({
      messages: { '{n} file': ['{n} файл', '{n} файла'] },
      pluralForms: RUSSIAN,
      locale: 'ru',
    });
    assert.equal(tn('{n} file', '{n} files', 5), '5 файла');
  });

  it('uses the last form if the rule yields no valid index', () => {
    const { tn } = createTranslator({
      messages: { '{n} file': ['eins', 'viele'] },
      pluralForms: 'nplurals=2; plural=n/0;',
      locale: 'de',
    });
    assert.equal(tn('{n} file', '{n} files', 1), 'viele');
  });

  it('uses the English rule for an invalid Plural-Forms header', () => {
    const { tn } = createTranslator({ messages: { x: ['eins', 'mehr'] }, pluralForms: 'plural=alert(1)', locale: 'de' });
    assert.equal(tn('x', 'xs', 1), 'eins');
    assert.equal(tn('x', 'xs', 2), 'mehr');
  });

  it('ignores an empty form list', () => {
    const { tn } = createTranslator({ messages: { '{n} row': [] }, locale: 'de' });
    assert.equal(tn('{n} row', '{n} rows', 2), '2 rows');
  });

  it('passes further placeholders; vars may override {n}', () => {
    const { tn } = createTranslator({ locale: 'en' });
    assert.equal(tn('{n} row in {table}', '{n} rows in {table}', 3, { table: 't' }), '3 rows in t');
    assert.equal(tn('{n} row', '{n} rows', 3, { n: 'three' }), 'three rows');
  });
});

describe('placeholders', () => {
  it('only uses own properties of the values', () => {
    const { t } = createTranslator({ locale: 'en' });
    assert.equal(t('{toString} and {constructor}', {}), '{toString} and {constructor}');
    assert.equal(t('{__proto__}', { a: 1 }), '{__proto__}');
    assert.equal(t('{toString}', { toString: 'own' }), 'own');
  });
});

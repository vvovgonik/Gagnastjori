// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Server log entries (public/js/log-parse.js):
// run with `node --test xt/js/` or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { csvEntries, filterEntries, jsonEntries, logEntries, parseCsv, severityOf, textEntries } from '../../public/js/log-parse.js';

describe('severityOf', () => {
  it('maps words, also translated ones', () => {
    assert.equal(severityOf('ERROR'), 'ERROR');
    assert.equal(severityOf('DEBUG3'), 'DEBUG');
    assert.equal(severityOf('FEHLER'), 'ERROR');
    assert.equal(severityOf('WARNUNG'), 'WARNING');
    assert.equal(severityOf('DETAIL'), null);
    assert.equal(severityOf(null), null);
  });
});

describe('textEntries', () => {
  const text = [
    '2026-11-29 10:00:00.000 CET [123] LOG:  database system is ready to accept connections',
    '2026-11-29 10:01:00.000 CET [124] FEHLER:  Relation »x« existiert nicht at character 15',
    '2026-11-29 10:01:00.000 CET [124] ANWEISUNG:  SELECT * FROM x',
    '2026-11-29 10:02:00.000 CET [125] ERROR:  duplicate key value',
    '2026-11-29 10:02:00.000 CET [125] DETAIL:  Key (id)=(1) already exists.',
    '\tcontinued line',
    '',
  ].join('\n');

  it('groups continuation lines with their entry', () => {
    const entries = textEntries(text);
    assert.equal(entries.length, 3);
    assert.deepEqual(entries.map((entry) => entry.severity), ['LOG', 'ERROR', 'ERROR']);
    assert.match(entries[1].text, /ANWEISUNG/u);
    assert.match(entries[2].text, /DETAIL[\s\S]*continued line/u);
  });

  it('lines without a known word stay entries', () => {
    assert.deepEqual(textEntries('plain output\n'), [{ severity: null, text: 'plain output' }]);
  });
});

describe('parseCsv', () => {
  it('handles quotes, doubled quotes and line breaks', () => {
    assert.deepEqual(parseCsv('a,"b ""c""",d\n"x\ny",,z\n'), [
      ['a', 'b "c"', 'd'],
      ['x\ny', '', 'z'],
    ]);
  });
});

describe('csvEntries', () => {
  it('names the csvlog columns', () => {
    const line =
      '2026-11-29 10:00:00.000 CET,"alice","shop",4711,"[local]",6749ab.1267,1,"SELECT",2026-11-29 09:59:00 CET,3/7,0,ERROR,42P01,' +
      '"relation ""x"" does not exist",,,,,,"SELECT * FROM x",15,,"psql","client backend",,0\n';
    const [entry] = csvEntries(line);
    assert.equal(entry.severity, 'ERROR');
    assert.equal(entry.user, 'alice');
    assert.equal(entry.database, 'shop');
    assert.equal(entry.sqlstate, '42P01');
    assert.equal(entry.message, 'relation "x" does not exist');
    assert.match(entry.text, /STATEMENT: {2}SELECT \* FROM x/u);
  });
});

describe('jsonEntries', () => {
  it('reads one object per line, keeps broken lines', () => {
    const text = '{"timestamp":"2026-11-29 10:00:00 CET","user":"bob","dbname":"shop","pid":7,"error_severity":"WARNING","message":"careful"}\nnot json\n';
    const entries = jsonEntries(text);
    assert.equal(entries.length, 2);
    assert.equal(entries[0].severity, 'WARNING');
    assert.equal(entries[0].user, 'bob');
    assert.equal(entries[1].text, 'not json');
    assert.equal(logEntries('json', text).length, 2);
  });
});

describe('filterEntries', () => {
  const entries = [
    { severity: 'LOG', text: 'checkpoint complete' },
    { severity: 'WARNING', text: 'careful' },
    { severity: 'ERROR', text: 'relation does not exist' },
    { severity: 'FATAL', text: 'password authentication failed' },
    { severity: null, text: 'plain' },
  ];

  it('by minimum severity (LOG counts as informational)', () => {
    assert.deepEqual(filterEntries(entries, { minimum: 'WARNING' }).map((entry) => entry.severity), ['WARNING', 'ERROR', 'FATAL']);
    assert.deepEqual(filterEntries(entries, { minimum: 'ERROR' }).map((entry) => entry.severity), ['ERROR', 'FATAL']);
    assert.equal(filterEntries(entries, {}).length, 5);
  });

  it('by text, case-insensitive', () => {
    assert.deepEqual(filterEntries(entries, { text: 'PASSWORD' }).map((entry) => entry.severity), ['FATAL']);
  });
});

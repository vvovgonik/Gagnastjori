// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// SQL from a question (public/js/ai-sql.js): run with `node --test xt/js/`
// or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import {
  MAX_QUESTION,
  SqlConversation,
  aiPromptFor,
  explainRequest,
  explainedRange,
  fixedStatement,
  statementChange,
  explanationOf,
  insertion,
  normaliseSql,
  replacement,
  scopeChoices,
  scopePayload,
  indexDialogValues,
  withoutSqlBlocks,
} from '../../public/js/ai-sql.js';

describe('SqlConversation', () => {
  it('sends the first question without history', () => {
    const conversation = new SqlConversation();
    assert.deepEqual(conversation.payload('  all customers ', { schema: 'public' }), { question: 'all customers', schema: 'public' });
    assert.equal(conversation.lastSql, null);
  });

  it('sends earlier questions and their SQL with a follow-up', () => {
    const conversation = new SqlConversation();
    conversation.add('all customers', 'SELECT * FROM customer');
    conversation.add('which tables?', null);
    assert.deepEqual(conversation.payload('only active ones'), {
      question: 'only active ones',
      history: [{ question: 'all customers', sql: 'SELECT * FROM customer' }, { question: 'which tables?' }],
    });
    assert.equal(conversation.lastSql, 'SELECT * FROM customer');
    assert.equal(conversation.length, 2);
    assert.equal(conversation.prompt(), 'all customers\nwhich tables?');
  });

  it('keeps the newest rounds only', () => {
    const conversation = new SqlConversation(2);
    for (const n of [1, 2, 3]) conversation.add(`q${n}`, `SELECT ${n}`);
    assert.deepEqual(
      conversation.payload('q4').history.map((turn) => turn.question),
      ['q2', 'q3'],
    );
    assert.equal(conversation.length, 3, 'the panel still lists all');
  });

  it('starts over', () => {
    const conversation = new SqlConversation();
    conversation.add('a', 'SELECT 1');
    conversation.reset();
    assert.equal(conversation.length, 0);
    assert.equal(conversation.payload('b').history, undefined);
  });

  it('limits the prompt for the history', () => {
    const conversation = new SqlConversation();
    conversation.add('x'.repeat(MAX_QUESTION), 'SELECT 1');
    conversation.add('more', 'SELECT 2');
    assert.equal(conversation.prompt().length, MAX_QUESTION);
  });
});

describe('scope', () => {
  const context = { connId: 3, dbname: 'shop' };
  const table = { type: 'table', metadata: { conn_id: 3, dbname: 'shop', schema: 'sales', table: 'orders' } };

  it('offers the selected table, its schema and the database', () => {
    assert.deepEqual(scopeChoices(table, context), [
      { id: 'tables', schema: 'sales', table: 'orders' },
      { id: 'schema', schema: 'sales' },
      { id: 'database' },
    ]);
    assert.deepEqual(scopeChoices({ type: 'view', metadata: { ...table.metadata } }, { connId: '3', dbname: 'shop' })[0].id, 'tables');
  });

  it('offers the schema of a schema or function node', () => {
    const schema = { type: 'schema', metadata: { conn_id: 3, dbname: 'shop', schema: 'sales' } };
    assert.deepEqual(scopeChoices(schema, context), [{ id: 'schema', schema: 'sales' }, { id: 'database' }]);
    const sequence = { type: 'sequence', metadata: { conn_id: 3, dbname: 'shop', schema: 'sales', table: 'seq' } };
    assert.deepEqual(scopeChoices(sequence, context)[0], { id: 'schema', schema: 'sales' });
  });

  it('ignores nodes of other databases and no selection', () => {
    assert.deepEqual(scopeChoices({ ...table, metadata: { ...table.metadata, dbname: 'other' } }, context), [{ id: 'database' }]);
    assert.deepEqual(scopeChoices({ ...table, metadata: { ...table.metadata, conn_id: 4 } }, context), [{ id: 'database' }]);
    assert.deepEqual(scopeChoices(null, context), [{ id: 'database' }]);
    assert.deepEqual(scopeChoices({ type: 'server' }, context), [{ id: 'database' }]);
  });

  it('turns a choice into request fields', () => {
    assert.deepEqual(scopePayload({ id: 'tables', schema: 's', table: 't' }), { tables: [['s', 't']] });
    assert.deepEqual(scopePayload({ id: 'schema', schema: 's' }), { schema: 's' });
    assert.deepEqual(scopePayload({ id: 'database' }), {});
    assert.deepEqual(scopePayload(undefined), {});
  });
});

describe('explanationOf', () => {
  it('drops the SQL block', () => {
    assert.equal(explanationOf('```sql\nSELECT 1;\n```\nReturns one.', 'SELECT 1;'), 'Returns one.');
    assert.equal(explanationOf('Here:\n\n```SQL\nSELECT 1\n```\n\n\nDone.', 'SELECT 1'), 'Here:\n\nDone.');
    assert.equal(explanationOf('```\nSELECT 1\n```\nUnnamed block.', 'SELECT 1'), 'Unnamed block.');
  });

  it('keeps answers without SQL and other blocks', () => {
    assert.equal(explanationOf('There is no table invoices. ', null), 'There is no table invoices.');
    assert.equal(explanationOf('```sql\nSELECT 1\n```\n```text\nnote\n```', 'SELECT 1'), '```text\nnote\n```');
    assert.equal(explanationOf(null, null), '');
  });
});

describe('inserting into the editor', () => {
  it('adds a semicolon', () => {
    assert.equal(normaliseSql(' SELECT 1 \n'), 'SELECT 1;');
    assert.equal(normaliseSql('SELECT 1;'), 'SELECT 1;');
    assert.equal(normaliseSql(''), '');
  });

  it('inserts into an empty editor', () => {
    assert.deepEqual(insertion('', 0, 0, 'SELECT 1'), { from: 0, to: 0, insert: 'SELECT 1;', cursor: 9 });
  });

  it('separates the SQL from the text around it', () => {
    const doc = 'SELECT 1;\nSELECT 2;';
    assert.deepEqual(insertion(doc, 9, 9, 'SELECT 3'), { from: 9, to: 9, insert: '\n\nSELECT 3;\n', cursor: 20 });
    assert.deepEqual(insertion(doc, 10, 10, 'SELECT 3'), { from: 10, to: 10, insert: '\nSELECT 3;\n\n', cursor: 20 });
    assert.deepEqual(insertion('a\n\n', 3, 3, 'SELECT 3'), { from: 3, to: 3, insert: 'SELECT 3;', cursor: 12 });
    assert.deepEqual(insertion('\n\nb', 0, 0, 'SELECT 3'), { from: 0, to: 0, insert: 'SELECT 3;', cursor: 9 });
  });

  it('replaces the selection', () => {
    const doc = 'SELECT 1;\nSELEC x;\nSELECT 2;';
    const change = insertion(doc, 10, 18, 'SELECT x;');
    assert.deepEqual(change, { from: 10, to: 18, insert: '\nSELECT x;\n', cursor: 20 });
    const result = doc.slice(0, change.from) + change.insert + doc.slice(change.to);
    assert.equal(result, 'SELECT 1;\n\nSELECT x;\n\nSELECT 2;');
  });

  it('replaces everything', () => {
    assert.deepEqual(replacement('SELECT 1;\nSELECT 2;', 'SELECT 3'), { from: 0, to: 19, insert: 'SELECT 3;', cursor: 9 });
  });
});

describe('aiPromptFor', () => {
  const origin = { prompt: 'active customers', sql: 'SELECT *\n  FROM customer\n WHERE active' };

  it('names the question while the executed SQL contains the generated one', () => {
    assert.equal(aiPromptFor(origin, 'SELECT * FROM customer WHERE active;'), 'active customers');
    assert.equal(aiPromptFor(origin, 'SET search_path = shop;\n\nSELECT *  FROM customer\nWHERE active;\n'), 'active customers');
  });

  it('is null for other SQL or without origin', () => {
    assert.equal(aiPromptFor(origin, 'SELECT * FROM customer WHERE NOT active'), null);
    assert.equal(aiPromptFor(origin, 'SELECT 1'), null);
    assert.equal(aiPromptFor(null, 'SELECT 1'), null);
    assert.equal(aiPromptFor({ prompt: null, sql: 'SELECT 1' }, 'SELECT 1'), null, 'question not to be kept');
  });
});

describe('explaining SQL from the editor', () => {
  const doc = 'SELECT 1;\n\nSELECT name\n  FROM customer;';

  it('takes the selection', () => {
    const request = explainRequest(doc, 11, 22);
    assert.deepEqual(request, { sql: 'SELECT name', offset: 11 });
    assert.deepEqual(explainedRange(request, null), { from: 11, to: 22 });
  });

  it('sends the whole text with the cursor without a selection', () => {
    const request = explainRequest(doc, 15, 15);
    assert.deepEqual(request, { sql: doc, cursor: 15, offset: 0 });
    assert.deepEqual(explainedRange(request, { offset: 11, length: 29, number: 2, count: 2 }), { from: 11, to: 40 });
  });

  it('ignores a blank selection and an empty editor', () => {
    assert.deepEqual(explainRequest(doc, 9, 11), { sql: doc, cursor: 9, offset: 0 });
    assert.equal(explainRequest('  \n', 0, 0), null);
    assert.equal(explainRequest('', 0, 0), null);
  });
});

describe('applying a corrected statement', () => {
  const doc = 'SELECT 1;\n\n-- names\nSELEC name FROM customer;\nSELECT 3';
  const original = '-- names\nSELEC name FROM customer';
  const range = { from: 11, to: 44 };

  it('replaces exactly the failed statement and keeps its comment', () => {
    const change = statementChange(doc, range, original, 'SELECT name FROM customer;');
    assert.deepEqual(change, { from: 11, to: 44, insert: '-- names\nSELECT name FROM customer' });
    assert.equal(doc.slice(0, change.from) + change.insert + doc.slice(change.to), 'SELECT 1;\n\n-- names\nSELECT name FROM customer;\nSELECT 3');
  });

  it('keeps a comment the assistant repeated', () => {
    assert.equal(fixedStatement(original, '-- names\nSELECT name FROM customer', true), '-- names\nSELECT name FROM customer');
  });

  it('keeps the semicolon of the last statement without one in the script', () => {
    const last = statementChange('SELEC 3', { from: 0, to: 7 }, 'SELEC 3', 'SELECT 3;');
    assert.deepEqual(last, { from: 0, to: 7, insert: 'SELECT 3;' });
    assert.equal(fixedStatement('SELEC 3', ' SELECT 3; ', true), 'SELECT 3');
  });

  it('refuses when the editor changed meanwhile', () => {
    assert.equal(statementChange(doc.replace('SELEC name', 'SELCT name'), range, original, 'SELECT 1'), null);
  });

  it('handles block comments', () => {
    assert.equal(fixedStatement('/* why */ SELEC 1', 'SELECT 1', false), '/* why */ SELECT 1');
  });
});

describe('optimize answers', () => {
  it('drops every SQL block from the assessment', () => {
    const answer = '- Seq Scan on orders\n\n```sql\nSELECT 1\n```\n\nIndexes:\n\n```\nCREATE INDEX ON t (a);\n```\n\n```python\nkept\n```';
    assert.equal(withoutSqlBlocks(answer), '- Seq Scan on orders\n\nIndexes:\n\n```python\nkept\n```');
    assert.equal(withoutSqlBlocks('```sql\nSELECT 1'), '', 'block cut off at the end');
    assert.equal(withoutSqlBlocks(null), '');
  });

  it('fills the index dialog from a suggestion', () => {
    const index = {
      sql: 'CREATE UNIQUE INDEX CONCURRENTLY i ON public.t USING gin (a, (lower(b)) DESC) INCLUDE (c, "D") WHERE a > 0',
      name: 'i',
      schema: 'public',
      table: 't',
      unique: true,
      concurrently: true,
      method: 'gin',
      key_lines: ['a', '(lower(b)) DESC'],
      include: ['c', 'D'],
      where: 'a > 0',
      dialog: true,
    };
    assert.deepEqual(indexDialogValues(index), {
      name: 'i',
      keys: 'a\n(lower(b)) DESC',
      unique: true,
      method: 'gin',
      include: 'c, D',
      where: 'a > 0',
      tablespace: '',
      concurrently: true,
    });
    assert.deepEqual(indexDialogValues({ key_lines: ['a'] }), {
      name: '',
      keys: 'a',
      unique: false,
      method: '',
      include: '',
      where: '',
      tablespace: '',
      concurrently: false,
    });
  });
});

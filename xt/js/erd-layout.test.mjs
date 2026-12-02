// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Layout and geometry of entity-relationship diagrams (public/js/erd-layout.js):
// run with `node --test xt/js/` or `prove -l xt/javascript.t`.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import {
  bounds,
  boxesInFrame,
  cardinality,
  copyName,
  deletionImpact,
  edgePath,
  ellipsize,
  fitTransform,
  GAP_Y,
  constraintValues,
  layoutTables,
  suggestionEdges,
  suggestionLabel,
  tableKey,
} from '../../public/js/erd-layout.js';

const box = (id, width = 120, height = 80) => ({ id, width, height });
const rect = (node, position) => ({ ...position, width: node.width, height: node.height });

function overlaps(nodes, positions) {
  const boxes = nodes.map((node) => rect(node, positions.get(node.id)));
  for (let i = 0; i < boxes.length; i++) {
    for (let j = i + 1; j < boxes.length; j++) {
      const [a, b] = [boxes[i], boxes[j]];
      if (a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height) return [nodes[i].id, nodes[j].id];
    }
  }
  return null;
}

describe('layoutTables', () => {
  it('places referenced tables left of the tables referencing them', () => {
    const nodes = [box('customer'), box('orders'), box('item'), box('country')];
    const edges = [
      { from: 'orders', to: 'customer' },
      { from: 'item', to: 'orders' },
      { from: 'customer', to: 'country' },
    ];
    const positions = layoutTables(nodes, edges);
    const x = (id) => positions.get(id).x;
    assert.ok(x('country') < x('customer'));
    assert.ok(x('customer') < x('orders'));
    assert.ok(x('orders') < x('item'));
    assert.equal(overlaps(nodes, positions), null);
  });

  it('handles cycles, self references and unknown tables', () => {
    const nodes = [box('a'), box('b'), box('c')];
    const edges = [
      { from: 'a', to: 'b' },
      { from: 'b', to: 'c' },
      { from: 'c', to: 'a' },
      { from: 'a', to: 'a' },
      { from: 'a', to: 'missing' },
    ];
    const positions = layoutTables(nodes, edges);
    assert.equal(positions.size, 3);
    assert.equal(overlaps(nodes, positions), null);
  });

  it('puts tables without foreign keys in a grid below', () => {
    const nodes = [box('parent'), box('child'), box('lonely1'), box('lonely2')];
    const positions = layoutTables(nodes, [{ from: 'child', to: 'parent' }]);
    const bottom = Math.max(positions.get('parent').y, positions.get('child').y) + 80;
    assert.ok(positions.get('lonely1').y >= bottom + GAP_Y);
    assert.equal(positions.get('lonely1').y, positions.get('lonely2').y, 'same row');
    assert.equal(overlaps(nodes, positions), null);
  });

  it('wraps tall layers into several columns', () => {
    const nodes = [box('target'), ...Array.from({ length: 12 }, (_, i) => box(`t${i}`))];
    const edges = nodes.slice(1).map((node) => ({ from: node.id, to: 'target' }));
    const positions = layoutTables(nodes, edges, { maxColumnHeight: 400 });
    const columns = new Set(nodes.slice(1).map((node) => positions.get(node.id).x));
    assert.ok(columns.size >= 3, `${columns.size} columns`);
    assert.equal(overlaps(nodes, positions), null);
  });

  it('is deterministic and keeps neighbours together', () => {
    const nodes = [box('a1'), box('a2'), box('b1'), box('b2')];
    const edges = [
      { from: 'b2', to: 'a1' },
      { from: 'b1', to: 'a2' },
    ];
    const first = layoutTables(nodes, edges);
    assert.deepEqual(layoutTables(nodes, edges), first);
    // b2 is drawn next to a1, b1 next to a2: no crossing
    assert.equal(first.get('a1').y < first.get('a2').y, first.get('b2').y < first.get('b1').y);
  });

  it('copes with no tables', () => {
    assert.equal(layoutTables([], []).size, 0);
  });
});

describe('cardinality', () => {
  it('maps foreign keys to crow foot ends', () => {
    assert.deepEqual(cardinality({ one_to_one: false, optional: false }), { source: 'zero_many', target: 'one' });
    assert.deepEqual(cardinality({ one_to_one: true, optional: true }), { source: 'zero_one', target: 'zero_one' });
  });
});

describe('edgePath', () => {
  const left = { x: 0, y: 0, width: 100, height: 100 };
  const right = { x: 300, y: 0, width: 100, height: 100 };

  it('connects facing sides', () => {
    const path = edgePath(right, 50, left, 30);
    assert.deepEqual([path.start, path.end, path.startDir, path.endDir], [{ x: 300, y: 50 }, { x: 100, y: 30 }, -1, 1]);
    assert.match(path.d, /^M 300 50 L 276 50 C .* L 100 30$/);
  });

  it('loops on the right side for self references', () => {
    const path = edgePath(left, 20, left, 60);
    assert.deepEqual([path.start.x, path.end.x, path.startDir, path.endDir], [100, 100, 1, 1]);
  });

  it('uses the outer sides of overlapping boxes', () => {
    const below = { x: 20, y: 200, width: 100, height: 100 };
    const path = edgePath(left, 50, below, 250);
    assert.equal(path.startDir, path.endDir);
  });
});

describe('bounds and fitTransform', () => {
  it('fits the content into the viewport', () => {
    const box1 = { x: 100, y: 50, width: 200, height: 100 };
    const box2 = { x: 500, y: 300, width: 100, height: 100 };
    const all = bounds([box1, box2]);
    assert.deepEqual(all, { x: 100, y: 50, width: 500, height: 350 });
    const fit = fitTransform(all, { width: 548, height: 1000 });
    assert.equal(fit.scale, 1);
    const small = fitTransform(all, { width: 298, height: 1000 });
    assert.equal(small.scale, 0.5);
    assert.equal(small.x, (298 - 250) / 2 - 50);
  });

  it('copes with nothing to fit', () => {
    assert.deepEqual(bounds([]), { x: 0, y: 0, width: 0, height: 0 });
    assert.deepEqual(fitTransform(bounds([]), { width: 100, height: 100 }), { scale: 1, x: 24, y: 24 });
  });
});

describe('tableKey', () => {
  it('keeps schema and name apart', () => {
    assert.notEqual(tableKey('a.b', 'c'), tableKey('a', 'b.c'));
  });
});

describe('table boxes', () => {
  it('finds the column row under a point', async () => {
    const { rowAt, rowCenter, HEADER_HEIGHT, ROW_HEIGHT } = await import('../../public/js/erd-layout.js');
    assert.equal(rowAt(10, 3), -1, 'header');
    assert.equal(rowAt(rowCenter(0), 3), 0);
    assert.equal(rowAt(rowCenter(2), 3), 2);
    assert.equal(rowAt(HEADER_HEIGHT + 2 + 3 * ROW_HEIGHT + 1, 3), -1, 'below the last row');
  });

  it('knows which tables can be changed', async () => {
    const { isEditable } = await import('../../public/js/erd-layout.js');
    assert.equal(isEditable({ schema: 'shop', external: false }), true);
    assert.equal(isEditable({ schema: 'ref', external: true }), false, 'other schema');
    assert.equal(isEditable({ schema: 'pg_catalog', external: false }), false);
    assert.equal(isEditable({ schema: 'information_schema', external: false }), false);
    assert.equal(isEditable({ schema: 'information_schema_x', external: false }), true);
  });

  it('reports differing key types', async () => {
    const { typeDifferences } = await import('../../public/js/erd-layout.js');
    assert.deepEqual(typeDifferences(['integer'], ['integer']), []);
    assert.deepEqual(typeDifferences(['character varying(20)'], ['character varying(40)']), [], 'length does not matter');
    assert.deepEqual(typeDifferences(['integer', 'text'], ['bigint', 'text']), [['integer', 'bigint']]);
  });
});

describe('boxesInFrame', () => {
  const boxes = [
    { key: 'a', x: 0, y: 0, width: 100, height: 50 },
    { key: 'b', x: 200, y: 0, width: 100, height: 50 },
    { key: 'c', x: 0, y: 200, width: 100, height: 50 },
  ];
  it('selects boxes the frame touches, in any direction', () => {
    assert.deepEqual(boxesInFrame({ x: 90, y: 40 }, { x: 210, y: 10 }, boxes), ['a', 'b']);
    assert.deepEqual(boxesInFrame({ x: 210, y: 10 }, { x: 90, y: 40 }, boxes), ['a', 'b']);
    assert.deepEqual(boxesInFrame({ x: -10, y: -10 }, { x: 400, y: 400 }, boxes), ['a', 'b', 'c']);
  });
  it('ignores boxes only next to the frame', () => {
    assert.deepEqual(boxesInFrame({ x: 120, y: 60 }, { x: 180, y: 180 }, boxes), []);
    assert.deepEqual(boxesInFrame({ x: 100, y: 0 }, { x: 200, y: 50 }, boxes), []);
  });
});

describe('ellipsize', () => {
  it('keeps short texts and cuts long ones with an ellipsis', () => {
    assert.equal(ellipsize('now()', 24), 'now()');
    assert.equal(ellipsize("nextval('shop.customer_id_seq'::regclass)", 12), "nextval('sh…");
    assert.equal([...ellipsize("nextval('shop.customer_id_seq'::regclass)", 12)].length, 12);
  });
  it('counts code points', () => {
    assert.equal(ellipsize('😀😀😀', 3), '😀😀😀');
    assert.equal(ellipsize('😀😀😀😀', 3), '😀😀…');
  });
});

describe('deletionImpact', () => {
  const edges = [
    { from: 'orders', to: 'customer' },
    { from: 'item', to: 'orders' },
    { from: 'customer', to: 'country' },
    { from: 'customer', to: 'customer' },
    { from: 'profile', to: 'customer' },
  ];
  it('counts links between, from and to the deleted tables', () => {
    assert.deepEqual(deletionImpact(['customer', 'orders'], edges), { tables: 2, links: 5, inside: 2, outgoing: 1, incoming: 2 });
    assert.deepEqual(deletionImpact(['item'], edges), { tables: 1, links: 1, inside: 0, outgoing: 1, incoming: 0 });
    assert.deepEqual(deletionImpact(['country'], edges), { tables: 1, links: 1, inside: 0, outgoing: 0, incoming: 1 });
  });
  it('counts tables once and handles tables without links', () => {
    assert.deepEqual(deletionImpact(new Set(['lonely', 'lonely']), edges), { tables: 1, links: 0, inside: 0, outgoing: 0, incoming: 0 });
    assert.deepEqual(deletionImpact([], edges), { tables: 0, links: 0, inside: 0, outgoing: 0, incoming: 0 });
  });
});

describe('copyName', () => {
  it('finds the first free name', () => {
    assert.equal(copyName('orders', ['orders']), 'orders_copy');
    assert.equal(copyName('orders', ['orders', 'orders_copy', 'orders_copy2']), 'orders_copy3');
  });
  it('stays within 63 characters', () => {
    const name = 'x'.repeat(63);
    assert.equal(copyName(name, [name]), `${'x'.repeat(58)}_copy`);
    assert.equal(copyName(name, [name, `${'x'.repeat(58)}_copy`]).length, 63);
  });
});

describe('suggested foreign keys', () => {
  const suggestion = (table, target, more = {}) => ({
    valid: true,
    schema: 'public',
    table,
    columns: [`${target}_id`],
    target_schema: 'public',
    target_table: target,
    target_columns: ['id'],
    ...more,
  });
  const suggestions = [
    suggestion('orders', 'customers', { name: 'orders_customer_fk' }),
    suggestion('items', 'orders'),
    suggestion('items', 'products', { valid: false, problem: 'target_not_found' }),
    suggestion('notes', 'customers'),
  ];
  const tables = new Map([['customers', 1], ['orders', 1], ['items', 1], ['products', 1]].map(([name]) => [tableKey('public', name), {}]));

  it('draws the chosen valid suggestions between tables of the diagram', () => {
    const edges = suggestionEdges(suggestions, tables, new Set([0, 2, 3]));
    assert.deepEqual(edges.map((edge) => edge.index), [0], 'not chosen, rejected and outside the diagram are left out');
    assert.equal(edges[0].from, tableKey('public', 'orders'));
    assert.equal(edges[0].to, tableKey('public', 'customers'));
    assert.deepEqual(edges[0].fk.target_columns, ['id']);
    assert.deepEqual(suggestionEdges(suggestions, tables, new Set([0, 1])).map((edge) => edge.index), [0, 1]);
    assert.deepEqual(suggestionEdges(null, tables, new Set([0])), []);
  });

  it('labels a suggestion', () => {
    assert.equal(suggestionLabel(suggestions[0]), 'public.orders (customers_id) → public.customers (id)');
    assert.equal(suggestionLabel({ table: 'a', columns: ['b'], target_table: 'c', target_columns: [] }), 'a (b) → c');
  });

  it('builds the values of the constraint DDL', () => {
    assert.deepEqual(constraintValues({ ...suggestions[0], on_delete: 'set_null', reason: 'x' }), {
      schema: 'public',
      table: 'orders',
      name: 'orders_customer_fk',
      type: 'foreign_key',
      columns: ['customers_id'],
      ref_schema: 'public',
      ref_table: 'customers',
      ref_columns: ['id'],
      on_delete: 'set_null',
    });
    assert.equal(constraintValues(suggestions[1]).name, undefined, 'PostgreSQL chooses the name');
    assert.equal(constraintValues(suggestions[1]).not_valid, undefined);
    assert.equal(constraintValues(suggestions[1], { notValid: true }).not_valid, true, 'NOT VALID for all');
    assert.equal(constraintValues({ ...suggestions[1], violations: 3 }).not_valid, true, 'violating rows');
    assert.equal(constraintValues({ ...suggestions[1], violations: 1000, violations_more: true }).not_valid, true);
    assert.equal(constraintValues({ ...suggestions[1], not_valid: true }).not_valid, true, 'as suggested');
  });
});

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Layout and geometry of entity-relationship diagrams (erd.js), without DOM
// access so it can be tested with Node (xt/js/erd-layout.test.mjs).
//
// Automatic layout in layers along the foreign keys: tables that are only
// referenced stand left, tables referencing them to their right (longest
// path ranking, cycles broken by DFS); within a layer the order follows the
// neighbours (barycenter sweeps) to keep lines short and crossings few.
// Layers taller than a limit wrap into several columns; tables without any
// foreign key go into a grid below.

export const GAP_X = 90;
export const GAP_Y = 28;

/** Key of a table in layouts and maps. */
export const tableKey = (schema, name) => JSON.stringify([schema, name]);

/**
 * @param {Array<{id: string, width: number, height: number}>} nodes  (sorted as they should appear first)
 * @param {Array<{from: string, to: string}>} edges  from = referencing table, to = referenced table
 * @param {{maxColumnHeight?: number}} [options]
 * @returns {Map<string, {x: number, y: number}>}
 */
export function layoutTables(nodes, edges, { maxColumnHeight } = {}) {
  const byId = new Map(nodes.map((node) => [node.id, node]));
  const outgoing = new Map(nodes.map((node) => [node.id, new Set()]));
  const neighbours = new Map(nodes.map((node) => [node.id, new Set()]));
  for (const { from, to } of edges) {
    if (from === to || !byId.has(from) || !byId.has(to)) continue;
    outgoing.get(from).add(to);
    neighbours.get(from).add(to);
    neighbours.get(to).add(from);
  }
  const connected = nodes.filter((node) => neighbours.get(node.id).size);
  const isolated = nodes.filter((node) => !neighbours.get(node.id).size);

  const acyclic = breakCycles(connected, outgoing);
  const rank = ranks(connected, acyclic);
  const layers = [];
  for (const node of connected) {
    const index = rank.get(node.id);
    if (!layers[index]) layers[index] = [];
    layers[index].push(node);
  }
  orderLayers(layers, neighbours);

  const positions = new Map();
  const totalArea = nodes.reduce((sum, node) => sum + (node.width + GAP_X) * (node.height + GAP_Y), 0);
  const limit = maxColumnHeight ?? Math.max(900, Math.sqrt(totalArea) * 1.1);
  let x = 0;
  let height = 0;
  const columns = [];
  for (const layer of layers.filter(Boolean)) {
    for (const column of wrap(layer, limit)) {
      const width = Math.max(...column.map((node) => node.width));
      const columnHeight = column.reduce((sum, node) => sum + node.height, 0) + GAP_Y * (column.length - 1);
      columns.push({ column, x, height: columnHeight });
      height = Math.max(height, columnHeight);
      x += width + GAP_X;
    }
  }
  for (const { column, x: left, height: columnHeight } of columns) {
    let y = (height - columnHeight) / 2;
    for (const node of column) {
      positions.set(node.id, { x: left, y: Math.round(y) });
      y += node.height + GAP_Y;
    }
  }

  // Grid of the tables without foreign keys below (or alone)
  const rowWidth = Math.max(x - GAP_X, 900);
  let left = 0;
  let top = connected.length ? height + GAP_Y * 3 : 0;
  let rowHeight = 0;
  for (const node of isolated) {
    if (left > 0 && left + node.width > rowWidth) {
      left = 0;
      top += rowHeight + GAP_Y;
      rowHeight = 0;
    }
    positions.set(node.id, { x: left, y: top });
    left += node.width + GAP_X / 2;
    rowHeight = Math.max(rowHeight, node.height);
  }
  return positions;
}

/** Outgoing edges without the ones closing a cycle (depth-first order). */
function breakCycles(nodes, outgoing) {
  const acyclic = new Map(nodes.map((node) => [node.id, []]));
  const state = new Map(); // 1 = on the stack, 2 = done
  const visit = (id) => {
    state.set(id, 1);
    for (const to of outgoing.get(id)) {
      if (state.get(to) === 1) continue; // back edge
      acyclic.get(id).push(to);
      if (!state.has(to)) visit(to);
    }
    state.set(id, 2);
  };
  for (const node of nodes) if (!state.has(node.id)) visit(node.id);
  return acyclic;
}

/** Longest path to a table referencing nothing (rank 0). */
function ranks(nodes, acyclic) {
  const rank = new Map();
  const visit = (id) => {
    if (rank.has(id)) return rank.get(id);
    rank.set(id, 0); // guard; the graph is acyclic
    const value = acyclic.get(id).reduce((max, to) => Math.max(max, visit(to) + 1), 0);
    rank.set(id, value);
    return value;
  };
  for (const node of nodes) visit(node.id);
  return rank;
}

/** Barycenter heuristic: sort each layer by the mean position of its neighbours. */
function orderLayers(layers, neighbours, sweeps = 4) {
  const present = layers.filter(Boolean);
  const position = new Map();
  const update = () => present.forEach((layer) => layer.forEach((node, index) => position.set(node.id, index / Math.max(1, layer.length - 1))));
  const sortLayer = (layer) => {
    const center = barycenters(layer, neighbours, position);
    layer.sort((a, b) => center.get(a.id) - center.get(b.id));
    update();
  };
  update();
  for (let sweep = 0; sweep < sweeps; sweep++) present.forEach(sortLayer);
}

/** Mean relative position of the neighbours of each node (its own without any). */
function barycenters(layer, neighbours, position) {
  return new Map(
    layer.map((node) => {
      const around = [...neighbours.get(node.id)].map((id) => position.get(id)).filter((value) => value !== undefined);
      return [node.id, around.length ? around.reduce((a, b) => a + b, 0) / around.length : position.get(node.id)];
    }),
  );
}

/** Split a layer into columns of at most limit height. */
function wrap(layer, limit) {
  const columns = [[]];
  let height = 0;
  for (const node of layer) {
    if (columns.at(-1).length && height + node.height > limit) {
      columns.push([]);
      height = 0;
    }
    columns.at(-1).push(node);
    height += node.height + GAP_Y;
  }
  return columns;
}

/**
 * Line ends of a foreign key in crow's foot notation.
 * source (referencing table): zero_many, or zero_one for a 1:1 key;
 * target (referenced table): one, or zero_one when the key columns may be NULL.
 */
export function cardinality(foreignKey) {
  return {
    source: foreignKey.one_to_one ? 'zero_one' : 'zero_many',
    target: foreignKey.optional ? 'zero_one' : 'one',
  };
}

/** Kinds of relationships, in the order of the legend. */
export const RELATION_KINDS = ['one_one', 'one_many', 'many_many', 'optional'];

/**
 * Kind of relationship a foreign key stands for, which colours its line:
 * many_many (a key of a junction table), one_one or one_many.
 * "optional" is no line kind of its own: it shows as the 0..1 badge.
 */
export function relationKind(foreignKey) {
  if (foreignKey.many_to_many) return 'many_many';
  return foreignKey.one_to_one ? 'one_one' : 'one_many';
}

/** Badge text of a line end (see cardinality). */
export function cardinalityLabel(end) {
  return { one: '1', zero_one: '0..1', zero_many: 'n' }[end] ?? '';
}

const STUB = 24;

/**
 * SVG path of a relationship from a row of the source box to a row of the
 * target box: horizontal stubs at the facing sides, a cubic curve between;
 * self references loop on the right side.
 * Boxes are {x, y, width, height}; sourceY/targetY absolute row centers.
 * @returns {{d: string, start: {x: number, y: number}, end: {x: number, y: number}, startDir: number, endDir: number}}
 *   startDir/endDir: +1 = the line leaves to the right, -1 = to the left
 */
export function edgePath(source, sourceY, target, targetY) {
  let startDir;
  let endDir;
  if (source === target) {
    startDir = 1;
    endDir = 1;
  } else if (source.x + source.width + STUB < target.x) {
    startDir = 1;
    endDir = -1;
  } else if (target.x + target.width + STUB < source.x) {
    startDir = -1;
    endDir = 1;
  } else {
    // Overlapping horizontally: both on the side away from the other center
    const right = source.x + source.width / 2 <= target.x + target.width / 2;
    startDir = right ? -1 : 1;
    endDir = startDir;
  }
  const start = { x: startDir > 0 ? source.x + source.width : source.x, y: sourceY };
  const end = { x: endDir > 0 ? target.x + target.width : target.x, y: targetY };
  const a = { x: start.x + startDir * STUB, y: start.y };
  const b = { x: end.x + endDir * STUB, y: end.y };
  let bend = Math.max(40, Math.abs(b.x - a.x) / 2);
  if (source === target) bend = 40 + Math.abs(targetY - sourceY) / 4;
  const c1 = { x: a.x + startDir * bend, y: a.y };
  const c2 = { x: b.x + endDir * bend, y: b.y };
  const n = (value) => Math.round(value * 10) / 10;
  const d = `M ${n(start.x)} ${n(start.y)} L ${n(a.x)} ${n(a.y)} C ${n(c1.x)} ${n(c1.y)} ${n(c2.x)} ${n(c2.y)} ${n(b.x)} ${n(b.y)} L ${n(end.x)} ${n(end.y)}`;
  return { d, start, end, startDir, endDir };
}

/** Bounding box of positioned boxes: {x, y, width, height} (zero size when empty). */
export function bounds(boxes) {
  if (!boxes.length) return { x: 0, y: 0, width: 0, height: 0 };
  const left = Math.min(...boxes.map((box) => box.x));
  const top = Math.min(...boxes.map((box) => box.y));
  const right = Math.max(...boxes.map((box) => box.x + box.width));
  const bottom = Math.max(...boxes.map((box) => box.y + box.height));
  return { x: left, y: top, width: right - left, height: bottom - top };
}

/** Scale and translation that fit a box into a viewport with a margin (scale at most 1). */
export function fitTransform(box, viewport, margin = 24) {
  if (!box.width || !box.height) return { scale: 1, x: margin, y: margin };
  const scale = Math.min(1, (viewport.width - 2 * margin) / box.width, (viewport.height - 2 * margin) / box.height);
  const clamped = Math.max(0.05, scale);
  return {
    scale: clamped,
    x: (viewport.width - box.width * clamped) / 2 - box.x * clamped,
    y: (viewport.height - box.height * clamped) / 2 - box.y * clamped,
  };
}

// ---- Table boxes (shared with erd.js) ---------------------------------------

export const HEADER_HEIGHT = 26;
export const ROW_HEIGHT = 20;

/** Vertical center of column row index (relative to the box top). */
export const rowCenter = (index) => HEADER_HEIGHT + index * ROW_HEIGHT + ROW_HEIGHT / 2 + 2;

/** Column row at a y offset inside a box with count columns, or -1 (header, below the rows). */
export function rowAt(y, count) {
  const index = Math.floor((y - HEADER_HEIGHT - 2) / ROW_HEIGHT);
  return y >= HEADER_HEIGHT + 2 && index < count ? index : -1;
}

/** System schemas and tables of other schemas are only shown, never changed. */
export function isEditable(table) {
  return !table.external && !/^(?:pg_|information_schema$)/.test(table.schema);
}

/**
 * Column pairs of a foreign key whose types differ (PostgreSQL may still
 * accept them, e.g. integer → bigint, but usually they are a mistake).
 * @returns {Array<[string, string]>}
 */
export function typeDifferences(sourceTypes, targetTypes) {
  const base = (type) => type.replace(/\[\]$/, '[]').replace(/\(.*\)/, '').trim();
  return sourceTypes.map((type, i) => [type, targetTypes[i]]).filter(([a, b]) => b !== undefined && base(a) !== base(b));
}

// ---- Selection, column details, deleting ------------------------------------

/**
 * Keys of the boxes that overlap a rectangle given by two corners (a frame
 * drawn with the pointer, in any direction).
 * @param {{x: number, y: number}} a
 * @param {{x: number, y: number}} b
 * @param {Array<{key: string, x: number, y: number, width: number, height: number}>} boxes
 * @returns {string[]}
 */
export function boxesInFrame(a, b, boxes) {
  const left = Math.min(a.x, b.x);
  const right = Math.max(a.x, b.x);
  const top = Math.min(a.y, b.y);
  const bottom = Math.max(a.y, b.y);
  return boxes.filter((box) => box.x < right && box.x + box.width > left && box.y < bottom && box.y + box.height > top).map((box) => box.key);
}

/**
 * Text cut to at most max characters, with an ellipsis when cut.
 * Counts code points, so surrogate pairs stay whole.
 */
export function ellipsize(text, max) {
  const chars = [...String(text)];
  return chars.length <= max ? chars.join('') : `${chars.slice(0, Math.max(1, max - 1)).join('')}…`;
}

/**
 * What deleting tables does to the relationships of the diagram.
 * @param {Iterable<string>} keys  tables to delete
 * @param {Array<{from: string, to: string}>} edges  from = referencing table
 * @returns {{tables: number, links: number, inside: number, outgoing: number, incoming: number}}
 *   inside: between deleted tables (incl. self references); outgoing: from a
 *   deleted to a remaining table (dropped with the table); incoming: from a
 *   remaining table to a deleted one (needs CASCADE, which drops them)
 */
export function deletionImpact(keys, edges) {
  const deleted = new Set(keys);
  const impact = { tables: deleted.size, links: 0, inside: 0, outgoing: 0, incoming: 0 };
  for (const { from, to } of edges) {
    const source = deleted.has(from);
    const target = deleted.has(to);
    if (source && target) impact.inside++;
    else if (source) impact.outgoing++;
    else if (target) impact.incoming++;
  }
  impact.links = impact.inside + impact.outgoing + impact.incoming;
  return impact;
}

/** First free name for a copy: name_copy, name_copy2, … (at most 63 characters). */
export function copyName(name, existing) {
  const taken = new Set(existing);
  for (let n = 1; ; n++) {
    const suffix = n === 1 ? '_copy' : `_copy${n}`;
    const candidate = `${[...name].slice(0, 63 - suffix.length).join('')}${suffix}`;
    if (!taken.has(candidate)) return candidate;
  }
}

// ---- Suggested foreign keys (AI assistant, task "relations") -----------

const qualifiedName = (schema, name) => (schema ? `${schema}.${name}` : name);

/**
 * "public.invoice (order_id) → public.orders (id)"
 * @param {{schema?: string, table: string, columns?: string[], target_schema?: string, target_table: string, target_columns?: string[]}} suggestion
 */
export function suggestionLabel(suggestion) {
  const columns = (list) => (list?.length ? ` (${list.join(', ')})` : '');
  return `${qualifiedName(suggestion.schema, suggestion.table)}${columns(suggestion.columns)} → ` +
    `${qualifiedName(suggestion.target_schema, suggestion.target_table)}${columns(suggestion.target_columns)}`;
}

/**
 * Dashed preview lines of the chosen valid suggestions whose two tables are
 * in the diagram.
 * @param {Array<object>} suggestions  the relations of the answer
 * @param {{has: (key: string) => boolean}} tables  keys (tableKey) of the diagram's tables
 * @param {Set<number>} chosen  indexes of the chosen suggestions
 * @returns {Array<{index: number, from: string, to: string, fk: object}>}
 */
export function suggestionEdges(suggestions, tables, chosen) {
  return (suggestions ?? []).flatMap((suggestion, index) => {
    if (!suggestion.valid || !chosen.has(index)) return [];
    const from = tableKey(suggestion.schema, suggestion.table);
    const to = tableKey(suggestion.target_schema, suggestion.target_table);
    if (!tables.has(from) || !tables.has(to)) return [];
    return [{ index, from, to, fk: { ...suggestion, name: suggestion.name ?? '' } }];
  });
}

/**
 * Values of the constraint DDL (Service::DDL::Constraint) for a valid
 * suggestion; NOT VALID when asked for, when the assistant wrote it or when
 * existing rows would violate the key.
 * @param {object} suggestion
 * @param {{notValid?: boolean}} [options]
 */
export function constraintValues(suggestion, { notValid = false } = {}) {
  const values = {
    schema: suggestion.schema,
    table: suggestion.table,
    type: 'foreign_key',
    columns: [...suggestion.columns],
    ref_schema: suggestion.target_schema,
    ref_table: suggestion.target_table,
    ref_columns: [...suggestion.target_columns],
  };
  if (suggestion.name) values.name = suggestion.name;
  for (const field of ['on_delete', 'on_update']) if (suggestion[field]) values[field] = suggestion[field];
  if (suggestion.deferrable) values.deferrable = true;
  if (suggestion.initially_deferred) values.initially_deferred = true;
  if (notValid || suggestion.not_valid || suggestion.violations > 0 || suggestion.violations_more) values.not_valid = true;
  return values;
}

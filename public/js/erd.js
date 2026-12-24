// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Entity-relationship diagrams: tables with columns and the foreign keys
// between them as SVG in a workspace tab (GET .../erd, Controller::ERD).
// Tables can be dragged (positions are saved per user and scope), the view
// panned and zoomed; the diagram downloads as SVG or PNG.
//
// Design: tables, columns and constraints are created, changed and dropped
// with the dialogs of tables.js and structure.js (DDL with SQL preview);
// a foreign key is drawn by dragging the handle of a column onto a column of
// another table. Tables of system schemas and of other schemas stay read-only.
//
// Toolbar and table headers: show or hide the column details (types,
// defaults) for all tables or one; edit, copy and delete the selected
// tables (Ctrl/⌘-click adds to the selection, Shift-drag on the background
// selects with a frame); the SQL script of the diagram or the selection
// opens in the query tool or downloads as a .sql file.
//
// Relationship lines are coloured by kind (1:1, 1:n, n:m over a junction
// table) and carry cardinality badges at both ends; a collapsible legend
// explains them, hovering one of its entries highlights the lines of that kind.
//
// AI assistant: "Relations" asks for missing foreign keys of the selected
// tables (else of the diagram); the backend checks each suggestion. The valid
// ones are listed with checkboxes and drawn as dashed lines, the rejected
// ones with the reason; the chosen ones are created together in one
// transaction (constraint DDL, SQL preview, confirmation).

import { aiAvailable, askAssistant, errorMessage } from './ai.js';
import { api } from './api.js';
import { showContextMenu } from './contextmenu.js';
import { openDialog } from './dialog.js';
import { h } from './dom.js';
import { ddlPath, nameList, nodeId } from './ddl.js';
import {
  bounds,
  boxesInFrame,
  cardinality,
  cardinalityLabel,
  constraintValues,
  copyName,
  deletionImpact,
  edgePath,
  ellipsize,
  fitTransform,
  HEADER_HEIGHT,
  isEditable,
  layoutTables,
  RELATION_KINDS,
  relationKind,
  ROW_HEIGHT,
  rowCenter,
  suggestionEdges,
  suggestionLabel,
  tableKey,
  typeDifferences,
} from './erd-layout.js';
import { formatNumber } from './format.js';
import { statusBox } from './forms.js';
import { t, tn } from './i18n.js';
import { icon } from './icons.js';
import { addColumn, addConstraint, dropColumn, dropConstraint, editColumn, editConstraint } from './structure.js';
import { copyTable, createTable, dropTables, editTable } from './tables.js';
import { maintenanceItems } from './maintenance.js';
import { showToast } from './toast.js';
import { getTabs, getTree, hasAction, registerAction, runAction } from './workspace.js';

const SVG_NS = 'http://www.w3.org/2000/svg';
const PADDING = 8;
const MIN_WIDTH = 140;
const MAX_TEXT = 260;
const MAX_DEFAULT = 24;
const KEY_STEP = 10;
const SAVE_DELAY_MS = 700;
const ZOOM_STEP = 1.2;
const DRAG_THRESHOLD = 3;
const ICON_SIZE = 14;
const ICON_STEP = 20;
const COPY_OFFSET = 30;
const LEGEND_KEY = 'gagnastjori.erd.legend';
const BADGE_HEIGHT = 14;
const BADGE_CHAR = 6;
const BADGE_OFFSET = 14; // from the box edge along the line end
const BADGE_RISE = 13; // above the line
const LEGEND_ROW = 18;

// Properties copied into the standalone SVG of a download (no stylesheet there)
const EXPORT_STYLES = ['fill', 'stroke', 'stroke-width', 'stroke-dasharray', 'opacity', 'font-family', 'font-size', 'font-weight'];

/** SVG element with attributes (class as attribute) and children. */
function svg(tag, attrs, ...children) {
  const el = document.createElementNS(SVG_NS, tag);
  for (const [key, value] of Object.entries(attrs ?? {})) {
    if (value !== null && value !== undefined && value !== false) el.setAttribute(key, String(value));
  }
  for (const child of children.flat()) {
    if (child !== null && child !== undefined) el.append(child);
  }
  return el;
}

/** @param {{connId: number, dbname: string, schema?: string, table?: string}} context */
export function openErd(context) {
  const { connId, dbname, schema = null, table = null } = context;
  const name = table ? `${schema}.${table}` : schema ?? dbname;
  return getTabs().open({
    id: `erd:${connId}:${dbname}:${schema ?? ''}:${table ?? ''}`,
    title: t('ERD – {name}', { name }),
    render: (panel, tab) => {
      tab.button.title = `${t('ERD – {name}', { name })} (${dbname})`;
      tab.data.view = new ErdView(panel, { connId, dbname, schema, table });
    },
    onActivate: (tab) => tab.data.view?.resize(),
    onClose: (tab) => tab.data.view?.destroy(),
  });
}

class ErdView {
  constructor(panel, context) {
    this.panel = panel;
    this.context = context;
    this.base = `/api/connections/${context.connId}/db/${encodeURIComponent(context.dbname)}/erd`;
    this.scope = context.table ?
      `table:${JSON.stringify([context.schema, context.table])}` :
      context.schema ? `schema:${context.schema}` : 'database';
    this.view = { scale: 1, x: 0, y: 0 };
    this.tables = new Map(); // key → {table, width, height, x, y, rows: Map(column → row index), element}
    this.edges = [];
    this.selection = new Set(); // keys of the selected tables
    this.details = true; // column details of the diagram (each table may differ)
    this.pointerActive = false;
    this.saveTimer = null;
    this.pending = new Map(); // key → {x, y, details?} of tables created, renamed or copied here
    this.selectAfterLoad = null;
    this.layoutChanged = false;
    this.rendered = false;
    this.destroyed = false;
    this.measure = document.createElement('canvas').getContext('2d');
    this.suggestions = null; // checked foreign key suggestions of the assistant
    this.chosen = new Set(); // their indexes chosen for creating
    this.suggestionLines = [];
    this.suggesting = null; // AbortController of the running request

    this.filter = h('input', {
      type: 'search',
      class: 'erd-filter',
      placeholder: t('Find table'),
      'aria-label': t('Find table'),
      on: { input: () => this._applyFilter(), keydown: (event) => event.key === 'Enter' && this._focusFirstMatch() },
    });
    this.info = h('span', { class: 'grid-info', role: 'status' });
    this.zoomLabel = h('span', { class: 'erd-zoom mono', 'aria-live': 'polite' });
    const button = (text, title, action) => h('button', { class: 'btn', type: 'button', text, title, 'aria-label': title, on: { click: action } });
    const iconButton = (name, title, action, label = null) =>
      h('button', { class: `btn${label ? '' : ' btn-icon'}`, type: 'button', title, 'aria-label': title, on: { click: action } }, icon(name), label);
    this.detailsButton = iconButton('eye', '', () => this.toggleDetails());
    this.editButton = iconButton('pencil', t('Edit the selected table'), () => this.editSelected());
    this.copyButton = iconButton('copy', t('Copy the selected table'), () => this.copySelected());
    this.deleteButton = iconButton('trash', t('Delete the selected tables'), () => this.deleteSelected());
    this.deleteButton.classList.add('btn-danger-icon');
    const toolbar = h(
      'div',
      { class: 'grid-toolbar' },
      button(t('⟳ Refresh'), t('Reload the diagram'), () => this.load()),
      button(t('Auto layout'), t('Arrange the tables automatically (forgets the saved positions)'), () => this.autoLayout()),
      button('−', t('Zoom out'), () => this.zoomBy(1 / ZOOM_STEP)),
      this.zoomLabel,
      button('+', t('Zoom in'), () => this.zoomBy(ZOOM_STEP)),
      button(t('Fit'), t('Fit the diagram into the view'), () => this.fit()),
      this.filter,
      h('span', { class: 'toolbar-group', role: 'group', 'aria-label': t('Tables') }, this.detailsButton, this.editButton, this.copyButton, this.deleteButton),
      h('span', { class: 'spacer' }),
      this.info,
      button(t('SVG'), t('Download as SVG'), () => this.download('svg')),
      button(t('PNG'), t('Download as PNG'), () => this.download('png')),
      iconButton('script', t('Create the SQL script of the diagram or of the selected tables'), () => this.scriptDialog(), t('SQL')),
      aiAvailable() ?
        iconButton('assistant', t('Suggest missing foreign keys of the selected tables (else of the diagram) with the AI assistant'), () => this.suggestRelations(), t('Relations')) :
        null,
    );
    this._updateDetailsButton();
    this._updateActions();

    this.defs = svg('defs', {}, ...markers());
    this.edgeLayer = svg('g', { class: 'erd-edges' });
    this.tableLayer = svg('g', { class: 'erd-tables' });
    this.viewport = svg('g', { class: 'erd-viewport' }, this.edgeLayer, this.tableLayer);
    this.canvas = svg(
      'svg',
      { class: 'erd-canvas', tabindex: '0', role: 'img', 'aria-label': t('Entity-relationship diagram') },
      this.defs,
      this.viewport,
    );
    this.error = h('div', { class: 'result-error', role: 'alert', hidden: true });
    this.empty = h('p', { class: 'result-message muted', hidden: true, text: t('No tables.') });

    panel.classList.add('erd');
    this.suggestionPanel = h('aside', { class: 'erd-suggestions', hidden: true, 'aria-label': t('Suggested foreign keys') });
    this.legend = this._legendElement();
    panel.append(toolbar, this.error, h('div', { class: 'erd-host' }, this.canvas, this.empty, this.legend, this.suggestionPanel));
    this._bindCanvas();
    this.load();
  }

  destroy() {
    this.destroyed = true;
    this.suggesting?.abort();
    if (this.saveTimer) this._save();
  }

  resize() {
    this._applyView();
  }

  async load() {
    this.error.hidden = true;
    this.info.textContent = t('Loading …');
    const query = { schema: this.context.schema ?? undefined, table: this.context.table ?? undefined };
    let diagram;
    let saved;
    try {
      [diagram, saved] = await Promise.all([
        api.get(this.base, { query, toast: false }),
        api.get(`${this.base}/layout`, { query: { scope: this.scope }, toast: false }).catch(() => ({ positions: null, details: true })),
      ]);
    } catch (err) {
      this.error.replaceChildren(h('strong', { text: err.message }), err.detail ? h('pre', { class: 'mono', text: err.detail }) : null);
      this.error.hidden = false;
      this.info.textContent = '';
      return;
    }
    if (this.destroyed) return;
    // The saved choice counts on opening; later the current one
    if (!this.rendered) this.details = saved.details !== false;
    this.rendered = true;
    this._updateDetailsButton();
    this._render(diagram, saved.positions ?? []);
  }

  // ---- Legend ------------------------------------------------------------

  /** Legend of the relationship kinds; open or closed as last time (localStorage). */
  _legendElement() {
    const items = RELATION_KINDS.map((kind) =>
      h(
        'li',
        {
          class: `erd-legend-item erd-relation--${kind}`,
          on: {
            mouseenter: () => {
              this.canvas.dataset.highlight = kind;
            },
            mouseleave: () => delete this.canvas.dataset.highlight,
          },
        },
        legendSwatch(kind),
        h('span', { text: legendText(kind) }),
      ),
    );
    const legend = h(
      'details',
      { class: 'erd-legend', open: localStorage.getItem(LEGEND_KEY) !== '0' },
      h('summary', { text: t('Legend') }),
      h('ul', { class: 'erd-legend-list' }, items),
    );
    legend.addEventListener('toggle', () => localStorage.setItem(LEGEND_KEY, legend.open ? '1' : '0'));
    return legend;
  }

  /** Legend of the kinds in the diagram for a download, below the box; {element, height} (null without lines). */
  _exportLegend(box, margin) {
    const kinds = RELATION_KINDS.filter((kind) => this.edges.some((edge) => relationKinds(edge.fk).includes(kind)));
    if (!kinds.length) return null;
    const top = box.y + box.height + margin;
    const element = svg(
      'g',
      { class: 'erd-export-legend' },
      kinds.map((kind, index) => {
        const y = top + index * LEGEND_ROW + LEGEND_ROW / 2;
        return svg(
          'g',
          { class: `erd-relation erd-relation--${kind}` },
          svg('path', { class: 'erd-edge', d: `M ${box.x} ${y} h 28` }),
          svg('text', { class: 'erd-legend-text', x: box.x + 36, y, 'dominant-baseline': 'middle' }, legendText(kind)),
        );
      }),
    );
    return { element, height: kinds.length * LEGEND_ROW };
  }

  // ---- Rendering ---------------------------------------------------------

  _render(diagram, saved) {
    const previous = new Map([...this.tables].map(([key, entry]) => [key, { x: entry.x, y: entry.y, details: entry.details }]));
    const selected = new Set(this.selection);
    this.tables.clear();
    this.tableLayer.replaceChildren();
    this.edgeLayer.replaceChildren();
    this.selection.clear();
    this.diagram = diagram;

    // Saved (or, on refresh, current) positions first; new tables laid out below them
    const known = new Map(saved.map((p) => [tableKey(p.schema, p.name), p]));
    for (const [key, position] of previous) known.set(key, position);
    for (const [key, position] of this.pending) known.set(key, position);
    this.pending.clear();

    for (const table of diagram.tables) {
      const key = tableKey(table.schema, table.name);
      const details = typeof known.get(key)?.details === 'boolean' ? known.get(key).details : this.details;
      this.tables.set(key, { key, table, details, ...this._size(table, details), rows: new Map(table.columns.map((c, i) => [c.name, i])) });
    }
    this.edges = diagram.foreign_keys
      .map((fk) => ({ fk, from: tableKey(fk.schema, fk.table), to: tableKey(fk.target_schema, fk.target_table) }))
      .filter((edge) => this.tables.has(edge.from) && this.tables.has(edge.to));
    const placed = [...this.tables.values()].filter((entry) => known.has(entry.key));
    for (const entry of placed) Object.assign(entry, { x: known.get(entry.key).x, y: known.get(entry.key).y });
    const fresh = [...this.tables.values()].filter((entry) => !known.has(entry.key));
    if (fresh.length) {
      const positions = layoutTables(
        fresh.map((entry) => ({ id: entry.key, width: entry.width, height: entry.height })),
        this.edges.map(({ from, to }) => ({ from, to })),
      );
      const below = placed.length ? bounds(placed).y + bounds(placed).height + 60 : 0;
      for (const entry of fresh) Object.assign(entry, { x: positions.get(entry.key).x, y: positions.get(entry.key).y + below });
    }

    for (const entry of this.tables.values()) {
      entry.element = this._tableElement(entry);
      this.tableLayer.append(entry.element);
    }
    for (const edge of this.edges) {
      const kind = relationKind(edge.fk);
      const ends = cardinality(edge.fk);
      edge.element = svg('path', { class: 'erd-edge', 'marker-start': `url(#erd-${kind}-${ends.source})`, 'marker-end': `url(#erd-${kind}-${ends.target})` });
      edge.badges = [badge(cardinalityLabel(ends.source)), badge(cardinalityLabel(ends.target))];
      // Wide invisible twin: easier to hit with the pointer
      edge.hit = svg('path', { class: 'erd-edge-hit' }, svg('title', {}, edgeTitle(edge.fk)));
      edge.group = svg(
        'g',
        { class: `erd-relation erd-relation--${kind}${edge.fk.optional ? ' erd-relation--optional' : ''}` },
        edge.element,
        ...edge.badges,
        edge.hit,
      );
      this.edgeLayer.append(edge.group);
      this._bindEdge(edge);
    }
    this._drawEdges();
    this._drawSuggestions();
    const after = this.selectAfterLoad;
    this.selectAfterLoad = null;
    this._setSelection(after && this.tables.has(after) ? [after] : [...selected].filter((key) => this.tables.has(key)));
    this._applyFilter();
    this.empty.hidden = this.tables.size > 0;

    const parts = [
      tn('{n} table', '{n} tables', diagram.tables.length),
      tn('{n} foreign key', '{n} foreign keys', this.edges.length),
    ];
    if (diagram.truncated) parts.push(t('only the first {n} tables', { n: formatNumber(diagram.max_tables) }));
    this.info.textContent = parts.join(' · ');
    if (!previous.size) this.fit();
    if (this.layoutChanged) {
      this.layoutChanged = false;
      this._scheduleSave();
    }
  }

  /** Width (from the text widths) and height of a table box; without details only keys and names. */
  _size(table, details) {
    const family = getComputedStyle(this.panel).fontFamily;
    const width = (text, font) => {
      this.measure.font = `${font} ${family}`;
      return Math.min(MAX_TEXT, this.measure.measureText(text).width);
    };
    const keyWidth = Math.max(0, ...table.columns.map((c) => width(keyLabel(c), '600 10px')));
    const nameWidth = Math.max(0, ...table.columns.map((c) => width(c.name, c.not_null ? '600 12px' : '12px')));
    const typeWidth = details ? Math.max(0, ...table.columns.map((c) => width(typeLabel(c), '11px'))) : 0;
    const icons = (isEditable(table) ? 2 : 1) * ICON_STEP;
    const junction = table.junction ? badgeWidth(JUNCTION_LABEL) + 6 : 0;
    const title = width(tableTitle(table, this.context.schema), '600 13px') + icons + junction + 4;
    const body = (keyWidth ? keyWidth + 6 : 0) + nameWidth + (details ? 16 + typeWidth : 0);
    return {
      keyWidth,
      nameWidth,
      width: Math.ceil(Math.max(MIN_WIDTH, title, body) + 2 * PADDING),
      height: HEADER_HEIGHT + Math.max(1, table.columns.length) * ROW_HEIGHT + 4,
    };
  }

  _tableElement(entry) {
    const { table } = entry;
    const name = tableTitle(table, this.context.schema);
    const group = svg('g', {
      class: `erd-table${table.external ? ' erd-external' : ''}${table.junction ? ' erd-junction' : ''}`,
      tabindex: '0',
      role: 'group',
      'aria-label': table.external ? t('{name} (other schema)', { name }) : name,
      transform: `translate(${entry.x} ${entry.y})`,
    });
    const title = [
      `${table.schema}.${table.name}`,
      table.kind === 'partitioned_table' ? t('Partitioned table') : null,
      table.external ? t('Table of another schema (referenced)') : null,
      table.junction ? t('Junction table of a many-to-many relationship') : null,
      table.comment,
    ].filter(Boolean);
    group.append(
      svg('title', {}, title.join('\n')),
      svg('rect', { class: 'erd-box', width: entry.width, height: entry.height, rx: 6 }),
      svg('path', { class: 'erd-header', d: `M 0 6 a 6 6 0 0 1 6 -6 h ${entry.width - 12} a 6 6 0 0 1 6 6 v ${HEADER_HEIGHT - 6} h ${-entry.width} z` }),
      svg('text', { class: 'erd-title', x: PADDING, y: HEADER_HEIGHT / 2 + 1, 'dominant-baseline': 'middle' }, name),
    );
    const editable = isEditable(table);
    // Header buttons from the right: details, edit
    const buttons = [
      {
        name: entry.details ? 'eye' : 'eye-off',
        title: entry.details ? t('Hide the column details of this table') : t('Show the column details of this table'),
        action: () => this._toggleTableDetails(entry),
      },
      ...(editable ? [{ name: 'pencil', title: t('Edit table …'), action: () => this._editTable(entry) }] : []),
    ];
    buttons.forEach((button, index) => {
      const x = entry.width - PADDING - ICON_SIZE - index * ICON_STEP;
      const y = (HEADER_HEIGHT - ICON_SIZE) / 2;
      const element = svg(
        'g',
        { class: 'erd-icon', 'data-icon': button.name },
        svg('title', {}, button.title),
        svg('rect', { class: 'erd-icon-hit', x: x - 3, y: y - 3, width: ICON_SIZE + 6, height: ICON_SIZE + 6, rx: 3 }),
        icon(button.name, { size: ICON_SIZE, x, y, className: 'erd-icon-glyph' }),
      );
      element.addEventListener('pointerdown', (event) => event.stopPropagation());
      element.addEventListener('dblclick', (event) => event.stopPropagation());
      element.addEventListener('click', (event) => {
        event.stopPropagation();
        button.action();
      });
      group.append(element);
    });
    if (table.junction) {
      const x = entry.width - PADDING - buttons.length * ICON_STEP - badgeWidth(JUNCTION_LABEL) / 2 - 2;
      group.append(badge(JUNCTION_LABEL, { class: 'erd-badge erd-junction-badge', transform: `translate(${round(x)} ${HEADER_HEIGHT / 2})` }));
    }
    const nameX = PADDING + (entry.keyWidth ? entry.keyWidth + 6 : 0);
    table.columns.forEach((column, index) => {
      const y = rowCenter(index);
      const row = svg('g', { class: `erd-row${column.primary_key ? ' erd-pk' : ''}${column.foreign_key ? ' erd-fk' : ''}`, 'data-column': column.name });
      row.append(
        svg('title', {}, columnTitle(column)),
        svg('rect', { class: 'erd-row-bg', x: 1, y: y - ROW_HEIGHT / 2, width: entry.width - 2, height: ROW_HEIGHT }),
        keyLabel(column) ? svg('text', { class: 'erd-key', x: PADDING, y, 'dominant-baseline': 'middle' }, keyLabel(column)) : null,
        svg('text', { class: `erd-column${column.not_null ? ' erd-not-null' : ''}`, x: nameX, y, 'dominant-baseline': 'middle' }, column.name),
        entry.details ?
          svg('text', { class: 'erd-type', x: entry.width - PADDING, y, 'text-anchor': 'end', 'dominant-baseline': 'middle' }, typeLabel(column)) :
          null,
      );
      if (editable) {
        const handle = svg('circle', { class: 'erd-handle', cx: entry.width, cy: y, r: 5 }, svg('title', {}, t('Drag onto a column of another table to add a foreign key')));
        row.append(handle);
        handle.addEventListener('pointerdown', (event) => this._startConnect(event, entry, column));
      }
      row.addEventListener('contextmenu', (event) => this._rowMenu(event, entry, column));
      group.append(row);
    });
    if (!table.columns.length) {
      group.append(svg('text', { class: 'erd-type', x: PADDING, y: HEADER_HEIGHT + ROW_HEIGHT / 2 + 2, 'dominant-baseline': 'middle' }, t('(no columns)')));
    }
    this._bindTable(group, entry);
    return group;
  }

  /** Absolute vertical center of a column row (the header for unknown columns). */
  _rowY(entry, column) {
    const index = entry.rows.get(column);
    return entry.y + (index === undefined ? HEADER_HEIGHT / 2 : rowCenter(index));
  }

  _drawEdges(onlyKey = null) {
    for (const edge of this.edges) {
      if (onlyKey && edge.from !== onlyKey && edge.to !== onlyKey) continue;
      const source = this.tables.get(edge.from);
      const target = this.tables.get(edge.to);
      const path = edgePath(source, this._rowY(source, edge.fk.columns[0]), target, this._rowY(target, edge.fk.target_columns[0]));
      edge.element.setAttribute('d', path.d);
      edge.hit.setAttribute('d', path.d);
      placeBadge(edge.badges[0], path.start, path.startDir);
      placeBadge(edge.badges[1], path.end, path.endDir);
    }
    for (const line of this.suggestionLines) {
      if (onlyKey && line.from !== onlyKey && line.to !== onlyKey) continue;
      const source = this.tables.get(line.from);
      const target = this.tables.get(line.to);
      line.element.setAttribute('d', edgePath(source, this._rowY(source, line.fk.columns[0]), target, this._rowY(target, line.fk.target_columns[0])).d);
    }
  }

  _move(entry, x, y) {
    entry.x = Math.round(x);
    entry.y = Math.round(y);
    entry.element.setAttribute('transform', `translate(${entry.x} ${entry.y})`);
    this._drawEdges(entry.key);
  }

  // ---- Selection, filter -------------------------------------------------

  /** Select one table (null: none). */
  _select(key) {
    this._setSelection(key === null ? [] : [key]);
  }

  _toggleSelection(key) {
    const keys = new Set(this.selection);
    if (keys.has(key)) keys.delete(key);
    else keys.add(key);
    this._setSelection(keys);
  }

  _setSelection(keys) {
    this.selection = new Set(keys);
    const related = new Set();
    for (const edge of this.edges) {
      const active = this.selection.has(edge.from) || this.selection.has(edge.to);
      edge.element.classList.toggle('erd-active', active);
      if (active) related.add(edge.from).add(edge.to);
    }
    for (const entry of this.tables.values()) {
      const selected = this.selection.has(entry.key);
      entry.element.classList.toggle('erd-selected', selected);
      entry.element.classList.toggle('erd-related', !selected && related.has(entry.key));
    }
    this._updateActions();
  }

  _selectedEntries() {
    return [...this.selection].map((key) => this.tables.get(key)).filter(Boolean);
  }

  /** Toolbar buttons for the selection: edit and copy one table, delete one or more. */
  _updateActions() {
    const editable = this._selectedEntries().filter((entry) => isEditable(entry.table));
    const one = this.selection.size === 1 && editable.length === 1;
    this.editButton.disabled = !one;
    this.copyButton.disabled = !one;
    this.deleteButton.disabled = !editable.length;
  }

  // ---- Column details ----------------------------------------------------

  _updateDetailsButton() {
    const title = this.details ? t('Hide the column details of all tables') : t('Show the column details of all tables');
    this.detailsButton.replaceChildren(icon(this.details ? 'eye' : 'eye-off'));
    this.detailsButton.title = title;
    this.detailsButton.setAttribute('aria-label', title);
    this.detailsButton.setAttribute('aria-pressed', String(this.details));
  }

  /** Show or hide the details of all tables (also the ones switched separately). */
  toggleDetails() {
    this.details = !this.details;
    this._updateDetailsButton();
    for (const entry of this.tables.values()) {
      entry.details = this.details;
      this._rebuild(entry);
    }
    this._drawEdges();
    this._scheduleSave();
  }

  _toggleTableDetails(entry) {
    entry.details = !entry.details;
    this._rebuild(entry);
    this._drawEdges(entry.key);
    this._scheduleSave();
  }

  /** Draw a table anew (new size); selection, filter and focus stay. */
  _rebuild(entry) {
    const old = entry.element;
    const focused = old.contains(document.activeElement);
    Object.assign(entry, this._size(entry.table, entry.details));
    entry.element = this._tableElement(entry);
    old.replaceWith(entry.element);
    entry.element.classList.toggle('erd-selected', this.selection.has(entry.key));
    entry.element.classList.toggle('erd-related', old.classList.contains('erd-related'));
    entry.element.classList.toggle('erd-dim', old.classList.contains('erd-dim'));
    if (focused) {
      this.pointerActive = true; // focus must not change the selection
      entry.element.focus();
      this.pointerActive = false;
    }
  }

  _matches(entry) {
    const text = this.filter.value.trim().toLowerCase();
    return !text || `${entry.table.schema}.${entry.table.name}`.toLowerCase().includes(text);
  }

  _applyFilter() {
    const active = this.filter.value.trim() !== '';
    for (const entry of this.tables.values()) entry.element.classList.toggle('erd-dim', active && !this._matches(entry));
    for (const edge of this.edges) {
      const visible = !active || this._matches(this.tables.get(edge.from)) || this._matches(this.tables.get(edge.to));
      edge.group.classList.toggle('erd-dim', !visible);
    }
  }

  _focusFirstMatch() {
    const entry = [...this.tables.values()].find((e) => this._matches(e));
    if (!entry) return;
    this._center(entry);
    this._select(entry.key);
    entry.element.focus();
  }

  // ---- View: pan and zoom ------------------------------------------------

  _applyView() {
    const { scale, x, y } = this.view;
    this.viewport.setAttribute('transform', `translate(${round(x)} ${round(y)}) scale(${round(scale, 1000)})`);
    this.zoomLabel.textContent = `${Math.round(scale * 100)} %`;
  }

  fit() {
    const rect = this.canvas.getBoundingClientRect();
    if (!rect.width) return;
    this.view = fitTransform(bounds([...this.tables.values()]), rect);
    this._applyView();
  }

  zoomBy(factor, center = null) {
    const rect = this.canvas.getBoundingClientRect();
    const point = center ?? { x: rect.width / 2, y: rect.height / 2 };
    const scale = Math.min(3, Math.max(0.1, this.view.scale * factor));
    const ratio = scale / this.view.scale;
    this.view = { scale, x: point.x - (point.x - this.view.x) * ratio, y: point.y - (point.y - this.view.y) * ratio };
    this._applyView();
  }

  _center(entry) {
    const rect = this.canvas.getBoundingClientRect();
    const { scale } = this.view;
    this.view = { scale, x: rect.width / 2 - (entry.x + entry.width / 2) * scale, y: rect.height / 2 - (entry.y + entry.height / 2) * scale };
    this._applyView();
  }

  // ---- Input -------------------------------------------------------------

  _bindCanvas() {
    this.canvas.addEventListener('pointerdown', (event) => {
      if (event.button !== 0 || event.target.closest('.erd-table, .erd-edge-hit')) return;
      if (event.shiftKey) {
        this._frameSelect(event);
        return;
      }
      const start = { x: event.clientX, y: event.clientY, viewX: this.view.x, viewY: this.view.y };
      let moved = false;
      this.canvas.setPointerCapture(event.pointerId);
      this.canvas.classList.add('erd-panning');
      const move = (e) => {
        moved = moved || Math.abs(e.clientX - start.x) + Math.abs(e.clientY - start.y) > DRAG_THRESHOLD;
        this.view = { ...this.view, x: start.viewX + e.clientX - start.x, y: start.viewY + e.clientY - start.y };
        this._applyView();
      };
      const stop = () => {
        this.canvas.classList.remove('erd-panning');
        this.canvas.removeEventListener('pointermove', move);
        this.canvas.removeEventListener('pointerup', stop);
        if (!moved) this._select(null);
      };
      this.canvas.addEventListener('pointermove', move);
      this.canvas.addEventListener('pointerup', stop);
    });
    // Wheel scrolls, with Ctrl (pinch on touchpads) it zooms around the pointer
    this.canvas.addEventListener(
      'wheel',
      (event) => {
        event.preventDefault();
        if (event.ctrlKey || event.metaKey) {
          const rect = this.canvas.getBoundingClientRect();
          this.zoomBy(Math.exp(-event.deltaY / 300), { x: event.clientX - rect.left, y: event.clientY - rect.top });
        } else {
          this.view = { ...this.view, x: this.view.x - event.deltaX, y: this.view.y - event.deltaY };
          this._applyView();
        }
      },
      { passive: false },
    );
    this.canvas.addEventListener('contextmenu', (event) => {
      if (event.target.closest('.erd-table, .erd-edge-hit')) return;
      event.preventDefault();
      this._backgroundMenu(event);
    });
    this.canvas.addEventListener('keydown', (event) => {
      if (event.target !== this.canvas) return;
      if (event.key === '+' || event.key === '=') this.zoomBy(ZOOM_STEP);
      else if (event.key === '-') this.zoomBy(1 / ZOOM_STEP);
      else if (event.key === '0') this.fit();
      else if (event.key === 'Delete' && this.selection.size) this.deleteSelected();
      else if (event.key === 'Escape') this._select(null);
      else if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 'a') this._setSelection(this.tables.keys());
      else return;
      event.preventDefault();
    });
  }

  /** Shift-drag on the background: select the tables in the frame (with Ctrl/⌘ added to the selection). */
  _frameSelect(event) {
    const additive = event.ctrlKey || event.metaKey;
    const before = additive ? [...this.selection] : [];
    const start = this._diagramPoint(event.clientX, event.clientY);
    const frame = svg('rect', { class: 'erd-frame', x: start.x, y: start.y, width: 0, height: 0 });
    this.viewport.append(frame);
    this.canvas.setPointerCapture(event.pointerId);
    const update = (e) => {
      const point = this._diagramPoint(e.clientX, e.clientY);
      frame.setAttribute('x', String(Math.min(start.x, point.x)));
      frame.setAttribute('y', String(Math.min(start.y, point.y)));
      frame.setAttribute('width', String(Math.abs(point.x - start.x)));
      frame.setAttribute('height', String(Math.abs(point.y - start.y)));
      this._setSelection([...before, ...boxesInFrame(start, point, [...this.tables.values()])]);
    };
    const stop = () => {
      frame.remove();
      this.canvas.removeEventListener('pointermove', update);
      this.canvas.removeEventListener('pointerup', stop);
      this.canvas.removeEventListener('pointercancel', stop);
    };
    this.canvas.addEventListener('pointermove', update);
    this.canvas.addEventListener('pointerup', stop);
    this.canvas.addEventListener('pointercancel', stop);
  }

  _bindTable(group, entry) {
    group.addEventListener('pointerdown', (event) => {
      if (event.button !== 0) return;
      event.stopPropagation();
      this.pointerActive = true;
      const additive = event.ctrlKey || event.metaKey;
      // Dragging a table of a multiple selection moves all selected tables
      const moving = !additive && this.selection.has(entry.key) && this.selection.size > 1 ? this._selectedEntries() : [entry];
      const starts = moving.map((item) => ({ item, x: item.x, y: item.y }));
      const start = { x: event.clientX, y: event.clientY };
      let moved = false;
      group.setPointerCapture(event.pointerId);
      const move = (e) => {
        const dx = (e.clientX - start.x) / this.view.scale;
        const dy = (e.clientY - start.y) / this.view.scale;
        if (additive || (!moved && Math.abs(dx) + Math.abs(dy) <= DRAG_THRESHOLD)) return;
        if (!moved) for (const { item } of starts) item.element.classList.add('erd-dragging');
        moved = true;
        for (const { item, x, y } of starts) this._move(item, x + dx, y + dy);
      };
      const stop = () => {
        this.pointerActive = false;
        for (const { item } of starts) item.element.classList.remove('erd-dragging');
        group.removeEventListener('pointermove', move);
        group.removeEventListener('pointerup', stop);
        group.removeEventListener('pointercancel', stop);
        if (moved) this._scheduleSave();
        if (additive) this._toggleSelection(entry.key);
        else if (!moved || moving.length === 1) this._select(entry.key);
      };
      group.addEventListener('pointermove', move);
      group.addEventListener('pointerup', stop);
      group.addEventListener('pointercancel', stop);
    });
    group.addEventListener('dblclick', () => this._openData(entry));
    // Keyboard focus selects; a click decides on pointerup (Ctrl/⌘ toggles)
    group.addEventListener('focus', () => {
      if (!this.pointerActive && !this.selection.has(entry.key)) this._select(entry.key);
    });
    group.addEventListener('keydown', (event) => {
      const step = event.shiftKey ? KEY_STEP * 5 : KEY_STEP;
      const delta = { ArrowLeft: [-step, 0], ArrowRight: [step, 0], ArrowUp: [0, -step], ArrowDown: [0, step] }[event.key];
      if (delta) {
        const moving = this.selection.has(entry.key) ? this._selectedEntries() : [entry];
        for (const item of moving) this._move(item, item.x + delta[0], item.y + delta[1]);
        this._scheduleSave();
      } else if (event.key === 'Enter') {
        this._openData(entry);
      } else if (event.key === 'F2' && isEditable(entry.table)) {
        this._editTable(entry);
      } else if (event.key === 'Delete') {
        if (!this.selection.has(entry.key)) this._select(entry.key);
        this.deleteSelected();
      } else if (event.key === 'Escape') {
        this._select(null);
        this.canvas.focus();
      } else {
        return;
      }
      event.preventDefault();
    });
    group.addEventListener('contextmenu', (event) => {
      event.preventDefault();
      if (!this.selection.has(entry.key)) this._select(entry.key);
      showContextMenu(event.clientX, event.clientY, this._tableItems(entry));
    });
  }

  _tableItems(entry) {
    const { schema, name } = entry.table;
    const isCenter = this.context.table === name && this.context.schema === schema;
    const node = this._tableNode(entry);
    const rel = this._relation(entry);
    const done = () => this._changed();
    return [
      ...(hasAction('table-data') ? [{ label: t('Show data'), action: () => this._openData(entry) }] : []),
      ...(isCenter ? [] : [{ label: t('ERD around this table'), action: () => openErd({ ...this.context, schema, table: name }) }]),
      { label: t('Center'), action: () => this._center(entry) },
      ...(isEditable(entry.table) ?
        [
            '-',
            { label: t('Add column …'), action: () => addColumn({ rel, tree: getTree(), onDone: done }) },
            { label: t('Add constraint …'), action: () => addConstraint({ rel, tree: getTree(), onDone: done }) },
            '-',
            { label: t('Properties …'), action: () => this._editTable(entry) },
            { label: t('Rename …'), action: () => editTable({ node, tree: getTree(), renameOnly: true, onDone: (values) => this._renamed(entry, values) }) },
            { label: t('Copy …'), action: () => this._copyTable(entry) },
            {
              label: this.selection.size > 1 && this.selection.has(entry.key) ? tn('Delete table …', 'Delete {n} tables …', this.selection.size) : t('Delete …'),
              danger: true,
              action: () => this.deleteSelected(),
            },
          ] :
        []),
      '-',
      ...this._maintenanceItems(entry),
      '-',
      {
        label: entry.details ? t('Hide column details') : t('Show column details'),
        action: () => this._toggleTableDetails(entry),
      },
    ];
  }

  _rowMenu(event, entry, column) {
    event.preventDefault();
    event.stopPropagation();
    this._select(entry.key);
    if (!isEditable(entry.table)) {
      showContextMenu(event.clientX, event.clientY, this._tableItems(entry));
      return;
    }
    const rel = this._relation(entry);
    const node = { label: column.name, metadata: { relation: rel } };
    const done = () => this._changed();
    showContextMenu(event.clientX, event.clientY, [
      { label: t('Column “{name}” …', { name: column.name }), action: () => editColumn({ node, tree: getTree(), onDone: done }) },
      { label: t('Rename column …'), action: () => editColumn({ node, tree: getTree(), renameOnly: true, onDone: done }) },
      {
        label: t('Foreign key from “{name}” …', { name: column.name }),
        action: () => addConstraint({ rel, tree: getTree(), initial: { type: 'foreign_key', columns: column.name }, onDone: done }),
      },
      { label: t('Delete column …'), danger: true, action: () => dropColumn({ node, tree: getTree(), onDone: done }) },
      '-',
      ...this._tableItems(entry),
    ]);
  }

  _bindEdge(edge) {
    edge.hit.addEventListener('click', () => {
      this._select(null);
      edge.element.classList.add('erd-active');
    });
    edge.hit.addEventListener('contextmenu', (event) => {
      event.preventDefault();
      this._select(null);
      edge.element.classList.add('erd-active');
      const source = this.tables.get(edge.from);
      const node = { label: edge.fk.name, metadata: { relation: this._relation(source) } };
      const done = () => this._changed();
      showContextMenu(event.clientX, event.clientY, [
        ...(isEditable(source.table) ?
          [
              { label: t('Foreign key “{name}” …', { name: edge.fk.name }), action: () => editConstraint({ node, tree: getTree(), onDone: done }) },
              { label: t('Delete foreign key …'), danger: true, action: () => dropConstraint({ node, tree: getTree(), onDone: done }) },
              '-',
            ] :
          []),
        { label: t('Center “{name}”', { name: edge.fk.table }), action: () => this._center(source) },
        { label: t('Center “{name}”', { name: edge.fk.target_table }), action: () => this._center(this.tables.get(edge.to)) },
      ]);
    });
  }

  _backgroundMenu(event) {
    const point = this._diagramPoint(event.clientX, event.clientY);
    const schema = this.context.schema;
    const canCreate = schema && isEditable({ schema, external: false });
    showContextMenu(event.clientX, event.clientY, [
      ...(canCreate ?
        [
            {
              label: t('Create table here …'),
              action: () =>
                createTable({
                  m: { conn_id: this.context.connId, dbname: this.context.dbname, schema },
                  tree: getTree(),
                  onDone: (values) => this._changed({ [tableKey(schema, values.name)]: point }),
                }),
            },
            '-',
          ] :
        []),
      { label: t('Fit'), action: () => this.fit() },
      { label: t('Auto layout'), action: () => this.autoLayout() },
      { label: t('SQL script …'), action: () => this.scriptDialog() },
    ]);
  }

  // ---- Design: foreign keys by dragging, changes through the DDL dialogs -

  /** Point of the diagram (before pan and zoom) under client coordinates. */
  _diagramPoint(clientX, clientY) {
    const rect = this.canvas.getBoundingClientRect();
    return { x: Math.round((clientX - rect.left - this.view.x) / this.view.scale), y: Math.round((clientY - rect.top - this.view.y) / this.view.scale) };
  }

  _startConnect(event, entry, column) {
    if (event.button !== 0) return;
    event.preventDefault();
    event.stopPropagation();
    const handle = event.currentTarget;
    const start = { x: entry.x + entry.width, y: this._rowY(entry, column.name) };
    const line = svg('path', { class: 'erd-connecting' });
    this.viewport.append(line);
    handle.setPointerCapture(event.pointerId);
    this.canvas.classList.add('erd-connecting-mode');
    const targetAt = (e) => {
      const element = document.elementFromPoint(e.clientX, e.clientY);
      const row = element?.closest('.erd-row');
      const group = row?.closest('.erd-table');
      const target = [...this.tables.values()].find((other) => other.element === group);
      return target ? { target, column: row.getAttribute('data-column') } : null;
    };
    let hovered = null;
    const move = (e) => {
      const point = this._diagramPoint(e.clientX, e.clientY);
      line.setAttribute('d', `M ${start.x} ${start.y} L ${point.x} ${point.y}`);
      hovered?.classList.remove('erd-drop-target');
      const found = targetAt(e);
      hovered = found && !(found.target === entry && found.column === column.name) ? found.target.element.querySelector(`.erd-row[data-column="${CSS.escape(found.column)}"]`) : null;
      hovered?.classList.add('erd-drop-target');
    };
    const stop = (e) => {
      handle.removeEventListener('pointermove', move);
      handle.removeEventListener('pointerup', stop);
      handle.removeEventListener('pointercancel', cancel);
      hovered?.classList.remove('erd-drop-target');
      line.remove();
      this.canvas.classList.remove('erd-connecting-mode');
      const found = e ? targetAt(e) : null;
      if (found && !(found.target === entry && found.column === column.name)) this._addForeignKey(entry, column, found.target, found.column);
    };
    const cancel = () => stop(null);
    handle.addEventListener('pointermove', move);
    handle.addEventListener('pointerup', stop);
    handle.addEventListener('pointercancel', cancel);
  }

  /** Dialog for a foreign key from source.column to target.targetColumn, prefilled. */
  _addForeignKey(source, column, target, targetColumn) {
    const targetCol = target.table.columns.find((c) => c.name === targetColumn);
    const info = [
      [t('From'), `${source.table.schema}.${source.table.name} (${column.name}) ${column.type}`],
      [t('To'), `${target.table.schema}.${target.table.name} (${targetColumn}) ${targetCol?.type ?? ''}`],
    ];
    const different = typeDifferences([column.type], [targetCol?.type ?? column.type]);
    if (different.length) info.push([t('Note'), t('The types differ ({source} → {target}).', { source: different[0][0], target: different[0][1] })]);
    if (targetCol && !targetCol.primary_key && !targetCol.unique) {
      info.push([t('Note'), t('The referenced column needs a primary key or UNIQUE constraint.')]);
    }
    addConstraint({
      rel: this._relation(source),
      tree: getTree(),
      info,
      initial: {
        type: 'foreign_key',
        columns: column.name,
        ref_schema: target.table.schema === source.table.schema ? '' : target.table.schema,
        ref_table: target.table.name,
        ref_columns: targetColumn,
      },
      onDone: () => this._changed(),
    });
  }

  _tableNode(entry) {
    return { metadata: { conn_id: this.context.connId, dbname: this.context.dbname, schema: entry.table.schema, table: entry.table.name } };
  }

  /** Table description for the dialogs of structure.js. */
  _relation(entry) {
    const { connId, dbname } = this.context;
    return {
      conn_id: connId,
      dbname,
      schema: entry.table.schema,
      table: entry.table.name,
      nodeId: nodeId('conn', connId, 'db', dbname, 'rel', entry.table.schema, entry.table.name),
    };
  }

  /** After a rename or move: the table keeps its place and details. */
  _renamed(entry, values) {
    const key = tableKey(values.schema ?? entry.table.schema, values.name ?? entry.table.name);
    if (key !== entry.key && this.selection.has(entry.key)) this.selectAfterLoad = key;
    this._changed(key === entry.key ? {} : { [key]: { x: entry.x, y: entry.y, details: entry.details } });
  }

  // ---- Edit, copy, delete tables -------------------------------------------

  _editTable(entry) {
    this._select(entry.key);
    editTable({ node: this._tableNode(entry), tree: getTree(), onDone: (values) => this._renamed(entry, values) });
  }

  _copyTable(entry) {
    this._select(entry.key);
    const { schema, name } = entry.table;
    const names = [...this.tables.values()].filter((other) => other.table.schema === schema).map((other) => other.table.name);
    copyTable({
      node: this._tableNode(entry),
      tree: getTree(),
      name: copyName(name, names),
      onDone: (values) => {
        // The copy appears next to the source, selected
        const key = tableKey(values.schema, values.name);
        this.selectAfterLoad = key;
        this._changed({ [key]: { x: entry.x + COPY_OFFSET, y: entry.y + COPY_OFFSET, details: entry.details } });
      },
    });
  }

  /** VACUUM … and ANALYZE … for the selected tables (or this one if it is not selected). */
  _maintenanceItems(entry) {
    const entries = this.selection.has(entry.key) ? this._selectedEntries() : [entry];
    const tables = entries.map((one) => [one.table.schema, one.table.name]);
    const label = tables.length === 1 ? t('Table {name}', { name: `${tables[0][0]}.${tables[0][1]}` }) : tn('{n} table', '{n} tables', tables.length);
    return maintenanceItems({ connId: this.context.connId, dbname: this.context.dbname }, { tables }, label);
  }

  /** The one selected table that can be changed, or null. */
  _singleEditable() {
    const entries = this._selectedEntries();
    return entries.length === 1 && isEditable(entries[0].table) ? entries[0] : null;
  }

  editSelected() {
    const entry = this._singleEditable();
    if (entry) this._editTable(entry);
  }

  copySelected() {
    const entry = this._singleEditable();
    if (entry) this._copyTable(entry);
  }

  /**
   * Confirm and drop the selected tables (read-only ones are left out): the
   * dialog names them and counts the relationships of the diagram they take
   * along; foreign keys and views outside the diagram are looked up.
   */
  deleteSelected() {
    const selected = this._selectedEntries();
    const entries = selected.filter((entry) => isEditable(entry.table));
    if (!entries.length) return;
    const keys = entries.map((entry) => entry.key);
    const impact = deletionImpact(keys, this.edges);
    const notes = [];
    if (selected.length > entries.length) {
      notes.push(tn('{n} read-only table of the selection stays.', '{n} read-only tables of the selection stay.', selected.length - entries.length));
    }
    if (impact.links) {
      notes.push(
        [
          tn('{n} link of the diagram is affected:', '{n} links of the diagram are affected:', impact.links),
          [
            impact.inside ? tn('{n} between the deleted tables', '{n} between the deleted tables', impact.inside) : null,
            impact.outgoing ? tn('{n} from them to remaining tables', '{n} from them to remaining tables', impact.outgoing) : null,
            impact.incoming ? tn('{n} from remaining tables to them', '{n} from remaining tables to them', impact.incoming) : null,
          ]
            .filter(Boolean)
            .join(', '),
        ].join(' '),
      );
    } else {
      notes.push(t('No link of the diagram is affected.'));
    }
    const { connId, dbname } = this.context;
    const ddl = ddlPath({ connId, dbname }, 'table');
    const tables = entries.map((entry) => ({ schema: entry.table.schema, name: entry.table.name }));
    // Referenced from other tables: the remaining ones of the diagram, others outside it
    const inDiagram = this.edges.filter((edge) => edge.from !== edge.to && keys.includes(edge.to)).length;
    const warning = Promise.all(tables.map((table) => api.get(ddl, { query: table, toast: false }))).then((all) => {
      const views = [...new Set(all.flatMap((props) => props.dependent_views))];
      const hiddenViews = all.reduce((sum, props) => sum + props.hidden.dependent_views, 0);
      const outside = all.reduce((sum, props) => sum + props.referencing_foreign_keys.length + props.hidden.referencing_foreign_keys, 0) - inDiagram;
      const parts = [];
      if (impact.incoming) {
        parts.push(tn(
          '{n} foreign key of a remaining table references them: without CASCADE the tables cannot be deleted, with CASCADE it is dropped.',
          '{n} foreign keys of remaining tables reference them: without CASCADE the tables cannot be deleted, with CASCADE they are dropped.',
          impact.incoming,
        ));
      }
      if (outside > 0) parts.push(tn('{n} further foreign key of a table outside the diagram (dropped with CASCADE).', '{n} further foreign keys of tables outside the diagram (dropped with CASCADE).', outside));
      if (views.length || hiddenViews) parts.push(t('Dependent views (dropped with CASCADE): {views}', { views: nameList(views, hiddenViews) }));
      return parts.join('\n') || null;
    });
    dropTables({ m: { conn_id: connId, dbname }, tables, notes, warning, onDone: () => this._changed() });
  }

  // ---- SQL script ------------------------------------------------------------

  /** Choose the scope and options of the SQL script, then open it in the query tool or download it. */
  // ---- Suggested foreign keys (AI assistant) ------------------------------

  /**
   * What the assistant looks at: the selected tables, else the tables of a
   * table's diagram, else the schema or the whole database (external tables
   * of other schemas are left out).
   */
  _suggestionScope() {
    const own = (entries) => entries.filter((entry) => !entry.table.external).map((entry) => [entry.table.schema, entry.table.name]);
    const selected = own(this._selectedEntries());
    if (selected.length) return { payload: { tables: selected }, label: tn('{n} selected table', '{n} selected tables', selected.length) };
    if (this.context.table) {
      const shown = own([...this.tables.values()]);
      return { payload: { tables: shown }, label: tn('{n} table', '{n} tables', shown.length) };
    }
    if (this.context.schema) return { payload: { schema: this.context.schema }, label: t('Schema {name}', { name: this.context.schema }) };
    return { payload: {}, label: t('Whole database') };
  }

  /** Ask the assistant for missing foreign keys and show the checked suggestions. */
  async suggestRelations() {
    if (!this.tables.size) return;
    this.suggesting?.abort();
    const running = new AbortController();
    this.suggesting = running;
    const scope = this._suggestionScope();
    this.suggestions = null;
    this.chosen.clear();
    this._drawSuggestions();
    const status = h('p', { class: 'ai-sql-status running', role: 'status', text: t('The assistant is thinking …') });
    this._suggestionFrame(
      h('p', { class: 'muted', text: scope.label }),
      status,
      h('div', { class: 'ai-sql-actions' }, h('button', { class: 'btn btn-small', type: 'button', text: t('Cancel'), on: { click: () => running.abort() } })),
    );
    try {
      const result = await askAssistant(this.context, 'relations', { ...scope.payload, check_data: true }, { signal: running.signal });
      if (this.suggesting !== running) return;
      this.suggestions = result.relations ?? [];
      this.suggestions.forEach((suggestion, index) => suggestion.valid && this.chosen.add(index));
      this._showSuggestions(scope, result);
    } catch (err) {
      if (this.suggesting !== running) return;
      if (err.name === 'AbortError') {
        this._closeSuggestions();
        return;
      }
      status.className = 'ai-sql-status muted';
      status.textContent = '';
      showToast(errorMessage(err), { type: 'error', detail: err.detail });
      this._closeSuggestions();
    } finally {
      if (this.suggesting === running) this.suggesting = null;
    }
  }

  /** Panel with a header (close button) and the given content. */
  _suggestionFrame(...content) {
    this.suggestionPanel.replaceChildren(
      h(
        'header',
        { class: 'erd-suggestions-header' },
        icon('assistant'),
        h('strong', { text: t('Suggested foreign keys') }),
        h('span', { class: 'spacer' }),
        h('button', { class: 'btn btn-ghost btn-icon', type: 'button', title: t('Close'), 'aria-label': t('Close'), text: '×', on: { click: () => this._closeSuggestions() } }),
      ),
      ...content,
    );
    this.suggestionPanel.hidden = false;
  }

  _closeSuggestions() {
    this.suggesting?.abort();
    this.suggestions = null;
    this.chosen.clear();
    this.suggestionPanel.hidden = true;
    this.suggestionPanel.replaceChildren();
    this._drawSuggestions();
  }

  _showSuggestions(scope, result) {
    const valid = this.suggestions.filter((suggestion) => suggestion.valid);
    const rejected = this.suggestions.filter((suggestion) => !suggestion.valid);
    const notValid = h('input', { type: 'checkbox' });
    const create = h('button', { class: 'btn btn-primary btn-small', type: 'button', text: t('Create selected …'), on: { click: () => this._applySuggestions(notValid.checked) } });
    const update = () => {
      create.disabled = !this.chosen.size;
      this._drawSuggestions();
    };
    const item = (suggestion, index) => {
      const box = h('input', {
        type: 'checkbox',
        checked: this.chosen.has(index),
        disabled: !suggestion.valid,
        on: {
          change: (event) => {
            if (event.target.checked) this.chosen.add(index);
            else this.chosen.delete(index);
            update();
          },
        },
      });
      const notes = [];
      if (suggestion.violations > 0 || suggestion.violations_more) {
        notes.push(
          tn(
            '{n} existing row would violate it – created as NOT VALID.',
            '{n} existing rows would violate it – created as NOT VALID.',
            suggestion.violations,
            { n: `${formatNumber(suggestion.violations)}${suggestion.violations_more ? '+' : ''}` },
          ),
        );
      }
      if (suggestion.check_error) notes.push(t('Existing rows not checked: {message}', { message: suggestion.check_error }));
      return h(
        'li',
        {
          class: `erd-suggestion${suggestion.valid ? '' : ' is-rejected'}`,
          on: { mouseenter: () => this._highlightSuggestion(index, true), mouseleave: () => this._highlightSuggestion(index, false) },
        },
        h('label', { class: 'checkbox' }, box, h('span', { class: 'mono', text: suggestionLabel(suggestion) })),
        suggestion.reason ? h('p', { class: 'erd-suggestion-reason', text: suggestion.reason }) : null,
        suggestion.valid ? null : h('p', { class: 'erd-suggestion-problem', text: t('Rejected: {reason}', { reason: problemText(suggestion) }) }),
        ...notes.map((note) => h('p', { class: 'erd-suggestion-note', text: note })),
      );
    };
    const list = (suggestions) => h('ul', { class: 'erd-suggestion-list' }, suggestions.map((suggestion) => item(suggestion, this.suggestions.indexOf(suggestion))));
    this._suggestionFrame(
      h('p', { class: 'muted', text: [scope.label, result.model].filter(Boolean).join(' · ') }),
      valid.length ? list(valid) : h('p', { class: 'muted', text: t('The assistant suggests no foreign keys that pass the checks.') }),
      rejected.length ?
        h('details', { class: 'erd-suggestion-rejected' }, h('summary', { text: tn('{n} rejected suggestion', '{n} rejected suggestions', rejected.length) }), list(rejected)) :
        null,
      valid.length ?
        h('label', { class: 'checkbox' }, notValid, h('span', { text: t('NOT VALID for all (existing rows are not checked)') })) :
        null,
      valid.length ? h('div', { class: 'ai-sql-actions' }, create, h('button', { class: 'btn btn-small', type: 'button', text: t('Ask again'), on: { click: () => this.suggestRelations() } })) : null,
    );
    update();
  }

  /** Dashed lines of the chosen suggestions. */
  _drawSuggestions() {
    for (const line of this.suggestionLines) line.element.remove();
    this.suggestionLines = suggestionEdges(this.suggestions, this.tables, this.chosen).map((line) => ({
      ...line,
      element: svg('path', { class: 'erd-edge erd-edge-suggested' }, svg('title', {}, suggestionLabel(line.fk))),
    }));
    for (const line of this.suggestionLines) this.edgeLayer.append(line.element);
    this._drawEdges();
  }

  _highlightSuggestion(index, active) {
    for (const line of this.suggestionLines) if (line.index === index) line.element.classList.toggle('erd-active', active);
  }

  /** Preview the statements of the chosen suggestions, then create them in one transaction. */
  async _applySuggestions(notValid) {
    const chosen = [...this.chosen].sort((a, b) => a - b).map((index) => this.suggestions[index]);
    if (!chosen.length) return;
    const url = ddlPath(this.context, 'constraint');
    const values = chosen.map((suggestion) => constraintValues(suggestion, { notValid }));
    let preview;
    try {
      preview = await api.post(url, { values, preview: true }, { toast: false });
    } catch (err) {
      showToast(err.message, { type: 'error', detail: err.detail });
      return;
    }
    const status = statusBox();
    openDialog({
      title: tn('Create {n} foreign key?', 'Create {n} foreign keys?', chosen.length),
      className: 'dialog-erd-suggestions',
      body: h(
        'div',
        { class: 'form-grid' },
        h('p', { text: t('The statements run in one transaction: all or none.') }),
        h('pre', { class: 'ddl-preview-sql mono', text: `${preview.sql.join(';\n')};` }),
        status.element,
      ),
      buttons: [
        { label: t('Cancel') },
        {
          label: tn('Create {n} foreign key', 'Create {n} foreign keys', chosen.length),
          variant: 'primary',
          action: async (close) => {
            try {
              await api.post(url, { values }, { toast: false });
            } catch (err) {
              const statement = err.statement ? t('Statement {number}', { number: err.statement }) : null;
              status.show('error', err.message, [err.detail, err.hint, statement].filter(Boolean).join('\n'));
              return;
            }
            close();
            showToast(tn('{n} foreign key created', '{n} foreign keys created', chosen.length), { type: 'success' });
            this._closeSuggestions();
            this._changed();
          },
        },
      ],
    });
  }

  scriptDialog() {
    const count = this.selection.size;
    const radio = (value, label, checked, disabled = false) =>
      h('label', { class: 'checkbox' }, h('input', { type: 'radio', name: 'scope', value, checked, disabled }), h('span', { text: label }));
    const checkbox = (name, label, checked) => h('label', { class: 'checkbox' }, h('input', { type: 'checkbox', name, checked }), h('span', { text: label }));
    const status = statusBox();
    const body = h(
      'div',
      { class: 'form-grid ddl-form' },
      h(
        'fieldset',
        { class: 'erd-script-scope' },
        h('legend', { text: t('Tables') }),
        radio('all', t('All tables of the diagram'), !count),
        radio('selection', tn('The selected table', 'The {n} selected tables', count || 1), count > 0, !count),
      ),
      checkbox('drop', t('Drop existing tables first (DROP TABLE IF EXISTS … CASCADE)'), false),
      checkbox('indexes', t('Indexes'), true),
      checkbox('comments', t('Comments'), true),
      status.element,
    );
    const fetchScript = async () => {
      const value = (name) => body.querySelector(`input[name="${name}"]`).checked;
      const selection = body.querySelector('input[name="scope"][value="selection"]').checked;
      const query = {
        schema: this.context.schema ?? undefined,
        table: this.context.table ?? undefined,
        tables: selection ? JSON.stringify(this._selectedEntries().map((entry) => [entry.table.schema, entry.table.name])) : undefined,
        drop: value('drop') ? '1' : undefined,
        indexes: value('indexes') ? undefined : '0',
        comments: value('comments') ? undefined : '0',
      };
      status.hide();
      try {
        return await api.get(`${this.base}/script`, { query, toast: false });
      } catch (err) {
        status.show('error', t('The SQL script could not be created'), err.message);
        return null;
      }
    };
    const run = (handle) => async (close) => {
      const script = await fetchScript();
      if (!script) return;
      close();
      handle(script.sql);
    };
    const download = run((sql) => saveBlob(new Blob([sql], { type: 'application/sql;charset=utf-8' }), `${this._fileName()}.sql`));
    const queryTool = hasAction('query-tool') ?
      run((sql) => runAction('query-tool', { connId: this.context.connId, dbname: this.context.dbname, sql })) :
      null;
    openDialog({
      title: t('SQL script'),
      body,
      form: true,
      className: 'dialog-ddl',
      buttons: [
        { label: t('Cancel') },
        queryTool ? { label: t('Download .sql'), action: download } : null,
        { label: queryTool ? t('Open in query tool') : t('Download .sql'), variant: 'primary', type: 'submit', action: queryTool ?? download },
      ].filter(Boolean),
    });
  }

  /** Base name of downloads: database and scope. */
  _fileName() {
    const { dbname, schema, table } = this.context;
    return `${dbname}-${table ? `${schema}.${table}` : schema ?? 'database'}`;
  }

  /** Reload the diagram after a change (positions are kept) and the tree's schema nodes that are loaded. */
  _changed(positions = {}) {
    for (const [key, position] of Object.entries(positions)) this.pending.set(key, position);
    this.layoutChanged = true;
    this.load();
    const tree = getTree();
    if (!tree) return;
    const { connId, dbname } = this.context;
    const schemas = new Set([...this.tables.values()].filter((entry) => isEditable(entry.table)).map((entry) => entry.table.schema));
    if (this.context.schema) schemas.add(this.context.schema);
    for (const schema of schemas) {
      const id = nodeId('conn', connId, 'db', dbname, 'schema', schema);
      if (tree.get(id)) tree.refresh(id);
    }
  }

  _openData(entry) {
    if (!hasAction('table-data')) return;
    const { schema, name, kind } = entry.table;
    runAction('table-data', { connId: this.context.connId, dbname: this.context.dbname, schema, table: name, kind });
  }

  // ---- Layout persistence ------------------------------------------------

  _positions() {
    return [...this.tables.values()].map((entry) => ({ schema: entry.table.schema, name: entry.table.name, x: entry.x, y: entry.y, details: entry.details }));
  }

  _scheduleSave() {
    clearTimeout(this.saveTimer);
    this.saveTimer = setTimeout(() => this._save(), SAVE_DELAY_MS);
  }

  async _save() {
    clearTimeout(this.saveTimer);
    this.saveTimer = null;
    try {
      await api.put(`${this.base}/layout`, { scope: this.scope, details: this.details, positions: this._positions() }, { toast: false });
    } catch (err) {
      showToast(t('Layout could not be saved'), { type: 'error', detail: err.message });
    }
  }

  async autoLayout() {
    clearTimeout(this.saveTimer);
    this.saveTimer = null;
    const entries = [...this.tables.values()];
    const positions = layoutTables(
      entries.map((entry) => ({ id: entry.key, width: entry.width, height: entry.height })),
      this.edges.map(({ from, to }) => ({ from, to })),
    );
    for (const entry of entries) this._move(entry, positions.get(entry.key).x, positions.get(entry.key).y);
    this.fit();
    try {
      await api.delete(`${this.base}/layout`, { query: { scope: this.scope }, toast: false });
    } catch {
      // the saved layout stays; the next move overwrites it
      return;
    }
    // The choice of column details stays
    if (!this.details || [...this.tables.values()].some((entry) => !entry.details)) this._save();
  }

  // ---- Download ----------------------------------------------------------

  /** Standalone SVG text with the computed colours and fonts inlined. */
  _standaloneSvg() {
    const margin = 20;
    const tables = bounds([...this.tables.values()]);
    // The legend is drawn in the canvas for a moment: its styles are computed there
    const legend = this._exportLegend(tables, margin);
    const box = legend ? { ...tables, height: tables.height + margin + legend.height } : tables;
    if (legend) this.canvas.append(legend.element);
    delete this.canvas.dataset.highlight;
    const clone = this.canvas.cloneNode(true);
    const originals = [this.canvas, ...this.canvas.querySelectorAll('*')];
    const copies = [clone, ...clone.querySelectorAll('*')];
    const interactive = [];
    originals.forEach((original, index) => {
      if (original.matches?.('.erd-handle, .erd-edge-hit, .erd-icon')) interactive.push(copies[index]);
      const style = getComputedStyle(original);
      for (const name of EXPORT_STYLES) copies[index].setAttribute(name, style.getPropertyValue(name));
      copies[index].removeAttribute('class');
      copies[index].removeAttribute('tabindex');
      copies[index].removeAttribute('data-column');
    });
    legend?.element.remove();
    for (const element of interactive) element.remove();
    clone.setAttribute('xmlns', SVG_NS);
    clone.setAttribute('width', String(Math.ceil(box.width + 2 * margin)));
    clone.setAttribute('height', String(Math.ceil(box.height + 2 * margin)));
    clone.setAttribute('viewBox', `${box.x - margin} ${box.y - margin} ${box.width + 2 * margin} ${box.height + 2 * margin}`);
    clone.querySelector('g').setAttribute('transform', '');
    const background = svg('rect', {
      x: box.x - margin,
      y: box.y - margin,
      width: box.width + 2 * margin,
      height: box.height + 2 * margin,
      fill: getComputedStyle(this.canvas).backgroundColor,
    });
    clone.insertBefore(background, clone.querySelector('g'));
    return { text: new XMLSerializer().serializeToString(clone), width: box.width + 2 * margin, height: box.height + 2 * margin };
  }

  async download(format) {
    if (!this.tables.size) return;
    // Without the selection highlight
    const selected = [...this.selection];
    this._setSelection([]);
    const { text, width, height } = this._standaloneSvg();
    this._setSelection(selected);
    const name = this._fileName();
    if (format === 'svg') {
      saveBlob(new Blob([text], { type: 'image/svg+xml' }), `${name}.svg`);
      return;
    }
    const image = new Image();
    image.src = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(text)}`;
    try {
      await image.decode();
      const ratio = Math.min(2, 16000 / Math.max(width, height));
      const canvas = document.createElement('canvas');
      canvas.width = Math.ceil(width * ratio);
      canvas.height = Math.ceil(height * ratio);
      const context = canvas.getContext('2d');
      context.scale(ratio, ratio);
      context.drawImage(image, 0, 0, width, height);
      const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/png'));
      if (!blob) throw new Error(t('The image is too large'));
      saveBlob(blob, `${name}.png`);
    } catch (err) {
      showToast(t('PNG could not be created'), { type: 'error', detail: err.message });
    }
  }
}

function saveBlob(blob, filename) {
  const url = URL.createObjectURL(blob);
  const link = h('a', { href: url, download: filename, hidden: true });
  document.body.append(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

const round = (value, factor = 10) => Math.round(value * factor) / factor;

/** Name shown in the box: schema-qualified unless it is the diagram's schema. */
function tableTitle(table, schema) {
  return table.schema === schema ? table.name : `${table.schema}.${table.name}`;
}

/** Type and default of a column as shown with the details. */
function typeLabel(column) {
  const hasDefault = column.default !== null && column.default !== undefined;
  return hasDefault ? `${column.type} = ${ellipsize(column.default, MAX_DEFAULT)}` : column.type;
}

function keyLabel(column) {
  return [column.primary_key ? 'PK' : null, column.foreign_key ? 'FK' : null].filter(Boolean).join(' ');
}

function columnTitle(column) {
  return [
    `${column.name} ${column.type}${column.not_null ? ' NOT NULL' : ''}`,
    column.default !== null && column.default !== undefined ? t('Default: {value}', { value: column.default }) : null,
    column.primary_key ? t('Primary key') : null,
    column.foreign_key ? t('Foreign key') : null,
    column.comment,
  ]
    .filter(Boolean)
    .join('\n');
}

/** Why the backend rejected a suggestion (Service::AI::Relations), in the UI language. */
function problemText(suggestion) {
  const detail = suggestion.problem_detail ?? '';
  const texts = {
    syntax: () => t('the statement was not understood'),
    not_foreign_key: () => t('not a foreign key'),
    table_not_found: () => t('table {name} not found', { name: detail }),
    table_ambiguous: () => t('table {name} exists in several schemas', { name: detail }),
    target_not_found: () => t('referenced table {name} not found', { name: detail }),
    target_ambiguous: () => t('referenced table {name} exists in several schemas', { name: detail }),
    column_not_found: () => t('column {name} not found', { name: detail }),
    target_column_not_found: () => t('referenced column {name} not found', { name: detail }),
    column_count: () => t('different number of columns ({counts})', { counts: detail }),
    no_primary_key: () => t('{name} has no primary key', { name: detail }),
    target_not_unique: () => t('no primary key or UNIQUE constraint on {columns}', { columns: detail }),
    type_mismatch: () => t('incompatible types ({types})', { types: detail }),
    exists: () => t('the foreign key exists already ({name})', { name: detail }),
    duplicate: () => t('suggested twice'),
  };
  return texts[suggestion.problem]?.() ?? suggestion.problem;
}

function edgeTitle(fk) {
  const kinds = { one_one: () => t('One to one'), one_many: () => t('One to many'), many_many: () => t('Many to many (key of a junction table)') };
  return [
    `${fk.name}: ${fk.schema}.${fk.table} (${fk.columns.join(', ')}) → ${fk.target_schema}.${fk.target_table} (${fk.target_columns.join(', ')})`,
    kinds[relationKind(fk)](),
    fk.optional ? t('Optional (key columns may be NULL)') : null,
    `ON UPDATE ${fk.on_update} · ON DELETE ${fk.on_delete}`,
  ]
    .filter(Boolean)
    .join('\n');
}

/** Kinds of the legend a foreign key shows: its line kind, plus optional. */
function relationKinds(fk) {
  return [relationKind(fk), ...(fk.optional ? ['optional'] : [])];
}

function legendText(kind) {
  return {
    one_one: () => t('1:1 – one to one'),
    one_many: () => t('1:n – one to many'),
    many_many: () => t('n:m – many to many (over a junction table)'),
    optional: () => t('0..1 – optional (key columns may be NULL)'),
  }[kind]();
}

/** Sample line of a legend entry: dashed for n:m, with the 0..1 badge for optional. */
function legendSwatch(kind) {
  return svg(
    'svg',
    { class: 'erd-legend-swatch', width: 40, height: 16, viewBox: '0 0 40 16', 'aria-hidden': 'true' },
    svg('path', { class: 'erd-edge', d: 'M 0 8 H 40' }),
    kind === 'optional' ? badge(cardinalityLabel('zero_one'), { class: 'erd-badge', transform: 'translate(20 8)' }) : null,
  );
}

const JUNCTION_LABEL = 'n:m';

const badgeWidth = (text) => text.length * BADGE_CHAR + 8;

/** Badge of a line end: along the line from the box edge, above the line. */
function placeBadge(element, point, dir) {
  element.setAttribute('transform', `translate(${round(point.x + dir * BADGE_OFFSET)} ${round(point.y - BADGE_RISE)})`);
}

/** Pill with a short text (cardinality), centred on its origin. */
function badge(text, attrs = { class: 'erd-badge' }) {
  const width = badgeWidth(text);
  return svg(
    'g',
    attrs,
    svg('rect', { x: -width / 2, y: -BADGE_HEIGHT / 2, width, height: BADGE_HEIGHT, rx: BADGE_HEIGHT / 2 }),
    svg('text', { x: 0, y: 0.5, 'text-anchor': 'middle', 'dominant-baseline': 'middle' }, text),
  );
}

/**
 * Line end markers in crow's foot notation for each kind of line (coloured
 * like it), drawn towards +x with the box edge at x = 24; orient
 * auto-start-reverse turns them for the line start.
 */
function markers() {
  const marker = (kind, end, ...shapes) =>
    svg(
      'marker',
      {
        id: `erd-${kind}-${end}`,
        class: `erd-marker erd-marker--${kind}`,
        viewBox: '0 0 24 16',
        refX: 24,
        refY: 8,
        markerWidth: 24,
        markerHeight: 16,
        markerUnits: 'userSpaceOnUse',
        orient: 'auto-start-reverse',
      },
      ...shapes,
    );
  const bar = (x) => svg('path', { d: `M ${x} 2 V 14` });
  const circle = (x) => svg('circle', { class: 'erd-marker-circle', cx: x, cy: 8, r: 3.5 });
  return ['one_one', 'one_many', 'many_many'].flatMap((kind) => [
    marker(kind, 'one', bar(14), bar(18)),
    marker(kind, 'zero_one', circle(8), bar(17)),
    marker(kind, 'zero_many', circle(6), svg('path', { d: 'M 13 8 L 24 2 M 13 8 L 24 8 M 13 8 L 24 14' })),
  ]);
}

registerAction('erd', openErd);

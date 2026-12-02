// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Lazy-loading object tree (WAI-ARIA tree pattern).
//
// Nodes come from the API as {id, label, type, has_children, metadata}.
// Behaviour per node type is registered by feature modules:
//
//   registerNodeType('server', {
//     children: (node) => Promise<node[]>,   // lazy children
//     menu:     (node, tree) => items[],      // context menu
//     activate: (node, tree) => void,         // double click / Enter
//   });

import { showContextMenu } from './contextmenu.js';
import { h } from './dom.js';
import { t } from './i18n.js';

const nodeTypes = new Map();

/** Server profile and database of a node, for the permissions of its menu (auth.js can()). */
function permissionScope(node) {
  const m = node.metadata ?? {};
  const context = m.context ?? {};
  return {
    connId: m.conn_id ?? m.connection?.id ?? context.conn?.id ?? context.database?.conn_id,
    dbname: m.dbname ?? context.database?.dbname,
  };
}

export function registerNodeType(type, behaviour) {
  nodeTypes.set(type, { ...nodeTypes.get(type), ...behaviour });
}

export function hasChildLoader(type) {
  return typeof nodeTypes.get(type)?.children === 'function';
}

export class TreeView extends EventTarget {
  /**
   * @param {HTMLElement} container  element with role="tree"
   * @param {{loadRoots: () => Promise<object[]>, emptyText?: string}} options
   */
  constructor(container, { loadRoots, emptyText = t('No entries.') }) {
    super();
    this.container = container;
    this.loadRoots = loadRoots;
    this.emptyText = emptyText;
    this.items = new Map(); // node id -> {node, li, row, group, level, parent, loaded}
    this.selectedId = null;

    container.addEventListener('keydown', (event) => this._onKeydown(event));
  }

  /** (Re)load the root nodes. */
  async reload() {
    this.items.clear();
    this.selectedId = null;
    this.container.replaceChildren(h('p', { class: 'tree-status', text: t('Loading …') }));
    try {
      const nodes = await this.loadRoots();
      this.container.replaceChildren();
      this._renderNodes(this.container, nodes, 1, null);
      if (!nodes.length) this.container.append(h('p', { class: 'empty', text: this.emptyText }));
      this._ensureFocusable();
    } catch (err) {
      this.container.replaceChildren(h('p', { class: 'tree-status tree-error', text: t('Error: {message}', { message: err.message }) }));
    }
  }

  /** Clear the tree (e.g. on logout). */
  clear() {
    this.items.clear();
    this.selectedId = null;
    this.container.replaceChildren();
  }

  get(id) {
    return this.items.get(id)?.node ?? null;
  }

  get selected() {
    return this.get(this.selectedId);
  }

  /** Reload the children of a node (collapsed nodes are just reset). */
  async refresh(id) {
    const item = this.items.get(id);
    if (!item) return this.reload();
    this._removeDescendants(item);
    item.loaded = false;
    item.group?.replaceChildren();
    if (item.li.getAttribute('aria-expanded') === 'true') {
      item.li.setAttribute('aria-expanded', 'false');
      await this.expand(id);
    }
  }

  /** Update label/metadata of a node in place. */
  updateNode(id, changes) {
    const item = this.items.get(id);
    if (!item) return;
    Object.assign(item.node, changes);
    item.row.querySelector('.tree-label').textContent = item.node.label;
    item.row.title = item.node.metadata?.title ?? item.node.label;
  }

  select(id, { focus = false } = {}) {
    const previous = this.items.get(this.selectedId);
    if (previous) {
      previous.li.setAttribute('aria-selected', 'false');
      previous.li.tabIndex = -1;
    }
    const item = this.items.get(id);
    if (!item) return;
    item.li.setAttribute('aria-selected', 'true');
    item.li.tabIndex = 0;
    this.selectedId = id;
    if (focus) item.li.focus();
    item.row.scrollIntoView({ block: 'nearest' });
    this.dispatchEvent(new CustomEvent('select', { detail: item.node }));
  }

  async expand(id) {
    const item = this.items.get(id);
    if (!item?.node.has_children || item.li.getAttribute('aria-expanded') === 'true') return;
    item.li.setAttribute('aria-expanded', 'true');
    if (item.loaded) return;

    const loader = nodeTypes.get(item.node.type)?.children;
    item.group.replaceChildren(h('li', { class: 'tree-status', role: 'none', text: t('Loading …') }));
    try {
      const children = loader ? await loader(item.node, this) : [];
      item.group.replaceChildren();
      this._renderNodes(item.group, children, item.level + 1, id);
      if (!children.length) item.group.append(h('li', { class: 'tree-status', role: 'none', text: t('Empty') }));
      item.loaded = true;
    } catch (err) {
      item.group.replaceChildren(
        h('li', { class: 'tree-status tree-error', role: 'none', text: t('Error: {message}', { message: err.message }), title: err.detail ?? '' }),
      );
    }
  }

  collapse(id) {
    this.items.get(id)?.li.setAttribute('aria-expanded', 'false');
  }

  toggle(id) {
    const item = this.items.get(id);
    if (item?.li.getAttribute('aria-expanded') === 'true') this.collapse(id);
    else this.expand(id);
  }

  activate(id) {
    const node = this.get(id);
    if (!node) return;
    const handler = nodeTypes.get(node.type)?.activate;
    if (handler) handler(node, this);
    else if (node.has_children) this.toggle(id);
  }

  openMenu(id, x, y) {
    const node = this.get(id);
    const items = node && nodeTypes.get(node.type)?.menu?.(node, this);
    if (items?.length) showContextMenu(x, y, items, permissionScope(node));
  }

  _renderNodes(parentEl, nodes, level, parentId) {
    for (const node of nodes) {
      if (this.items.has(node.id)) continue;
      const li = h('li', {
        class: `tree-node tree-type-${node.type} ${node.className ?? ''}`.trim(),
        role: 'treeitem',
        'aria-level': String(level),
        'aria-selected': 'false',
        tabindex: '-1',
        dataset: { id: node.id },
      });
      if (node.has_children) li.setAttribute('aria-expanded', 'false');

      const row = h(
        'div',
        { class: 'tree-row', title: node.metadata?.title ?? node.label },
        h('span', { class: 'tree-toggle', 'aria-hidden': 'true' }),
        h('span', { class: 'tree-icon', 'aria-hidden': 'true' }),
        h('span', { class: 'tree-label', text: node.label }),
        node.metadata?.badge ? h('span', { class: 'tree-badge', text: node.metadata.badge }) : null,
      );
      row.style.paddingInlineStart = `${(level - 1) * 16 + 4}px`;

      row.addEventListener('click', (event) => {
        this.select(node.id, { focus: true });
        if (event.target.classList.contains('tree-toggle')) this.toggle(node.id);
      });
      row.addEventListener('dblclick', () => this.activate(node.id));
      row.addEventListener('contextmenu', (event) => {
        event.preventDefault();
        this.select(node.id, { focus: true });
        this.openMenu(node.id, event.clientX, event.clientY);
      });

      li.append(row);
      const group = node.has_children ? h('ul', { class: 'tree-group', role: 'group' }) : null;
      if (group) li.append(group);

      const container = parentEl.tagName === 'UL' ? parentEl : this._rootList(parentEl);
      container.append(li);
      this.items.set(node.id, { node, li, row, group, level, parent: parentId, loaded: false });
    }
  }

  _rootList(container) {
    let list = container.querySelector(':scope > ul.tree-root');
    if (!list) {
      list = h('ul', { class: 'tree-root', role: 'none' });
      container.append(list);
    }
    return list;
  }

  _removeDescendants(item) {
    for (const [id, other] of [...this.items]) {
      if (id !== item.node.id && item.li.contains(other.li)) this.items.delete(id);
    }
    if (this.selectedId && !this.items.has(this.selectedId)) this.select(item.node.id);
  }

  _ensureFocusable() {
    const first = this.items.values().next().value;
    if (first && !this.selectedId) first.li.tabIndex = 0;
  }

  _visibleIds() {
    return [...this.container.querySelectorAll('[role="treeitem"]')]
      .filter((li) => !li.parentElement.closest('[aria-expanded="false"]'))
      .map((li) => li.dataset.id);
  }

  _onKeydown(event) {
    const li = event.target.closest?.('[role="treeitem"]');
    if (!li) return;
    const id = li.dataset.id;
    const item = this.items.get(id);
    const ids = this._visibleIds();
    const index = ids.indexOf(id);
    const expanded = li.getAttribute('aria-expanded');

    switch (event.key) {
      case 'ArrowDown':
        if (index < ids.length - 1) this.select(ids[index + 1], { focus: true });
        break;
      case 'ArrowUp':
        if (index > 0) this.select(ids[index - 1], { focus: true });
        break;
      case 'ArrowRight':
        if (expanded === 'false') this.expand(id);
        else if (expanded === 'true') {
          const child = item.group.querySelector('[role="treeitem"]');
          if (child) this.select(child.dataset.id, { focus: true });
        }
        break;
      case 'ArrowLeft':
        if (expanded === 'true') this.collapse(id);
        else if (item.parent) this.select(item.parent, { focus: true });
        break;
      case 'Home':
        this.select(ids[0], { focus: true });
        break;
      case 'End':
        this.select(ids.at(-1), { focus: true });
        break;
      case 'Enter':
        this.activate(id);
        break;
      case 'ContextMenu':
      case 'F10': {
        if (event.key === 'F10' && !event.shiftKey) return;
        const rect = item.row.getBoundingClientRect();
        this.openMenu(id, rect.left + 24, rect.bottom);
        break;
      }
      default:
        return;
    }
    event.preventDefault();
  }
}

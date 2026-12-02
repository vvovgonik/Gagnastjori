// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Shared access to the workspace for feature modules (tree, editor, grid,
// monitor) without circular imports.

import { can } from './auth.js';

// Capability an action needs (see docs/berechtigungskonzept.md)
const ACTION_PERMISSIONS = {
  'query-tool': 'query.run',
  'table-data': 'data.read',
  terminal: 'terminal.use',
  'server-log': 'serverlog.view',
  monitor: 'monitor.view',
  erd: 'tree.browse',
  'create-index': 'ddl.create',
  'create-view': 'ddl.create',
};

let tabManager = null;
let treeView = null;
const actions = new Map();

export function setTabs(tabs) {
  tabManager = tabs;
}

/** @returns {import('./tabs.js').TabManager} */
export function getTabs() {
  if (!tabManager) throw new Error('Workspace not initialised');
  return tabManager;
}

/** The object tree (null before the app view is set up). */
export function setTree(tree) {
  treeView = tree;
}

/** @returns {import('./tree.js').TreeView | null} */
export function getTree() {
  return treeView;
}

/**
 * Named actions offered in menus, provided by feature modules, e.g.
 *   registerAction('query-tool', ({ connId, dbname }) => ...)
 *   registerAction('table-data', ({ connId, dbname, schema, table }) => ...)
 */
export function registerAction(name, handler) {
  actions.set(name, handler);
}

/** Whether an action exists and the user may use it (scope: see auth.js can()). */
export function hasAction(name, scope = {}) {
  const permission = ACTION_PERMISSIONS[name];
  return actions.has(name) && (!permission || can(permission, scope));
}

export function runAction(name, context) {
  const handler = actions.get(name);
  if (!handler) throw new Error(`Unknown action: ${name}`);
  return handler(context);
}

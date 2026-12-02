// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Context menu for tree nodes and other elements.

import { can } from './auth.js';
import { h } from './dom.js';

let current = null;

export function closeContextMenu() {
  current?.remove();
  current = null;
}

function menuEntry(item) {
  return h('li', {
    class: `context-menu-item${item.danger ? ' danger' : ''}`,
    role: 'menuitem',
    tabindex: '-1',
    'aria-disabled': item.disabled ? 'true' : null,
    text: item.label,
    on: {
      click: () => {
        if (item.disabled) return;
        closeContextMenu();
        item.action();
      },
    },
  });
}

/**
 * @param {number} x
 * @param {number} y
 * Entries with a perm (e.g. 'ddl.drop', or a list that all must hold) are left
 * out when the user lacks it (on the server profile or database of the scope,
 * see auth.js can()).
 * @param {Array<{label: string, action: Function, danger?: boolean, disabled?: boolean, perm?: string|string[]}|'-'>} items
 * @param {{connId?: number, dbname?: string}} [scope]
 */
export function showContextMenu(x, y, items, scope = {}) {
  closeContextMenu();
  items = (items ?? []).filter((item) => item === '-' || !item.perm || [item.perm].flat().every((perm) => can(perm, scope)));
  // Drop leading, trailing and repeated separators
  items = items.filter((item, i, all) => item !== '-' || (i > 0 && i < all.length - 1 && all[i - 1] !== '-'));
  if (!items.length) return;

  const menu = h('ul', { class: 'context-menu', role: 'menu' });
  for (const item of items) {
    menu.append(item === '-' ? h('li', { class: 'context-menu-separator', role: 'separator' }) : menuEntry(item));
  }

  menu.addEventListener('keydown', (event) => {
    const entries = [...menu.querySelectorAll('.context-menu-item:not([aria-disabled])')];
    const index = entries.indexOf(document.activeElement);
    if (event.key === 'ArrowDown') entries[(index + 1) % entries.length]?.focus();
    else if (event.key === 'ArrowUp') entries[(index - 1 + entries.length) % entries.length]?.focus();
    else if (event.key === 'Enter' || event.key === ' ') document.activeElement?.click();
    else if (event.key === 'Escape') closeContextMenu();
    else return;
    event.preventDefault();
  });

  document.body.append(menu);
  const rect = menu.getBoundingClientRect();
  menu.style.left = `${Math.min(x, window.innerWidth - rect.width - 4)}px`;
  menu.style.top = `${Math.min(y, window.innerHeight - rect.height - 4)}px`;
  current = menu;
  menu.querySelector('.context-menu-item:not([aria-disabled])')?.focus();
}

document.addEventListener('pointerdown', (event) => {
  if (current && !current.contains(event.target)) closeContextMenu();
});
window.addEventListener('blur', closeContextMenu);
window.addEventListener('resize', closeContextMenu);

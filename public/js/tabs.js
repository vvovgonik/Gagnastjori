// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Multi-tab workspace: open, activate, rename and close tabs.

import { t } from './i18n.js';

let counter = 0;

export class TabManager extends EventTarget {
  /**
   * @param {HTMLElement} tabbar   element with role="tablist"
   * @param {HTMLElement} panels   container for the tab panels
   */
  constructor(tabbar, panels) {
    super();
    this.tabbar = tabbar;
    this.panels = panels;
    this.tabs = new Map();
    this.activeId = null;
    this.history = [];

    tabbar.addEventListener('keydown', (event) => this._onKeydown(event));
  }

  /**
   * Open a tab, or activate it if a tab with this id already exists.
   * @param {{id?: string, title: string, closable?: boolean,
   *          render?: (panel: HTMLElement, tab: object) => void,
   *          onActivate?: (tab: object) => void,
   *          onClose?: (tab: object) => boolean|void}} spec
   *   onClose may return false to keep the tab open.
   */
  open(spec) {
    const id = spec.id ?? `tab-${++counter}`;
    if (this.tabs.has(id)) {
      this.activate(id);
      return this.tabs.get(id);
    }

    const domId = `tab-${++counter}`;
    const button = document.createElement('div');
    button.className = 'tab';
    button.id = `${domId}-tab`;
    button.setAttribute('role', 'tab');
    button.setAttribute('aria-controls', `${domId}-panel`);
    button.setAttribute('aria-selected', 'false');
    button.tabIndex = -1;

    const label = document.createElement('span');
    label.className = 'tab-label';
    label.textContent = spec.title;
    button.title = spec.title;
    button.append(label);

    const panel = document.createElement('section');
    panel.className = 'tabpanel';
    panel.id = `${domId}-panel`;
    panel.setAttribute('role', 'tabpanel');
    panel.setAttribute('aria-labelledby', button.id);
    panel.hidden = true;

    const tab = { id, button, panel, label, spec, data: {} };

    if (spec.closable !== false) {
      const close = document.createElement('button');
      close.type = 'button';
      close.className = 'tab-close';
      close.setAttribute('aria-label', t('Close {title}', { title: spec.title }));
      close.tabIndex = -1;
      close.textContent = '×';
      close.addEventListener('click', (event) => {
        event.stopPropagation();
        this.close(id);
      });
      button.append(close);
      button.addEventListener('auxclick', (event) => {
        if (event.button === 1) this.close(id);
      });
    }
    button.addEventListener('click', () => this.activate(id));

    this.tabbar.append(button);
    this.panels.append(panel);
    this.tabs.set(id, tab);

    spec.render?.(panel, tab);
    this.activate(id);
    this.dispatchEvent(new CustomEvent('open', { detail: tab }));
    return tab;
  }

  activate(id) {
    const tab = this.tabs.get(id);
    if (!tab || this.activeId === id) return;

    const previous = this.tabs.get(this.activeId);
    if (previous) {
      previous.button.setAttribute('aria-selected', 'false');
      previous.button.classList.remove('active');
      previous.button.tabIndex = -1;
      previous.panel.hidden = true;
    }

    tab.button.setAttribute('aria-selected', 'true');
    tab.button.classList.add('active');
    tab.button.tabIndex = 0;
    tab.panel.hidden = false;
    tab.button.scrollIntoView({ block: 'nearest', inline: 'nearest' });

    this.activeId = id;
    this.history = [...this.history.filter((h) => h !== id), id];
    tab.spec.onActivate?.(tab);
    this.dispatchEvent(new CustomEvent('activate', { detail: tab }));
  }

  /** Close a tab; returns false if its onClose handler vetoed. */
  close(id) {
    const tab = this.tabs.get(id);
    if (!tab) return true;
    if (tab.spec.onClose?.(tab) === false) return false;

    tab.button.remove();
    tab.panel.remove();
    this.tabs.delete(id);
    this.history = this.history.filter((h) => h !== id);

    if (this.activeId === id) {
      this.activeId = null;
      const next = this.history.at(-1);
      if (next) this.activate(next);
    }
    this.dispatchEvent(new CustomEvent('close', { detail: tab }));
    return true;
  }

  /** Close every tab without asking (e.g. on logout). */
  closeAll() {
    for (const tab of [...this.tabs.values()]) {
      tab.spec.onClose?.(tab);
      tab.button.remove();
      tab.panel.remove();
    }
    this.tabs.clear();
    this.history = [];
    this.activeId = null;
  }

  setTitle(id, title) {
    const tab = this.tabs.get(id);
    if (!tab) return;
    tab.label.textContent = title;
    tab.button.title = title;
  }

  get(id) {
    return this.tabs.get(id);
  }

  get active() {
    return this.tabs.get(this.activeId) ?? null;
  }

  // Keyboard navigation per WAI-ARIA tabs pattern
  _onKeydown(event) {
    const ids = [...this.tabs.keys()];
    const index = ids.indexOf(this.activeId);
    if (index < 0) return;

    let target = null;
    if (event.key === 'ArrowRight') target = ids[(index + 1) % ids.length];
    else if (event.key === 'ArrowLeft') target = ids[(index - 1 + ids.length) % ids.length];
    else if (event.key === 'Home') target = ids[0];
    else if (event.key === 'End') target = ids.at(-1);
    else if (event.key === 'Delete' && this.active?.spec.closable !== false) {
      this.close(this.activeId);
      this.active?.button.focus();
      event.preventDefault();
      return;
    }

    if (target) {
      this.activate(target);
      this.tabs.get(target).button.focus();
      event.preventDefault();
    }
  }
}

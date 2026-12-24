// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Application entry point: switches between login and workspace views and
// wires up the shell (splitter, tabs, logout).

import { initAdminButton } from './admin.js';
import { initAssistantButton } from './ai.js';
import { api } from './api.js';
import { AuthError, fetchMe, getCurrentUser, login, logout, onAuthChange } from './auth.js';
import { initConnections, loadServerNodes } from './connections.js';
import './editor.js';
import './erd.js';
import './grid.js';
import './monitor.js';
import './log-viewer.js';
import './terminal.js';
import './views.js';
import { initObjectTree } from './objects.js';
import { initSplitter } from './splitter.js';
import { TabManager } from './tabs.js';
import { showError, showToast } from './toast.js';
import { TreeView } from './tree.js';
import { setTabs, setTree } from './workspace.js';
import { language, t } from './i18n.js';

const $ = (id) => document.getElementById(id);

const tabs = new TabManager($('tabbar'), $('tabpanels'));
setTabs(tabs);

const tree = new TreeView($('tree'), {
  loadRoots: loadServerNodes,
  emptyText: t('No servers yet. Add one with “+”.'),
});
setTree(tree);

function showView(name) {
  for (const view of ['loading', 'login', 'app']) {
    $(`view-${view}`).hidden = view !== name;
  }
}

function showLogin() {
  tabs.closeAll();
  tree.clear();
  applyTheme(null);
  showView('login');
  $('login-form').elements.username.focus();
}

function enterApp(user) {
  // The page was rendered for another language (e.g. browser default before login)
  if (user.language && user.language !== language) {
    window.location.reload();
    return;
  }
  $('current-user').textContent = user.username;
  applyTheme(user.theme);
  initThemeSelect(user);
  initLanguageSelect(user);
  initAssistantButton($('ai-button'));
  initAdminButton($('admin-button'));
  showView('app');
  if (tabs.tabs.size === 0) openWelcomeTab();
  tree.reload();
}

function openWelcomeTab() {
  tabs.open({
    id: 'welcome',
    title: t('Welcome'),
    render(panel) {
      panel.classList.add('welcome');
      const heading = document.createElement('h2');
      heading.textContent = t('Welcome to Gagnastjóri');
      const text = document.createElement('p');
      text.textContent = t(
        'Select a server in the object tree to browse databases, run queries and edit tables.',
      );
      const version = document.createElement('p');
      version.className = 'muted';
      version.textContent = t('Version {version}', { version: getCurrentUser().version });
      panel.append(heading, text, version);
    },
  });
}

function initLoginForm() {
  const form = $('login-form');
  const errorBox = $('login-error');
  const button = form.querySelector('button[type="submit"]');

  form.addEventListener('submit', async (event) => {
    event.preventDefault();
    const username = form.elements.username.value.trim();
    const password = form.elements.password.value;
    errorBox.hidden = true;

    if (!username || !password) {
      errorBox.textContent = t('Please enter username and password.');
      errorBox.hidden = false;
      return;
    }

    button.disabled = true;
    try {
      await login(username, password);
      form.reset();
    } catch (err) {
      errorBox.textContent =
        err instanceof AuthError && err.status === 401 ?
          t('Wrong username or password.') :
          err instanceof AuthError && err.status === 429 ?
            t('Too many failed attempts. Please try again later.') :
          err instanceof AuthError && err.status === 503 ?
            t('Too many logins at the moment. Please try again shortly.') :
          err instanceof AuthError && err.status === 403 ?
            t('This account is disabled. Ask an administrator.') :
            t('Sign-in failed: {message}', { message: err.message });
      errorBox.hidden = false;
      form.elements.password.select();
    } finally {
      button.disabled = false;
    }
  });
}

function initLogout() {
  $('logout-button').addEventListener('click', async () => {
    try {
      await logout();
      showToast(t('Signed out.'), { type: 'success' });
    } catch (err) {
      showError(err);
    }
  });
}

/**
 * Colour theme: null follows the operating system ("auto"). The server
 * renders the stored choice into <html data-theme>; switching only changes
 * that attribute (the stylesheet picks the colours with light-dark()).
 */
function applyTheme(theme) {
  const value = theme === 'light' || theme === 'dark' ? theme : 'auto';
  document.documentElement.dataset.theme = value;
  document.querySelector('meta[name="color-scheme"]')?.setAttribute('content', value === 'auto' ? 'light dark' : value);
}

/** Theme switcher in the top bar: applies at once and stores the choice for the user. */
function initThemeSelect(user) {
  const select = $('theme-select');
  select.replaceChildren(new Option(t('Theme: automatic'), ''), new Option(t('Theme: light'), 'light'), new Option(t('Theme: dark'), 'dark'));
  select.value = user.theme ?? '';
  select.hidden = false;
  let stored = user.theme ?? null;
  select.onchange = async () => {
    const theme = select.value || null;
    applyTheme(theme);
    try {
      stored = (await api.put('/api/me/theme', { theme })).theme ?? null;
    } catch {
      applyTheme(stored);
      select.value = stored ?? '';
    }
  };
}

/**
 * Language switcher in the top bar: stores the choice for the user and
 * reloads the page in that language. "Browser" follows Accept-Language.
 */
function initLanguageSelect(user) {
  const select = $('language-select');
  select.replaceChildren(
    new Option(t('Browser language'), ''),
    ...user.languages.map((lang) => {
      const option = new Option(lang.name, lang.code);
      option.lang = lang.code.replace('_', '-');
      option.dir = lang.dir;
      return option;
    }),
  );
  select.value = user.locale ?? '';
  select.hidden = user.languages.length < 2;
  select.onchange = async () => {
    select.disabled = true;
    try {
      const me = await api.put('/api/me/locale', { locale: select.value || null });
      if (me.language === language) {
        select.disabled = false;
      } else {
        window.location.reload();
      }
    } catch {
      select.value = user.locale ?? '';
      select.disabled = false;
    }
  };
}

async function boot() {
  initLoginForm();
  initLogout();
  initSplitter($('splitter'), $('tree-pane'));
  initObjectTree();
  initConnections(tree, $('tree-actions'));

  onAuthChange((user) => (user ? enterApp(user) : showLogin()));

  try {
    await fetchMe();
  } catch (err) {
    showLogin();
    showError(err);
  }
}

boot();

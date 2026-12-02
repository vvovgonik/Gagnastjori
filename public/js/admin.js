// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Administration (users, groups and their permissions, server profiles with
// logins and group assignments, audit log) for users with app.admin. The API
// (Gagnastjori::Controller::Admin, ::Connection) checks every request.

import { api, ApiError } from './api.js';
import { can, onAuthChange } from './auth.js';
import { openServerDialog } from './connections.js';
import { confirmDialog, openDialog } from './dialog.js';
import { h } from './dom.js';
import { fieldRow, showFieldErrors, statusBox, translateFieldError } from './forms.js';
import { formatDateTime } from './format.js';
import { showToast } from './toast.js';
import { getTabs, getTree } from './workspace.js';
import { t, tn } from './i18n.js';

const ADMIN = '/api/admin';
const AUDIT_PAGE = 100;

const SECTIONS = [
  ['users', () => t('Users')],
  ['groups', () => t('Groups')],
  ['servers', () => t('Servers')],
  ['audit', () => t('Audit log')],
];

const CATEGORIES = [
  ['', () => t('All entries')],
  ['denied', () => t('Denied requests')],
  ['privileged', () => t('Privileged actions')],
  ['admin', () => t('Administrative changes')],
];

// Number of scope levels (server, database, schema, object) a capability can be narrowed to
const SCOPE_DEPTH = { global: 0, server: 1, database: 2, schema: 3, object: 4 };

/** "Administration" button of the top bar, only for administrators. */
export function initAdminButton(button) {
  if (!button) return;
  button.textContent = t('Administration');
  button.hidden = !can('app.admin');
  button.onclick = () => openAdministration();
  onAuthChange(() => {
    button.hidden = !can('app.admin');
  });
}

/** Open (or activate) the administration tab, optionally on a section. */
export function openAdministration(section = 'users') {
  const tabs = getTabs();
  const existing = tabs.get('admin');
  if (existing) {
    tabs.activate('admin');
    existing.data.view?.show(section);
    return existing;
  }
  return tabs.open({
    id: 'admin',
    title: t('Administration'),
    render: (panel, tab) => {
      tab.data.view = new AdminView(panel);
      tab.data.view.show(section);
    },
  });
}

function errorDetail(err) {
  return [err.detail, err.hint].filter(Boolean).join('\n') || null;
}

function showError(err) {
  showToast(err.message, { type: 'error', detail: errorDetail(err) });
}

function button(label, action, { danger = false, small = true } = {}) {
  return h('button', {
    class: `btn${small ? ' btn-small' : ''}${danger ? ' btn-danger-outline' : ''}`,
    type: 'button',
    text: label,
    on: { click: action },
  });
}

function table(headers, rows, emptyText) {
  if (!rows.length) return h('p', { class: 'muted admin-empty', text: emptyText });
  return h(
    'div',
    { class: 'admin-table-scroll' },
    h('table', { class: 'admin-table' }, h('thead', {}, h('tr', {}, ...headers.map((text) => h('th', { text })))), h('tbody', {}, ...rows)),
  );
}

/** Dialog with fields, a status box and a save button; save(close) returns a promise. */
function formDialog({ title, fields, save, saveLabel = t('Save'), className = '' }) {
  const status = statusBox();
  const body = h('div', { class: 'form-grid' }, ...fields, status.element);
  let footer = null;
  const setBusy = (busy) => {
    for (const el of footer.querySelectorAll('button')) el.disabled = busy;
  };
  const submit = async (close) => {
    showFieldErrors(body);
    status.hide();
    setBusy(true);
    try {
      await save(close);
    } catch (err) {
      if (err instanceof ApiError && err.status === 422 && err.fields) {
        showFieldErrors(body, err.fields);
        status.show('error', t('Please check your input.'));
      } else {
        status.show('error', err.message, errorDetail(err));
      }
    } finally {
      setBusy(false);
    }
  };
  ({ footer } = openDialog({
    title,
    body,
    form: true,
    className,
    buttons: [{ label: t('Cancel') }, { label: saveLabel, variant: 'primary', type: 'submit', action: submit }],
  }));
  body.querySelector('input, select, textarea')?.focus();
  return { body, status };
}

function checkbox(name, label, checked) {
  const input = h('input', { type: 'checkbox', name, checked: Boolean(checked) });
  return { input, element: h('label', { class: 'checkbox', dataset: { field: name } }, input, h('span', { text: label })) };
}

function groupChecklist(groups, selected) {
  const chosen = new Set(selected);
  const inputs = groups.map((group) => ({ id: group.id, input: h('input', { type: 'checkbox', checked: chosen.has(group.id) }) }));
  const element = h(
    'div',
    { class: 'admin-checklist', dataset: { field: 'group_ids' } },
    ...inputs.map(({ input }, i) => h('label', { class: 'checkbox' }, input, h('span', { text: groups[i].name }))),
    h('small', { class: 'field-error', hidden: true }),
  );
  return { element, value: () => inputs.filter(({ input }) => input.checked).map(({ id }) => id) };
}

class AdminView {
  constructor(panel) {
    this.panel = panel;
    panel.classList.add('admin');
    this.nav = h('nav', { class: 'admin-nav', role: 'tablist', 'aria-label': t('Administration') });
    this.buttons = new Map(
      SECTIONS.map(([name, label]) => [
        name,
        h('button', { class: 'admin-nav-item', type: 'button', role: 'tab', text: label(), on: { click: () => this.show(name) } }),
      ]),
    );
    this.nav.append(...this.buttons.values());
    this.content = h('div', { class: 'admin-content' });
    panel.append(this.nav, this.content);
    this.section = null;
  }

  show(name) {
    this.section = name;
    for (const [key, el] of this.buttons) el.setAttribute('aria-selected', key === name ? 'true' : 'false');
    this.content.replaceChildren(h('p', { class: 'muted', text: t('Loading …') }));
    const render = { users: () => this.renderUsers(), groups: () => this.renderGroups(), servers: () => this.renderServers(), audit: () => this.renderAudit() }[name];
    render().catch((err) => {
      this.content.replaceChildren(h('p', { class: 'form-error', text: t('Error: {message}', { message: err.message }) }));
    });
  }

  refresh() {
    this.show(this.section);
  }

  toolbar(...items) {
    return h('div', { class: 'admin-toolbar' }, ...items, h('span', { class: 'spacer' }), button(t('⟳ Refresh'), () => this.refresh()));
  }

  // --- Users -----------------------------------------------------------

  async renderUsers() {
    const [users, groups] = await Promise.all([api.get(`${ADMIN}/users`, { toast: false }), api.get(`${ADMIN}/groups`, { toast: false })]);
    const rows = users.map((user) =>
      h(
        'tr',
        { class: user.disabled ? 'admin-row-disabled' : '' },
        h('td', { text: user.username }),
        h('td', { text: user.groups.map((group) => group.name).join(', ') || '–' }),
        h('td', { text: user.is_admin ? t('Administrator') : '' }),
        h('td', { text: user.disabled ? t('Disabled') : t('Active') }),
        h('td', { text: formatDateTime(user.created_at) }),
        h(
          'td',
          { class: 'admin-actions' },
          button(t('Edit …'), () => this.editUser(user)),
          button(t('Groups …'), () => this.editUserGroups(user, groups)),
          button(t('Delete …'), () => this.deleteUser(user), { danger: true }),
        ),
      ),
    );
    this.content.replaceChildren(
      this.toolbar(button(t('+ New user'), () => this.createUser(groups), { small: false })),
      table([t('Username'), t('Groups'), t('Role'), t('Status'), t('Created'), ''], rows, t('No users')),
    );
  }

  createUser(groups) {
    const username = h('input', { name: 'username', required: true, maxlength: '64', autocomplete: 'off', spellcheck: 'false' });
    const password = h('input', { name: 'password', type: 'password', autocomplete: 'new-password' });
    const repeat = h('input', { name: 'repeat', type: 'password', autocomplete: 'new-password' });
    const admin = checkbox('is_admin', t('Administrator (may do everything)'), false);
    const groupList = groupChecklist(groups, []);
    const { body } = formDialog({
      title: t('New user'),
      fields: [
        fieldRow('username', t('Username'), username),
        fieldRow('password', t('Password'), password),
        fieldRow('repeat', t('Repeat password'), repeat),
        admin.element,
        h('span', { class: 'admin-label', text: t('Groups') }),
        groupList.element,
      ],
      save: async (close) => {
        if (password.value !== repeat.value) {
          showFieldErrors(body, { repeat: t('Passwords do not match') });
          throw new Error(t('Please check your input.'));
        }
        const user = await api.post(
          `${ADMIN}/users`,
          { username: username.value.trim(), password: password.value, is_admin: admin.input.checked, group_ids: groupList.value() },
          { toast: false },
        );
        close();
        showToast(t('User “{name}” created', { name: user.username }), { type: 'success' });
        this.refresh();
      },
    });
  }

  editUser(user) {
    const password = h('input', { name: 'password', type: 'password', autocomplete: 'new-password', placeholder: t('unchanged') });
    const admin = checkbox('is_admin', t('Administrator (may do everything)'), user.is_admin);
    const disabled = checkbox('disabled', t('Disabled (cannot sign in, running sessions end)'), user.disabled);
    formDialog({
      title: t('Edit user “{name}”', { name: user.username }),
      fields: [fieldRow('password', t('New password'), password), admin.element, disabled.element],
      save: async (close) => {
        const data = { is_admin: admin.input.checked, disabled: disabled.input.checked };
        if (password.value !== '') data.password = password.value;
        await api.put(`${ADMIN}/users/${user.id}`, data, { toast: false });
        close();
        showToast(t('User “{name}” saved', { name: user.username }), { type: 'success' });
        this.refresh();
      },
    });
  }

  editUserGroups(user, groups) {
    const groupList = groupChecklist(groups, user.groups.map((group) => group.id));
    formDialog({
      title: t('Groups of “{name}”', { name: user.username }),
      fields: [
        h('p', { class: 'muted', text: t('Rights come only from groups. Open connections and terminals of the user are closed.') }),
        groupList.element,
      ],
      save: async (close) => {
        await api.put(`${ADMIN}/users/${user.id}/groups`, groupList.value(), { toast: false });
        close();
        this.refresh();
      },
    });
  }

  async deleteUser(user) {
    const ok = await confirmDialog({
      title: t('Delete user'),
      message: t('Really delete user “{name}”? Query history and diagram layouts of the user are deleted too.', { name: user.username }),
      confirmLabel: t('Delete'),
      danger: true,
    });
    if (!ok) return;
    try {
      await api.delete(`${ADMIN}/users/${user.id}`, { toast: false });
      showToast(t('User “{name}” deleted', { name: user.username }), { type: 'success' });
      this.refresh();
    } catch (err) {
      showError(err);
    }
  }

  // --- Groups ----------------------------------------------------------

  async renderGroups() {
    const groups = await api.get(`${ADMIN}/groups`, { toast: false });
    const rows = groups.map((group) =>
      h(
        'tr',
        {},
        h('td', { text: group.name }),
        h('td', { text: group.description ?? '' }),
        h('td', { class: 'num', text: String(group.members) }),
        h(
          'td',
          { class: 'admin-actions' },
          button(t('Permissions …'), () => this.editPermissions(group)),
          button(t('Edit …'), () => this.editGroup(group)),
          button(t('Delete …'), () => this.deleteGroup(group), { danger: true }),
        ),
      ),
    );
    this.content.replaceChildren(
      this.toolbar(button(t('+ New group'), () => this.editGroup(null), { small: false })),
      table([t('Name'), t('Description'), t('Members'), ''], rows, t('No groups')),
    );
  }

  editGroup(group) {
    const name = h('input', { name: 'name', required: true, maxlength: '100', value: group?.name ?? '' });
    const description = h('textarea', { name: 'description', rows: '2', maxlength: '500' });
    description.value = group?.description ?? '';
    formDialog({
      title: group ? t('Edit group “{name}”', { name: group.name }) : t('New group'),
      fields: [fieldRow('name', t('Name'), name), fieldRow('description', t('Description'), description)],
      save: async (close) => {
        const data = { name: name.value.trim(), description: description.value };
        if (group) await api.put(`${ADMIN}/groups/${group.id}`, data, { toast: false });
        else await api.post(`${ADMIN}/groups`, data, { toast: false });
        close();
        this.refresh();
      },
    });
  }

  async deleteGroup(group) {
    const ok = await confirmDialog({
      title: t('Delete group'),
      message: t('Really delete group “{name}” with its permissions and server assignments? Its {n} members lose these rights.', {
        name: group.name,
        n: group.members,
      }),
      confirmLabel: t('Delete'),
      danger: true,
    });
    if (!ok) return;
    try {
      await api.delete(`${ADMIN}/groups/${group.id}`, { toast: false });
      this.refresh();
    } catch (err) {
      showError(err);
    }
  }

  async editPermissions(group) {
    let data;
    let servers;
    try {
      [data, servers] = await Promise.all([
        api.get(`${ADMIN}/groups/${group.id}/permissions`, { toast: false }),
        api.get(`${ADMIN}/servers`, { toast: false }),
      ]);
    } catch (err) {
      showError(err);
      return;
    }
    new RuleEditor(group, data, servers, () => this.refresh()).open();
  }

  // --- Server profiles -------------------------------------------------

  async renderServers() {
    const [servers, groups, users] = await Promise.all([
      api.get(`${ADMIN}/servers`, { toast: false }),
      api.get(`${ADMIN}/groups`, { toast: false }),
      api.get(`${ADMIN}/users`, { toast: false }),
    ]);
    const rows = servers.map((server) => {
      const ties = priorityTies(server, users);
      return h(
        'tr',
        {},
        h('td', { text: server.name }),
        h('td', { text: `${server.host}:${server.port}` }),
        h('td', { text: server.credentials.map((c) => (c.is_default ? `${c.name} (${t('default')})` : c.name)).join(', ') }),
        h(
          'td',
          {},
          server.access.map((a) => `${a.group} → ${a.credential} (${a.priority})`).join(', ') || '–',
          ...ties.map((text) => h('div', { class: 'admin-warning', text })),
        ),
        h(
          'td',
          { class: 'admin-actions' },
          button(t('Edit …'), () => this.editServer(server)),
          button(t('Logins …'), () => this.editCredentials(server)),
          button(t('Groups …'), () => this.editAccess(server, groups)),
        ),
      );
    });
    this.content.replaceChildren(
      this.toolbar(button(t('+ Add server'), () => openServerDialog(), { small: false })),
      h('p', { class: 'muted', text: t('Users see a server only through the groups assigned to it, and connect with the login of that assignment.') }),
      table([t('Name'), t('Host'), t('Logins'), t('Groups (login, priority)'), ''], rows, t('No servers')),
    );
  }

  async editServer(server) {
    try {
      openServerDialog(await api.get(`${ADMIN}/servers/${server.id}`, { toast: false }));
    } catch (err) {
      showError(err);
    }
  }

  editCredentials(server) {
    const list = h('div', { class: 'admin-credentials' });
    const status = statusBox();
    let current = server;
    const render = () => {
      list.replaceChildren(
        table(
          [t('Name'), t('Login'), t('Password'), ''],
          current.credentials.map((credential) =>
            h(
              'tr',
              {},
              h('td', { text: credential.is_default ? `${credential.name} (${t('default')})` : credential.name }),
              h('td', { text: credential.username }),
              h('td', { text: credential.has_password ? t('stored') : t('none') }),
              h(
                'td',
                { class: 'admin-actions' },
                button(t('Edit …'), () => credentialDialog(current, credential, update)),
                credential.is_default ? null : button(t('Make default'), () => change(api.put(`${ADMIN}/servers/${current.id}/credentials/${credential.id}`, { is_default: true }, { toast: false }))),
                credential.is_default ? null : button(t('Delete'), () => change(api.delete(`${ADMIN}/servers/${current.id}/credentials/${credential.id}`, { toast: false })), { danger: true }),
              ),
            ),
          ),
          t('No logins'),
        ),
      );
    };
    const update = (saved) => {
      current = saved;
      render();
      this.refresh();
    };
    const change = async (request) => {
      status.hide();
      try {
        update(await request);
      } catch (err) {
        status.show('error', err.message, errorDetail(err));
      }
    };
    render();
    openDialog({
      title: t('Logins of “{name}”', { name: server.name }),
      className: 'dialog-wide',
      body: [
        h('p', { class: 'muted', text: t('PostgreSQL logins of this server. Each group assignment uses one of them; passwords are stored encrypted and never shown.') }),
        list,
        status.element,
      ],
      buttons: [{ label: t('+ New login'), action: () => credentialDialog(current, null, update) }, { label: t('Close'), variant: 'primary' }],
    });
  }

  editAccess(server, groups) {
    const rows = h('tbody');
    const addRow = (entry = {}) => {
      const group = h('select', {}, groups.map((g) => h('option', { value: String(g.id), text: g.name, selected: g.id === entry.group_id })));
      const credential = h(
        'select',
        {},
        server.credentials.map((c) => h('option', { value: String(c.id), text: c.name, selected: c.id === entry.credential_id || (!entry.credential_id && c.is_default) })),
      );
      const priority = h('input', { type: 'number', step: '1', value: String(entry.priority ?? 0), class: 'admin-priority' });
      const row = h(
        'tr',
        {},
        h('td', {}, group),
        h('td', {}, credential),
        h('td', {}, priority),
        h('td', {}, button(t('Remove'), () => row.remove(), { danger: true })),
      );
      row.entry = () => ({ group_id: Number(group.value), credential_id: Number(credential.value), priority: Number(priority.value) || 0 });
      rows.append(row);
    };
    server.access.forEach((entry) => addRow(entry));
    const status = statusBox();
    let footer = null;
    ({ footer } = openDialog({
      title: t('Groups of “{name}”', { name: server.name }),
      className: 'dialog-wide',
      body: [
        h('p', { class: 'muted', text: t('Members of these groups see the server and connect with the chosen login. In several groups the highest priority wins, on a tie the group with the lower id.') }),
        h('table', { class: 'admin-table' }, h('thead', {}, h('tr', {}, h('th', { text: t('Group') }), h('th', { text: t('Login') }), h('th', { text: t('Priority') }), h('th'))), rows),
        button(t('+ Add group'), () => addRow(), { small: false }),
        status.element,
      ],
      buttons: [
        { label: t('Cancel') },
        {
          label: t('Save'),
          variant: 'primary',
          action: async (close) => {
            for (const el of footer.querySelectorAll('button')) el.disabled = true;
            try {
              await api.put(`${ADMIN}/servers/${server.id}/access`, [...rows.children].map((row) => row.entry()), { toast: false });
              close();
              this.refresh();
              getTree()?.reload();
            } catch (err) {
              status.show('error', err.message, err.fields ? Object.entries(err.fields).map(([k, v]) => `${k}: ${translateFieldError(v)}`).join('\n') : errorDetail(err));
            } finally {
              for (const el of footer.querySelectorAll('button')) el.disabled = false;
            }
          },
        },
      ],
    }));
  }

  // --- Audit log -------------------------------------------------------

  async renderAudit() {
    const users = await api.get(`${ADMIN}/users`, { toast: false });
    const filters = {
      category: h('select', { 'aria-label': t('Kind') }, CATEGORIES.map(([value, label]) => h('option', { value, text: label() }))),
      user_id: h('select', { 'aria-label': t('User') }, h('option', { value: '', text: t('All users') }), users.map((user) => h('option', { value: String(user.id), text: user.username }))),
      search: h('input', { type: 'search', placeholder: t('Search action, target, user'), 'aria-label': t('Search') }),
      from: h('input', { type: 'date', 'aria-label': t('From') }),
      to: h('input', { type: 'date', 'aria-label': t('Until') }),
    };
    const body = h('tbody');
    const more = button(t('Load more'), () => load(true), { small: false });
    const summary = h('p', { class: 'muted' });
    let offset = 0;
    const query = () => {
      const params = new URLSearchParams();
      for (const [name, el] of Object.entries(filters)) {
        if (el.value === '') continue;
        // "until" includes the chosen day
        params.set(name, name === 'to' ? nextDay(el.value) : el.value);
      }
      params.set('limit', String(AUDIT_PAGE));
      params.set('offset', String(offset));
      return params.toString();
    };
    const load = async (append = false) => {
      offset = append ? offset + AUDIT_PAGE : 0;
      try {
        const result = await api.get(`${ADMIN}/audit?${query()}`, { toast: false });
        if (!append) body.replaceChildren();
        body.append(...result.entries.map(auditRow));
        more.hidden = !result.has_more;
        summary.textContent = tn('{n} entry', '{n} entries', body.children.length);
      } catch (err) {
        showError(err);
      }
    };
    let timer = null;
    const reload = () => {
      clearTimeout(timer);
      timer = setTimeout(() => load(), 250);
    };
    Object.values(filters).forEach((el) => el.addEventListener(el.type === 'search' ? 'input' : 'change', reload));
    this.content.replaceChildren(
      this.toolbar(...Object.values(filters)),
      summary,
      h(
        'div',
        { class: 'admin-table-scroll' },
        h(
          'table',
          { class: 'admin-table admin-audit' },
          h('thead', {}, h('tr', {}, ...[t('Time'), t('User'), t('Action'), t('Permission'), t('Target')].map((text) => h('th', { text })))),
          body,
        ),
      ),
      more,
    );
    await load();
  }
}

function nextDay(date) {
  const day = new Date(`${date}T00:00:00Z`);
  day.setUTCDate(day.getUTCDate() + 1);
  return day.toISOString().slice(0, 10);
}

function auditRow(entry) {
  const target = entry.target && typeof entry.target === 'object' ?
    Object.entries(entry.target)
      .map(([key, value]) => `${key}=${typeof value === 'object' ? JSON.stringify(value) : value}`)
      .join(' ') :
    entry.target ?? '';
  return h(
    'tr',
    { class: entry.action === 'denied' ? 'admin-row-denied' : '' },
    h('td', { class: 'nowrap', text: formatDateTime(entry.at) }),
    h('td', { text: entry.username ?? (entry.user_id ? `#${entry.user_id}` : t('command line')) }),
    h('td', { text: entry.action }),
    h('td', { text: entry.capability ?? '' }),
    h('td', { class: 'mono admin-target', text: target }),
  );
}

/**
 * Users in several groups assigned to the server with the same (highest)
 * priority: the group with the lower id wins, which is easily overlooked.
 */
function priorityTies(server, users) {
  const byGroup = new Map(server.access.map((a) => [a.group_id, a]));
  const warnings = [];
  for (const user of users) {
    const assigned = user.groups.map((g) => byGroup.get(g.id)).filter(Boolean);
    if (assigned.length < 2) continue;
    const top = Math.max(...assigned.map((a) => a.priority));
    const tied = assigned.filter((a) => a.priority === top).sort((a, b) => a.group_id - b.group_id);
    if (tied.length < 2) continue;
    warnings.push(
      t('{user}: {groups} have the same priority {priority} – “{winner}” (lower id) is used', {
        user: user.username,
        groups: tied.map((a) => a.group).join(', '),
        priority: top,
        winner: tied[0].group,
      }),
    );
  }
  return warnings;
}

function credentialDialog(server, credential, onSaved) {
  const name = h('input', { name: 'name', required: true, maxlength: '63', value: credential?.name ?? '' });
  const username = h('input', { name: 'username', required: true, maxlength: '63', value: credential?.username ?? '', autocomplete: 'off', spellcheck: 'false' });
  const password = h('input', {
    name: 'password',
    type: 'password',
    autocomplete: 'new-password',
    placeholder: credential?.has_password ? t('unchanged') : '',
  });
  const isDefault = checkbox('is_default', t('Default login (administrators connect with it)'), credential?.is_default);
  formDialog({
    title: credential ? t('Edit login “{name}”', { name: credential.name }) : t('New login'),
    fields: [
      fieldRow('name', t('Name'), name, t('e.g. readonly, dba')),
      fieldRow('username', t('PostgreSQL role'), username),
      fieldRow('password', t('Password'), password, t('Stored encrypted and never displayed.')),
      isDefault.element,
    ],
    save: async (close) => {
      const data = { name: name.value.trim(), username: username.value.trim(), is_default: isDefault.input.checked };
      if (password.value !== '' || !credential) data.password = password.value || null;
      const saved = credential ?
        await api.put(`${ADMIN}/servers/${server.id}/credentials/${credential.id}`, data, { toast: false }) :
        await api.post(`${ADMIN}/servers/${server.id}/credentials`, data, { toast: false });
      close();
      onSaved(saved);
    },
  });
}

/** Editor of the permission rules of a group (replaces them all on save). */
class RuleEditor {
  constructor(group, data, servers, onSaved) {
    this.group = group;
    this.data = data;
    this.servers = servers;
    this.onSaved = onSaved;
    this.scopes = new Map(data.capabilities.map((c) => [c.name, c.scope]));
    this.rows = h('tbody');
    this.status = statusBox();
    this.suggestions = new Map(); // URL → promise of names
  }

  open() {
    this.data.rules.forEach((rule) => this.addRow(rule));
    const members = this.data.members.map((m) => m.username).join(', ') || t('none');
    let footer = null;
    ({ footer } = openDialog({
      title: t('Permissions of “{name}”', { name: this.group.name }),
      className: 'dialog-wide dialog-rules',
      body: [
        h('p', { class: 'muted', text: t('Members: {members}', { members }) }),
        h('p', {
          class: 'muted',
          text: t('The most specific rule wins, deny wins on the same level; without a rule nothing is allowed. Empty scope fields mean “all”, a * at the end of a name matches a prefix. Objects without tree.browse are hidden.'),
        }),
        h(
          'div',
          { class: 'admin-table-scroll' },
          h(
            'table',
            { class: 'admin-table admin-rules' },
            h(
              'thead',
              {},
              h('tr', {}, ...[t('Permission'), t('Effect'), t('Server'), t('Database'), t('Schema'), t('Object'), t('Object kind'), ''].map((text) => h('th', { text }))),
            ),
            this.rows,
          ),
        ),
        button(t('+ Add rule'), () => this.addRow({ effect: 'allow' }), { small: false }),
        this.status.element,
      ],
      buttons: [
        { label: t('Cancel') },
        {
          label: t('Save'),
          variant: 'primary',
          action: async (close) => {
            for (const el of footer.querySelectorAll('button')) el.disabled = true;
            try {
              await this.save();
              close();
            } finally {
              for (const el of footer.querySelectorAll('button')) el.disabled = false;
            }
          },
        },
      ],
    }));
  }

  addRow(rule) {
    const capability = h('select', {}, this.data.capabilities.map((c) => h('option', { value: c.name, text: c.name, selected: c.name === rule.capability })));
    const effect = h(
      'select',
      {},
      h('option', { value: 'allow', text: t('allow'), selected: rule.effect !== 'deny' }),
      h('option', { value: 'deny', text: t('deny'), selected: rule.effect === 'deny' }),
    );
    const server = h(
      'select',
      {},
      h('option', { value: '', text: t('all') }),
      this.servers.map((s) => h('option', { value: String(s.id), text: s.name, selected: s.id === rule.server_id })),
    );
    const name = (value, label) => h('input', { value: value ?? '', placeholder: t('all'), 'aria-label': label, spellcheck: 'false', maxlength: '63' });
    const dbname = name(rule.dbname, t('Database'));
    const schema = name(rule.schema, t('Schema'));
    const object = name(rule.object, t('Object'));
    const kind = h('select', {}, h('option', { value: '', text: t('all') }), this.data.kinds.map((k) => h('option', { value: k, text: k, selected: k === rule.kind })));
    const error = h('div', { class: 'field-error', hidden: true });
    const scope = [server, dbname, schema, object];

    // Fields the capability cannot be narrowed to are disabled (and cleared on save)
    const update = () => {
      const depth = SCOPE_DEPTH[this.scopes.get(capability.value)] ?? 4;
      scope.forEach((el, i) => {
        const filled = i === 0 || scope[i - 1].value !== '';
        el.disabled = i >= depth || !filled;
      });
      kind.disabled = !capability.value.startsWith('ddl.');
    };
    capability.addEventListener('change', update);
    scope.forEach((el) => el.addEventListener(el.tagName === 'SELECT' ? 'change' : 'input', update));
    // Names of the server's catalog as suggestions (free text, wildcards allowed)
    const lists = new Map();
    lists.set(dbname, this.suggest(dbname, () => server.value && `/api/connections/${server.value}/databases`));
    lists.set(schema, this.suggest(schema, () => server.value && dbname.value && !dbname.value.endsWith('*') &&
      `/api/connections/${server.value}/db/${encodeURIComponent(dbname.value)}/schemas`));
    lists.set(object, this.suggest(object, () => server.value && dbname.value && schema.value && !dbname.value.endsWith('*') && !schema.value.endsWith('*') &&
      `/api/connections/${server.value}/db/${encodeURIComponent(dbname.value)}/schemas/${encodeURIComponent(schema.value)}/relations`));
    update();

    const row = h(
      'tr',
      {},
      h('td', {}, capability, error),
      h('td', {}, effect),
      ...scope.map((el) => h('td', {}, el, lists.get(el) ?? null)),
      h('td', {}, kind),
      h('td', {}, button(t('Remove'), () => row.remove(), { danger: true })),
    );
    row.rule = () => {
      const value = (el) => (el.disabled || el.value.trim() === '' ? null : el.value.trim());
      return {
        capability: capability.value,
        effect: effect.value,
        server_id: value(server) === null ? null : Number(server.value),
        dbname: value(dbname),
        schema: value(schema),
        object: value(object),
        kind: value(kind),
      };
    };
    row.showError = (message) => {
      error.hidden = !message;
      error.textContent = message ?? '';
      row.classList.toggle('has-error', Boolean(message));
    };
    this.rows.append(row);
    if (!rule.capability) capability.focus();
  }

  /** Datalist of names for the input (returned, to be placed next to it), loaded once per URL on focus. */
  suggest(input, url) {
    const list = h('datalist', { id: `admin-names-${Math.random().toString(36).slice(2)}` });
    input.setAttribute('list', list.id);
    input.addEventListener('focus', async () => {
      const path = url();
      if (!path) return list.replaceChildren();
      if (!this.suggestions.has(path)) {
        this.suggestions.set(path, api.get(path, { toast: false }).then((nodes) => nodes.map((node) => node.label)).catch(() => []));
      }
      const names = await this.suggestions.get(path);
      list.replaceChildren(...names.map((value) => h('option', { value })));
    });
    return list;
  }

  async save() {
    const rows = [...this.rows.children];
    rows.forEach((row) => row.showError(null));
    this.status.hide();
    try {
      await api.put(`${ADMIN}/groups/${this.group.id}/permissions`, rows.map((row) => row.rule()), { toast: false });
      showToast(t('Permissions of “{name}” saved', { name: this.group.name }), { type: 'success' });
      this.onSaved();
    } catch (err) {
      if (err instanceof ApiError && err.status === 422 && err.fields) {
        for (const [index, message] of Object.entries(err.fields)) rows[Number(index)]?.showError(translateFieldError(message));
        this.status.show('error', t('Please check the marked rules.'));
      } else {
        this.status.show('error', err.message, errorDetail(err));
      }
      throw err;
    }
  }
}

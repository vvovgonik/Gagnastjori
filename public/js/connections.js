// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Server profiles: list as tree roots, create/edit/test/delete dialogs.

import { api, ApiError } from './api.js';
import { can, onAuthChange } from './auth.js';
import { createDatabase } from './databases.js';
import { createRole } from './roles.js';
import { confirmDialog, openDialog } from './dialog.js';
import { h } from './dom.js';
import { translateFieldError } from './forms.js';
import { showToast } from './toast.js';
import { hasChildLoader, registerNodeType } from './tree.js';
import { hasAction, runAction } from './workspace.js';
import { t } from './i18n.js';

const SSL_MODES = [
  ['disable', t('disable – no encryption')],
  ['allow', 'allow'],
  ['prefer', t('prefer – encrypt if the server can')],
  ['require', t('require – enforce encryption (default)')],
  ['verify-ca', t('verify-ca – verify certificate')],
  ['verify-full', t('verify-full – verify certificate and host name')],
];

let tree = null;

/** Tree node id for a server profile. */
export const serverNodeId = (id) => `server:${id}`;

export function toServerNode(conn) {
  return {
    id: serverNodeId(conn.id),
    label: conn.name,
    type: 'server',
    has_children: hasChildLoader('server'),
    metadata: { connection: conn, title: `${conn.host}:${conn.port}` },
  };
}

export async function loadServerNodes() {
  const connections = await api.get('/api/connections', { toast: false });
  return connections.map(toServerNode);
}

/** Wire up the tree root loader, header actions and server node behaviour. */
export function initConnections(treeView, actionsEl) {
  tree = treeView;

  // Server profiles are managed by administrators
  const addButton = h('button', {
    class: 'icon-btn',
    type: 'button',
    title: t('Add server'),
    'aria-label': t('Add server'),
    text: '+',
    on: { click: () => openServerDialog() },
  });
  addButton.hidden = !can('app.admin');
  onAuthChange(() => {
    addButton.hidden = !can('app.admin');
  });
  actionsEl.replaceChildren(
    addButton,
    h('button', {
      class: 'icon-btn',
      type: 'button',
      title: t('Refresh'),
      'aria-label': t('Refresh server list'),
      text: '⟳',
      on: { click: () => tree.reload() },
    }),
  );

  registerNodeType('server', {
    menu: (node) => {
      const conn = node.metadata.connection;
      return [
        ...(hasAction('monitor', { connId: conn.id }) ?
          [{ label: t('Monitoring'), action: () => runAction('monitor', { connId: conn.id, name: conn.name }) }] :
          []),
        ...(hasAction('terminal', { connId: conn.id }) ?
          [{ label: t('PSQL terminal'), action: () => runAction('terminal', { connId: conn.id, dbname: conn.maintenance_db }) }] :
          []),
        ...(hasAction('server-log', { connId: conn.id }) ?
          [{ label: t('Server log'), action: () => runAction('server-log', { connId: conn.id, name: conn.name }) }] :
          []),
        { label: t('Edit …'), perm: 'app.admin', action: () => editServer(conn) },
        { label: t('Test connection'), perm: 'app.admin', action: () => testStored(conn) },
        '-',
        { label: t('Create database …'), perm: 'ddl.create', action: () => createDatabase({ conn, serverNodeId: node.id, tree }) },
        { label: t('Create login role …'), perm: 'role.manage', action: () => createRole({ conn, serverNodeId: node.id, tree, login: true }) },
        { label: t('Create group role …'), perm: 'role.manage', action: () => createRole({ conn, serverNodeId: node.id, tree, login: false }) },
        ...(node.has_children ? [{ label: t('Refresh'), action: () => tree.refresh(node.id) }] : []),
        '-',
        { label: t('Delete …'), perm: 'app.admin', danger: true, action: () => deleteServer(conn) },
      ];
    },
    activate: (node) => {
      if (node.has_children) tree.toggle(node.id);
      else if (can('app.admin')) editServer(node.metadata.connection);
    },
  });
}

const ADMIN_SERVERS = '/api/admin/servers';

async function testStored(conn) {
  try {
    const result = await api.post(`${ADMIN_SERVERS}/test`, { id: conn.id }, { toast: false });
    showToast(t('Connection to “{name}” succeeded', { name: conn.name }), { type: 'success', detail: result.version });
    if (result.warning) showToast(result.warning, { type: 'info' });
  } catch (err) {
    showToast(t('Connection to “{name}” failed', { name: conn.name }), { type: 'error', detail: errorText(err) });
  }
}

async function deleteServer(conn) {
  const ok = await confirmDialog({
    title: t('Delete server'),
    message: t('Really delete server “{name}” ({host})? Its logins and group assignments are deleted too, open connections and terminals of all users are closed.', {
      name: conn.name,
      host: conn.host,
    }),
    confirmLabel: t('Delete'),
    danger: true,
  });
  if (!ok) return;
  try {
    await api.delete(`${ADMIN_SERVERS}/${conn.id}`);
    showToast(t('Server “{name}” deleted', { name: conn.name }), { type: 'success' });
    await tree.reload();
  } catch {
    // api.js already showed the error
  }
}

/** Edit dialog with the administrator's view of the profile (login of the default credential). */
async function editServer(conn) {
  try {
    openServerDialog(await api.get(`${ADMIN_SERVERS}/${conn.id}`));
  } catch {
    // api.js already showed the error
  }
}

/**
 * Create (no argument) or edit a server profile (administrators). Username and
 * password belong to the profile's default credential; further credentials and
 * the groups using the profile are managed in the administration (admin.js).
 */
export function openServerDialog(conn = null) {
  const editing = Boolean(conn);
  const field = (name, label, input, hint) =>
    h(
      'label',
      { class: 'field', dataset: { field: name } },
      h('span', { text: label }),
      input,
      hint ? h('small', { class: 'field-hint', text: hint }) : null,
      h('small', { class: 'field-error', hidden: true }),
    );

  const inputs = {
    name: h('input', { name: 'name', required: true, maxlength: '100', value: conn?.name ?? '' }),
    host: h('input', { name: 'host', required: true, maxlength: '255', value: conn?.host ?? '', autocomplete: 'off', spellcheck: 'false' }),
    port: h('input', { name: 'port', type: 'number', min: '1', max: '65535', value: String(conn?.port ?? 5432) }),
    maintenance_db: h('input', { name: 'maintenance_db', maxlength: '63', value: conn?.maintenance_db ?? 'postgres', spellcheck: 'false' }),
    username: h('input', { name: 'username', required: true, maxlength: '63', value: conn?.username ?? '', autocomplete: 'off', spellcheck: 'false' }),
    password: h('input', {
      name: 'password',
      type: 'password',
      autocomplete: 'new-password',
      placeholder: editing && conn.has_password ? t('unchanged') : '',
    }),
    ssl_mode: h(
      'select',
      { name: 'ssl_mode' },
      SSL_MODES.map(([value, label]) => h('option', { value, text: label, selected: (conn?.ssl_mode ?? 'require') === value })),
    ),
  };
  // Stored passwords are only valid for the stored host, port and SSL mode:
  // after a change they are entered again, also those of the other logins
  const others = (conn?.credentials ?? []).filter((credential) => credential.has_password && !credential.is_default)
    .map(({ id, name, username }) => ({ id, name, username, input: h('input', { type: 'password', autocomplete: 'new-password' }) }));
  const targetChanged = () =>
    editing && (inputs.host.value.trim() !== conn.host || inputs.port.value !== String(conn.port) || inputs.ssl_mode.value !== conn.ssl_mode);
  const clearPassword = h('input', { type: 'checkbox', name: 'clear_password' });
  const status = h('div', { class: 'dialog-status', role: 'status', hidden: true });

  const otherPasswords = others.length ?
    [
      h('p', { class: 'field-hint', text: t('The server has further logins. Enter their passwords again, too, or remove them before in Administration → Servers.') }),
      ...others.map(({ id, name, username, input }) => field(`credential_passwords.${id}`, t('Password of {name} ({username})', { name, username }), input)),
    ] :
    [];

  const body = h(
    'div',
    { class: 'form-grid' },
    field('name', t('Name'), inputs.name),
    field('host', t('Host'), inputs.host, t('Host name or IP address')),
    field('port', t('Port'), inputs.port),
    field('maintenance_db', t('Maintenance database'), inputs.maintenance_db),
    field('username', t('Username'), inputs.username, t('Login of the default credential. Further logins and the groups using this server: Administration → Servers')),
    field('password', t('Password'), inputs.password, t('Stored encrypted and never displayed.')),
    editing && conn.has_password ?
      h('label', { class: 'checkbox' }, clearPassword, h('span', { text: t('Remove stored password') })) :
      null,
    field('ssl_mode', t('SSL mode'), inputs.ssl_mode),
    otherPasswords,
    status,
  );

  const showTarget = () => {
    const changed = targetChanged();
    inputs.password.placeholder = editing && conn.has_password && !changed ? t('unchanged') : '';
    for (const el of otherPasswords) el.hidden = !changed;
  };
  for (const name of ['host', 'port', 'ssl_mode']) inputs[name].addEventListener('input', showTarget);
  showTarget();

  clearPassword.addEventListener('change', () => {
    inputs.password.disabled = clearPassword.checked;
    if (clearPassword.checked) inputs.password.value = '';
  });

  const payload = () => {
    const data = {
      name: inputs.name.value.trim(),
      host: inputs.host.value.trim(),
      port: Number(inputs.port.value) || inputs.port.value,
      maintenance_db: inputs.maintenance_db.value.trim(),
      username: inputs.username.value.trim(),
      ssl_mode: inputs.ssl_mode.value,
    };
    if (clearPassword.checked) data.password = null;
    else if (inputs.password.value !== '' || !editing) data.password = inputs.password.value || null;
    const again = targetChanged() ? others.filter(({ input }) => input.value !== '') : [];
    if (again.length) data.credential_passwords = Object.fromEntries(again.map(({ id, input }) => [id, input.value]));
    return data;
  };

  const showStatus = (type, message, detail) => {
    status.hidden = false;
    status.className = `dialog-status dialog-status-${type}`;
    status.replaceChildren(h('strong', { text: message }), ...(detail ? [h('div', { class: 'mono', text: detail })] : []));
  };

  const showFieldErrors = (fields = {}) => {
    for (const el of body.querySelectorAll('[data-field]')) {
      const error = fields?.[el.dataset.field];
      const box = el.querySelector('.field-error');
      box.hidden = !error;
      box.textContent = error ? translateFieldError(error) : '';
      el.classList.toggle('has-error', Boolean(error));
    }
  };

  const setBusy = (busy) => {
    for (const button of footer.querySelectorAll('button')) button.disabled = busy;
  };

  const test = async () => {
    showFieldErrors();
    showStatus('info', t('Testing connection …'));
    setBusy(true);
    try {
      const data = payload();
      if (editing) data.id = conn.id; // stored password applies unless a new one was entered
      const result = await api.post(`${ADMIN_SERVERS}/test`, data, { toast: false });
      showStatus('success', t('Connection succeeded ({ms} ms)', { ms: result.duration_ms }), result.warning ?? result.version);
    } catch (err) {
      if (err instanceof ApiError && err.status === 422) showFieldErrors(err.fields);
      showStatus('error', err.message, errorText(err, false));
    } finally {
      setBusy(false);
    }
  };

  const save = async (close) => {
    showFieldErrors();
    setBusy(true);
    try {
      const data = payload();
      const saved = editing ?
        await api.put(`${ADMIN_SERVERS}/${conn.id}`, data, { toast: false }) :
        await api.post(ADMIN_SERVERS, data, { toast: false });
      close();
      showToast(t('Server “{name}” saved', { name: saved.name }), { type: 'success' });
      await tree.reload();
      tree.select(serverNodeId(saved.id), { focus: true });
    } catch (err) {
      if (err instanceof ApiError && err.status === 422) {
        showFieldErrors(err.fields);
        showStatus('error', t('Please check your input.'));
      } else {
        showStatus('error', err.message, errorText(err, false));
      }
    } finally {
      setBusy(false);
    }
  };

  const { footer } = openDialog({
    title: editing ? t('Edit server “{name}”', { name: conn.name }) : t('Add server'),
    body,
    form: true,
    className: 'dialog-server',
    buttons: [
      { label: t('Test connection'), action: test },
      { label: t('Cancel') },
      { label: t('Save'), variant: 'primary', type: 'submit', action: save },
    ],
  });
  (editing ? inputs.password : inputs.name).focus();
}

function errorText(err, includeMessage = true) {
  const parts = [];
  if (includeMessage) parts.push(err.message);
  if (err.detail) parts.push(err.detail);
  return parts.join('\n') || null;
}

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Roles: create, change, rename, memberships and drop (server level DDL, see
// Service::DDL::Role). Statements run on the server's maintenance database;
// passwords are never shown (the backend masks them as PASSWORD '***').

import { api } from './api.js';
import { confirmDropDialog, ddlPath, nodeId, openObjectDialog, roleOptions } from './ddl.js';
import { h } from './dom.js';
import { formatNumber } from './format.js';
import { t, tn } from './i18n.js';

/** Role attributes: field, label, PostgreSQL default of CREATE ROLE. */
const ATTRIBUTES = [
  ['login', t('Can log in (LOGIN)'), false],
  ['superuser', t('Superuser (SUPERUSER)'), false],
  ['createdb', t('Can create databases (CREATEDB)'), false],
  ['createrole', t('Can create roles (CREATEROLE)'), false],
  ['inherit', t('Inherits privileges of its groups (INHERIT)'), true],
  ['replication', t('Replication (REPLICATION)'), false],
  ['bypassrls', t('Bypasses row level security (BYPASSRLS)'), false],
];

const serverContext = (connId, maintenanceDb) => ({ connId, dbname: maintenanceDb, level: 'server' });
const roleNodeId = (connId, name) => nodeId('conn', connId, 'role', name);
const rolesFolderId = (serverNodeId) => `${serverNodeId}/folder/roles`;
const choices = (names) => async () => names.map((name) => [name, name]);

/** Reload the roles folder of a server and select a role in it. */
async function showRole(tree, serverNodeId, connId, name) {
  const folderId = rolesFolderId(serverNodeId);
  if (!tree.get(folderId)) {
    await tree.refresh(serverNodeId);
    await tree.expand(serverNodeId);
  }
  await tree.refresh(folderId);
  if (!name) return;
  await tree.expand(folderId);
  tree.select(roleNodeId(connId, name), { focus: true });
}

const passwordField = (hint) => ({
  name: 'password',
  label: t('Password'),
  type: 'password',
  hint: hint ?? t('Sent to PostgreSQL as SCRAM-SHA-256 hash (ASCII passwords) and never shown or logged.'),
});

const limitFields = () => [
  { name: 'connection_limit', label: t('Connection limit'), type: 'number', min: '-1', placeholder: t('unlimited') },
  { name: 'valid_until', label: t('Password valid until'), placeholder: 'YYYY-MM-DD HH:MM', hint: t('Empty: forever.') },
];

/** Membership checkboxes for the create dialog: a custom field with value() → names. */
function membershipField(context) {
  return {
    name: 'member_of',
    label: t('Member of'),
    type: 'custom',
    create: () => {
      const element = h('fieldset', { class: 'ddl-checklist' }, h('legend', { text: t('Member of') }));
      const boxes = [];
      roleOptions(context)
        .then((options) => {
          for (const [name] of options) {
            const box = h('input', { type: 'checkbox', value: name });
            boxes.push(box);
            element.append(h('label', { class: 'checkbox' }, box, h('span', { text: name })));
          }
          if (!options.length) element.append(h('p', { class: 'field-hint', text: t('No other roles.') }));
        })
        .catch(() => {});
      return { element, value: () => boxes.filter((box) => box.checked).map((box) => box.value) };
    },
  };
}

/**
 * @param {{conn: {id: number, name: string, maintenance_db: string}, serverNodeId: string, tree: object, login?: boolean}} spec
 */
export function createRole({ conn, serverNodeId, tree, login = true }) {
  const context = serverContext(conn.id, conn.maintenance_db);
  const fields = [
    { name: 'name', label: t('Name'), required: true, maxlength: '63' },
    ...(login ? [passwordField()] : []),
    ...ATTRIBUTES.map(([name, label]) => ({ name, label, type: 'checkbox' })),
    ...(login ? limitFields() : []),
    membershipField(context),
    { name: 'comment', label: t('Comment'), type: 'textarea' },
  ];
  openObjectDialog({
    title: login ? t('Create login role on “{server}”', { server: conn.name }) : t('Create group role on “{server}”', { server: conn.name }),
    context,
    kind: 'role',
    fields,
    initial: Object.fromEntries(ATTRIBUTES.map(([name, , byDefault]) => [name, name === 'login' ? login : byDefault])),
    // Only what differs from the defaults of CREATE ROLE
    transform: (values) => {
      const result = { ...values };
      for (const [name, , byDefault] of ATTRIBUTES) {
        if (result[name] === byDefault) delete result[name];
      }
      if (!result.member_of?.length) delete result.member_of;
      return result;
    },
    successMessage: (values) => t('Role “{name}” created', { name: values.name }),
    onDone: (_result, values) => showRole(tree, serverNodeId, conn.id, values.name),
  });
}

/** Properties of a role, or undefined (api.js showed the error). */
async function properties(context, name) {
  try {
    return await api.get(ddlPath(context, 'role'), { query: { name } });
  } catch {
    return undefined;
  }
}

const names = (memberships) =>
  memberships.map((m) => (m.admin_option ? t('{name} (with ADMIN OPTION)', { name: m.name }) : m.name)).join(', ');

/**
 * Properties (or only the name) of a role.
 * @param {{node: object, tree: object, serverNodeId: string, maintenanceDb: string, renameOnly?: boolean}} spec
 */
export async function editRole({ node, tree, serverNodeId, maintenanceDb, renameOnly = false }) {
  const m = node.metadata;
  const context = serverContext(m.conn_id, maintenanceDb);
  const props = await properties(context, m.role);
  if (!props) return;
  // The role of this connection keeps its name, SUPERUSER and LOGIN
  const own = props.is_current;
  const fields = own ? [] : [{ name: 'name', label: t('Name'), required: true, maxlength: '63' }];
  if (!renameOnly) {
    fields.push(
      passwordField(t('Empty: unchanged. Sent as SCRAM-SHA-256 hash (ASCII passwords), never shown or logged.')),
      { name: 'remove_password', label: t('Remove password'), type: 'checkbox' },
      ...ATTRIBUTES.filter(([name]) => !own || (name !== 'superuser' && name !== 'login')).map(([name, label]) => ({ name, label, type: 'checkbox' })),
      ...limitFields(),
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    );
  }
  const info = renameOnly ?
    [] :
    [
      [t('Member of'), names(props.member_of) || null],
      [t('Members'), names(props.members) || null],
      [t('Open connections'), formatNumber(props.connections)],
      ...(own ? [[t('Note'), t('Gagnastjori is connected as this role.')]] : []),
    ];

  openObjectDialog({
    title: renameOnly ? t('Rename role “{name}”', { name: m.role }) : t('Role “{name}”', { name: m.role }),
    context,
    kind: 'role',
    info,
    fields,
    initial: {
      name: props.name,
      ...Object.fromEntries(ATTRIBUTES.map(([name]) => [name, props[name]])),
      connection_limit: props.connection_limit === -1 ? '' : String(props.connection_limit),
      valid_until: props.valid_until ?? '',
      comment: props.comment ?? '',
    },
    target: { name: m.role },
    transformChanges: (changes) => {
      const result = { ...changes };
      if (result.remove_password) result.password = null;
      delete result.remove_password;
      return result;
    },
    submitLabel: renameOnly ? t('Rename') : t('Save'),
    successMessage: (values) => t('Role “{name}” saved', { name: values.name ?? m.role }),
    onDone: (_result, values) => showRole(tree, serverNodeId, m.conn_id, values.name ?? m.role),
  });
}

/** What dropping the role would leave behind or fail on (pg_shdepend). */
function dependencyWarning(props, maintenanceDb) {
  const lines = props.dependencies.flatMap((d) => {
    const vars = { database: d.database };
    const owned = d.database === null ?
      tn('Owns {n} object in a database not visible to you.', 'Owns {n} objects in a database not visible to you.', d.owned) :
      d.database ?
      tn('Owns {n} object in the database “{database}”.', 'Owns {n} objects in the database “{database}”.', d.owned, vars) :
      tn('Owns {n} shared object (database or tablespace).', 'Owns {n} shared objects (databases, tablespaces).', d.owned);
    const privileges = d.database === null ?
      tn('Has {n} privilege in a database not visible to you.', 'Has {n} privileges in a database not visible to you.', d.privileges) :
      d.database ?
      tn('Has {n} privilege in the database “{database}”.', 'Has {n} privileges in the database “{database}”.', d.privileges, vars) :
      tn('Has {n} privilege on shared objects.', 'Has {n} privileges on shared objects.', d.privileges);
    return [d.owned ? owned : null, d.privileges ? privileges : null].filter(Boolean);
  });
  if (!lines.length) return null;
  const elsewhere = props.dependencies.some((d) => d.database !== maintenanceDb);
  return [
    ...lines,
    t('Without DROP OWNED (or REASSIGN OWNED) the role cannot be dropped.'),
    ...(elsewhere ? [t('DROP OWNED and REASSIGN OWNED only affect the database “{database}”.', { database: maintenanceDb })] : []),
  ].join('\n');
}

/** @param {{node: object, tree: object, serverNodeId: string, maintenanceDb: string}} spec */
export function dropRole({ node, tree, serverNodeId, maintenanceDb }) {
  const m = node.metadata;
  const context = serverContext(m.conn_id, maintenanceDb);
  const warning = api
    .get(ddlPath(context, 'role'), { query: { name: m.role }, toast: false })
    .then((props) => dependencyWarning(props, maintenanceDb));
  confirmDropDialog({
    title: t('Delete role'),
    context,
    kind: 'role',
    target: { name: m.role },
    message: t('Really delete role “{name}”?', { name: m.role }),
    warning,
    cascade: false,
    options: [{ name: 'drop_owned', label: t('First drop its objects and privileges in “{database}” (DROP OWNED)', { database: maintenanceDb }) }],
    successMessage: t('Role “{name}” deleted', { name: m.role }),
    onDone: () => showRole(tree, serverNodeId, m.conn_id, null),
  });
}

/** Dialog for one action (grant, revoke, add_member, ...) of a role. */
function roleAction({ node, tree, serverNodeId, maintenanceDb }, { action, title, fields, submitLabel, successMessage }) {
  const m = node.metadata;
  openObjectDialog({
    title,
    context: serverContext(m.conn_id, maintenanceDb),
    kind: 'role',
    action,
    target: { name: m.role },
    fields,
    submitLabel,
    successMessage,
    onDone: () => showRole(tree, serverNodeId, m.conn_id, m.role),
  });
}

const others = (context, name) => async () => (await roleOptions(context)).filter(([role]) => role !== name);
const adminOption = { name: 'admin_option', label: t('With ADMIN OPTION (may grant the membership to others)'), type: 'checkbox' };

/** GRANT group TO role */
export function grantMembership(spec) {
  const m = spec.node.metadata;
  roleAction(spec, {
    action: 'grant',
    title: t('Add “{name}” to a group', { name: m.role }),
    fields: [
      { name: 'role', label: t('Group'), type: 'select', required: true, options: others(serverContext(m.conn_id, spec.maintenanceDb), m.role) },
      adminOption,
    ],
    submitLabel: t('Grant'),
    successMessage: (values) => t('“{name}” is now a member of “{group}”', { name: m.role, group: values.role }),
  });
}

/** REVOKE [ADMIN OPTION FOR] group FROM role */
export async function revokeMembership(spec) {
  const m = spec.node.metadata;
  const props = await properties(serverContext(m.conn_id, spec.maintenanceDb), m.role);
  if (!props) return;
  roleAction(spec, {
    action: 'revoke',
    title: t('Remove “{name}” from a group', { name: m.role }),
    fields: [
      { name: 'role', label: t('Group'), type: 'select', required: true, options: choices(props.member_of.map((g) => g.name)) },
      { name: 'admin_option_only', label: t('Only revoke the ADMIN OPTION'), type: 'checkbox' },
    ],
    submitLabel: t('Revoke'),
    successMessage: (values) => t('Membership of “{name}” in “{group}” revoked', { name: m.role, group: values.role }),
  });
}

/** GRANT role TO member */
export function addMember(spec) {
  const m = spec.node.metadata;
  roleAction(spec, {
    action: 'add_member',
    title: t('Add a member to “{name}”', { name: m.role }),
    fields: [
      { name: 'member', label: t('Member'), type: 'select', required: true, options: others(serverContext(m.conn_id, spec.maintenanceDb), m.role) },
      adminOption,
    ],
    submitLabel: t('Add'),
    successMessage: (values) => t('“{member}” is now a member of “{name}”', { member: values.member, name: m.role }),
  });
}

/** REVOKE role FROM member */
export async function removeMember(spec) {
  const m = spec.node.metadata;
  const props = await properties(serverContext(m.conn_id, spec.maintenanceDb), m.role);
  if (!props) return;
  roleAction(spec, {
    action: 'remove_member',
    title: t('Remove a member from “{name}”', { name: m.role }),
    fields: [{ name: 'member', label: t('Member'), type: 'select', required: true, options: choices(props.members.map((r) => r.name)) }],
    submitLabel: t('Remove'),
    successMessage: (values) => t('“{member}” is no longer a member of “{name}”', { member: values.member, name: m.role }),
  });
}

/** REASSIGN OWNED BY role TO new_owner (in the maintenance database) */
export function reassignOwned(spec) {
  const m = spec.node.metadata;
  roleAction(spec, {
    action: 'reassign_owned',
    title: t('Reassign objects of “{name}”', { name: m.role }),
    fields: [
      {
        name: 'new_owner',
        label: t('New owner'),
        type: 'select',
        required: true,
        options: others(serverContext(m.conn_id, spec.maintenanceDb), m.role),
        hint: t('Only objects in the database “{database}” and shared objects.', { database: spec.maintenanceDb }),
      },
    ],
    submitLabel: t('Reassign'),
    successMessage: (values) => t('Objects of “{name}” now belong to “{owner}”', { name: m.role, owner: values.new_owner }),
  });
}

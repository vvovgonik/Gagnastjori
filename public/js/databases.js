// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Databases: create, change, rename and drop (server level DDL, see
// Service::DDL::Database). Statements run on the server's maintenance
// database.

import { api } from './api.js';
import { closeTabs, confirmDropDialog, ddlPath, nodeId, openObjectDialog, roleOptions } from './ddl.js';
import { formatBytes, formatNumber } from './format.js';
import { t, tn } from './i18n.js';

const serverContext = (connId, maintenanceDb) => ({ connId, dbname: maintenanceDb, level: 'server' });
const databaseNodeId = (connId, name) => nodeId('conn', connId, 'db', name);
const choices = (values) => async () => (values ?? []).map((v) => [v, v]);

/** Reload the server node and select a database in it. */
async function showDatabase(tree, serverNodeId, connId, name) {
  await tree.refresh(serverNodeId);
  if (!name) return;
  await tree.expand(serverNodeId);
  tree.select(databaseNodeId(connId, name), { focus: true });
}

/** Table data and query tool tabs of a database. */
function closeDatabaseTabs(connId, name) {
  closeTabs(
    (tab) => tab.id.startsWith(`data:${connId}:${name}:`) || (tab.data?.tool?.connId === connId && tab.data.tool.dbname === name),
  );
}

/**
 * @param {{conn: {id: number, maintenance_db: string}, serverNodeId: string, tree: object}} spec
 */
export async function createDatabase({ conn, serverNodeId, tree }) {
  const context = serverContext(conn.id, conn.maintenance_db);
  let options;
  try {
    options = await api.get(`${ddlPath(context, 'database')}/options`);
  } catch {
    return; // api.js showed the error
  }
  const byDefault = (value) => (value ? t('(default: {value})', { value }) : t('(default)'));
  const fields = [
    { name: 'name', label: t('Name'), required: true, maxlength: '63' },
    { name: 'owner', label: t('Owner'), type: 'select', options: () => roleOptions(context), emptyLabel: t('(current user)') },
    {
      name: 'template',
      label: t('Template'),
      type: 'select',
      options: choices(options.templates),
      emptyLabel: byDefault('template1'),
      hint: t('Use template0 for an encoding or locale different from template1.'),
    },
    { name: 'encoding', label: t('Encoding'), type: 'select', options: choices(options.encodings), emptyLabel: byDefault(options.default_encoding) },
  ];
  if (options.server_version_num >= 150000) {
    fields.push({
      name: 'locale_provider',
      label: t('Locale provider'),
      type: 'select',
      options: choices(options.locale_providers),
      emptyLabel: byDefault('libc'),
    });
  }
  fields.push(
    { name: 'lc_collate', label: t('Collation (LC_COLLATE)'), type: 'select', options: choices(options.locales), emptyLabel: byDefault(options.default_locale) },
    { name: 'lc_ctype', label: t('Character classes (LC_CTYPE)'), type: 'select', options: choices(options.locales), emptyLabel: byDefault(options.default_locale) },
  );
  if (options.server_version_num >= 150000) {
    fields.push({ name: 'icu_locale', label: t('ICU locale'), placeholder: 'de-DE', hint: t('Only with the locale provider icu.') });
  }
  fields.push(
    { name: 'tablespace', label: t('Tablespace'), type: 'select', options: choices(options.tablespaces), emptyLabel: byDefault('pg_default') },
    { name: 'connection_limit', label: t('Connection limit'), type: 'number', min: '-1', placeholder: t('unlimited') },
    { name: 'comment', label: t('Comment'), type: 'textarea' },
  );

  openObjectDialog({
    title: t('Create database on “{server}”', { server: conn.name }),
    context,
    kind: 'database',
    fields,
    successMessage: (values) => t('Database “{name}” created', { name: values.name }),
    onDone: (_result, values) => showDatabase(tree, serverNodeId, conn.id, values.name),
  });
}

/**
 * Properties (or only the name) of a database.
 * @param {{node: object, tree: object, serverNodeId: string, maintenanceDb: string, renameOnly?: boolean}} spec
 */
export async function editDatabase({ node, tree, serverNodeId, maintenanceDb, renameOnly = false }) {
  const m = node.metadata;
  const context = serverContext(m.conn_id, maintenanceDb);
  let props;
  let options;
  try {
    [props, options] = await Promise.all([
      api.get(ddlPath(context, 'database'), { query: { name: m.dbname } }),
      renameOnly ? null : api.get(`${ddlPath(context, 'database')}/options`),
    ]);
  } catch {
    return;
  }
  const isMaintenance = m.dbname === maintenanceDb;
  const fields = isMaintenance ? [] : [{ name: 'name', label: t('Name'), required: true, maxlength: '63' }];
  if (!renameOnly) {
    fields.push(
      { name: 'owner', label: t('Owner'), type: 'select', required: true, options: () => roleOptions(context) },
      {
        name: 'connection_limit',
        label: t('Connection limit'),
        type: 'number',
        min: '-1',
        placeholder: t('unlimited'),
      },
      { name: 'allow_connections', label: t('Allow connections'), type: 'checkbox' },
      { name: 'is_template', label: t('Template (can be copied by anyone with CREATEDB)'), type: 'checkbox' },
    );
    if (!isMaintenance) {
      fields.push({
        name: 'tablespace',
        label: t('Tablespace'),
        type: 'select',
        required: true,
        options: choices(options.tablespaces),
        hint: t('Moving copies all data; nobody may be connected meanwhile.'),
      });
    }
    fields.push({ name: 'comment', label: t('Comment'), type: 'textarea' });
  }
  const info = renameOnly ?
    [] :
    [
        [t('Encoding'), props.encoding],
        [t('Collation (LC_COLLATE)'), props.lc_collate],
        [t('Character classes (LC_CTYPE)'), props.lc_ctype],
        [t('Locale provider'), props.locale_provider],
        [t('Size'), props.size_bytes === null ? null : formatBytes(props.size_bytes)],
        [t('Other connections'), formatNumber(props.connections)],
      ];

  openObjectDialog({
    title: renameOnly ? t('Rename database “{name}”', { name: m.dbname }) : t('Database “{name}”', { name: m.dbname }),
    context,
    kind: 'database',
    info,
    fields,
    initial: {
      name: props.name,
      owner: props.owner,
      connection_limit: props.connection_limit === -1 ? '' : String(props.connection_limit),
      allow_connections: props.allow_connections,
      is_template: props.is_template,
      tablespace: props.tablespace,
      comment: props.comment ?? '',
    },
    target: { name: m.dbname },
    submitLabel: renameOnly ? t('Rename') : t('Save'),
    successMessage: (values) => t('Database “{name}” saved', { name: values.name ?? m.dbname }),
    onDone: (_result, values) => {
      const name = values.name ?? m.dbname;
      if (name !== m.dbname) closeDatabaseTabs(m.conn_id, m.dbname);
      showDatabase(tree, serverNodeId, m.conn_id, name);
    },
  });
}

/** @param {{node: object, tree: object, serverNodeId: string, maintenanceDb: string}} spec */
export function dropDatabase({ node, tree, serverNodeId, maintenanceDb }) {
  const m = node.metadata;
  const context = serverContext(m.conn_id, maintenanceDb);
  const warning = api
    .get(ddlPath(context, 'database'), { query: { name: m.dbname }, toast: false })
    .then((props) =>
      props.connections ?
        tn(
            '{n} other connection is open. Without WITH (FORCE) the database cannot be dropped.',
            '{n} other connections are open. Without WITH (FORCE) the database cannot be dropped.',
            props.connections,
          ) :
        null,
    );
  confirmDropDialog({
    title: t('Delete database'),
    context,
    kind: 'database',
    target: { name: m.dbname },
    message: t('Really delete database “{name}” with all its data? This cannot be undone.', { name: m.dbname }),
    warning,
    cascade: false,
    options: [{ name: 'force', label: t('Terminate other connections first (WITH FORCE)') }],
    confirmName: m.dbname,
    successMessage: t('Database “{name}” deleted', { name: m.dbname }),
    onDone: () => {
      closeDatabaseTabs(m.conn_id, m.dbname);
      showDatabase(tree, serverNodeId, m.conn_id, null);
    },
  });
}

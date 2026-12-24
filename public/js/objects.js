// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Object tree below a server: databases and roles, the databases' extensions, schemas, relations,
// sequences, functions and procedures, types and domains,
// the columns, indexes, constraints and partitions of relations
// (lazy-loaded per level).

import { api } from './api.js';
import { loadProfilePermissions } from './auth.js';
import { serverNodeId } from './connections.js';
import { dropDatabase, editDatabase } from './databases.js';
import { createExtension, dropExtension, editExtension } from './extensions.js';
import { addMember, createRole, dropRole, editRole, grantMembership, reassignOwned, removeMember, revokeMembership } from './roles.js';
import { createRoutine, dropRoutine, editDefinition, editRoutine, openDefinition } from './functions.js';
import {
  addColumn,
  addConstraint,
  createIndex,
  dropColumn,
  dropConstraint,
  dropIndex,
  editColumn,
  editConstraint,
  editIndex,
  reindex,
  clusterIndex,
  validateConstraint,
} from './structure.js';
import { openRewrite } from './rewrite.js';
import { createSequence, dropSequence, editSequence, restartSequence, setSequenceValue } from './sequences.js';
import { createTable, dropTable, editTable, truncateTable } from './tables.js';
import { createTrigger, disableTrigger, dropTrigger, editTrigger, enableTrigger, enabledLabel } from './triggers.js';
import {
  addAttribute,
  addDomainConstraint,
  addEnumValue,
  createType,
  dropAttribute,
  dropDomainConstraint,
  dropType,
  editType,
  renameAttribute,
  renameDomainConstraint,
  renameEnumValue,
  TYPE_KIND_LABEL,
  validateDomainConstraint,
} from './types.js';
import { createView, dropView, editView, refreshMatview } from './views.js';
import { closeTabs, confirmDropDialog, databasePath, definitionText, nodeId, openObjectDialog, roleOptions } from './ddl.js';
import { maintenanceItems, reindexSystemItem } from './maintenance.js';
import { openIndexOverview } from './index-overview.js';
import { openMaintenanceStatus } from './maintenance-status.js';
import { indexStatus } from './index-status.js';
import { isAlarming } from './wraparound-data.js';
import { formatBytes, formatCount } from './format.js';
import { registerNodeType } from './tree.js';
import { hasAction, runAction } from './workspace.js';
import { t, tn } from './i18n.js';

// A routine body is arbitrary SQL: writing one needs query.run as well (#150)
const ROUTINE_CREATE = ['ddl.create', 'query.run'];

const enc = encodeURIComponent;

const RELATION_GROUPS = [
  { key: 'tables', label: t('Tables'), types: ['table', 'partitioned_table'] },
  { key: 'views', label: t('Views'), types: ['view'] },
  { key: 'matviews', label: t('Materialized views'), types: ['materialized_view'] },
  { key: 'sequences', label: t('Sequences'), types: ['sequence'] },
];

const ROUTINE_GROUPS = [
  { key: 'functions', label: t('Functions'), types: ['function'] },
  { key: 'procedures', label: t('Procedures'), types: ['procedure'] },
];

const TYPE_GROUPS = [
  { key: 'types', label: t('Types'), types: ['type'] },
  { key: 'domains', label: t('Domains'), types: ['domain'] },
];

const RELATION_LABEL = {
  table: t('Table'),
  partitioned_table: t('Partitioned table'),
  view: t('View'),
  materialized_view: t('Materialized view'),
  sequence: t('Sequence'),
};

const CONSTRAINT_LABEL = {
  primary_key: 'PK',
  unique: 'UNIQUE',
  foreign_key: 'FK',
  check: 'CHECK',
  exclusion: 'EXCLUDE',
  trigger: 'TRIGGER',
  not_null: 'NOT NULL',
};

const dbPath = (m) => `/api/connections/${m.conn_id}/db/${enc(m.dbname)}`;
const tablePath = (m) => `${dbPath(m)}/tables/${enc(m.schema)}/${enc(m.table)}`;
const lines = (...parts) => parts.filter(Boolean).join('\n');

/** First call answers from the prefetched list, later calls (refresh) reload. */
function cachedThenFresh(initial, reload) {
  let first = true;
  return async () => {
    if (first) {
      first = false;
      return initial;
    }
    return reload();
  };
}

/** Folder node: children come from metadata.load() */
function folder(parentId, key, label, load, { count, context } = {}) {
  return {
    id: `${parentId}/folder/${key}`,
    label,
    type: 'folder',
    has_children: count === undefined ? true : count > 0,
    metadata: { load, badge: count === undefined ? null : String(count), context },
  };
}

function queryToolItem(m) {
  return hasAction('query-tool', { connId: m.conn_id, dbname: m.dbname }) ?
    [{ label: t('Query tool'), action: () => runAction('query-tool', { connId: m.conn_id, dbname: m.dbname }) }] :
    [];
}

/** "PSQL terminal" entry (only when terminal.enabled is set and the user may use it). */
function terminalItem(m) {
  return hasAction('terminal', { connId: m.conn_id }) ?
    [{ label: t('PSQL terminal'), action: () => runAction('terminal', { connId: m.conn_id, dbname: m.dbname }) }] :
    [];
}

/** "ERD" entry: diagram of a database (all schemas), a schema or around a table. */
function erdItem(label, context) {
  return hasAction('erd', context) ? [{ label, action: () => runAction('erd', context) }] : [];
}

function refreshItem(node, tree) {
  return { label: t('Refresh'), action: () => tree.refresh(node.id) };
}

function decorateDatabase(node) {
  const m = node.metadata;
  const alarming = isAlarming(m.wraparound_level);
  m.badge = alarming ? `⚠ ${t('Wraparound')}` : formatBytes(m.size_bytes);
  node.className = alarming ? 'tree-alert' : '';
  m.title = lines(
    node.label,
    m.owner && t('Owner: {owner}', { owner: m.owner }),
    m.encoding && t('Encoding: {encoding}', { encoding: m.encoding }),
    m.size_bytes !== null && t('Size: {size}', { size: formatBytes(m.size_bytes) }),
    !m.allow_connections && t('Connections not allowed'),
    m.allow_connections && !m.can_connect && t('No CONNECT privilege'),
    m.comment,
    alarming && t('Transaction ID wraparound is near (XID age {xid}, MultiXact age {mxid}) – see the server monitor.', { xid: formatCount(m.xid_age), mxid: formatCount(m.mxid_age) }),
  );
  return node;
}

function decorateRole(node) {
  const m = node.metadata;
  m.badge = m.is_superuser ? 'SUPERUSER' : null;
  m.title = lines(
    node.label,
    m.can_login ? t('Login role') : t('Group role (no LOGIN)'),
    m.is_superuser && t('Superuser'),
    m.member_of.length && t('Member of: {groups}', { groups: m.member_of.join(', ') }),
    m.connection_limit >= 0 && t('Connection limit: {limit}', { limit: m.connection_limit }),
    m.valid_until && t('Password valid until: {date}', { date: m.valid_until }),
    m.is_current && t('Gagnastjori is connected as this role'),
    m.comment,
  );
  return node;
}

/** Spec of the role dialogs: the server node knows the maintenance database. */
function roleSpec(node, tree) {
  const serverId = serverNodeId(node.metadata.conn_id);
  return { node, tree, serverNodeId: serverId, maintenanceDb: tree.get(serverId)?.metadata?.connection?.maintenance_db };
}

function createRoleItems(conn, serverId, tree) {
  return [
    { label: t('Create login role …'), perm: 'role.manage', action: () => createRole({ conn, serverNodeId: serverId, tree, login: true }) },
    { label: t('Create group role …'), perm: 'role.manage', action: () => createRole({ conn, serverNodeId: serverId, tree, login: false }) },
  ];
}

function roleMenu(node, tree) {
  const spec = roleSpec(node, tree);
  const m = node.metadata;
  return [
    { label: t('Properties …'), action: () => editRole(spec) },
    ...(m.is_current ? [] : [{ label: t('Rename …'), perm: 'role.manage', action: () => editRole({ ...spec, renameOnly: true }) }]),
    '-',
    { label: t('Add to group …'), perm: 'role.manage', action: () => grantMembership(spec) },
    ...(m.member_of.length ? [{ label: t('Remove from group …'), perm: 'role.manage', action: () => revokeMembership(spec) }] : []),
    { label: t('Add member …'), perm: 'role.manage', action: () => addMember(spec) },
    { label: t('Remove member …'), perm: 'role.manage', action: () => removeMember(spec) },
    '-',
    { label: t('Reassign owned objects …'), perm: 'role.manage', action: () => reassignOwned(spec) },
    ...(m.is_current ? [] : [{ label: t('Delete …'), perm: 'role.manage', danger: true, action: () => dropRole(spec) }]),
  ];
}

function decorateRelation(node) {
  const m = node.metadata;
  const isTable = node.type === 'table' || node.type === 'partitioned_table';
  m.badge = isTable && m.estimated_rows !== null ? `≈ ${formatCount(m.estimated_rows)}` : null;
  m.title = lines(
    `${RELATION_LABEL[node.type] ?? node.type} ${m.schema}.${node.label}`,
    m.owner && t('Owner: {owner}', { owner: m.owner }),
    isTable && m.estimated_rows !== null && t('Rows (estimated): {count}', { count: formatCount(m.estimated_rows) }),
    isTable && t('Size: {size}', { size: formatBytes(m.total_bytes) }),
    m.partition_bound && t('Partition: {bound}', { bound: m.partition_bound }),
    m.comment,
  );
  return node;
}

function decorateExtension(node) {
  const m = node.metadata;
  m.badge = m.version;
  m.title = lines(
    t('Extension {name} {version}', { name: node.label, version: m.version }),
    t('Schema: {schema}', { schema: m.schema }),
    m.default_version && m.default_version !== m.version && t('Version {version} available', { version: m.default_version }),
    m.comment,
  );
  return node;
}

const ROUTINE_BADGE = { aggregate: 'AGG', window: 'WINDOW' };

function decorateRoutine(node) {
  const m = node.metadata;
  m.badge = ROUTINE_BADGE[m.kind] ?? m.language;
  m.title = lines(
    `${m.schema}.${node.label}`,
    m.returns && t('Returns: {type}', { type: m.returns }),
    t('Language: {language}', { language: m.language }),
    m.owner && t('Owner: {owner}', { owner: m.owner }),
    m.comment,
  );
  return node;
}

function routineMenu(node, tree) {
  const m = node.metadata;
  const hasDefinition = m.kind !== 'aggregate';
  return [
    ...(hasDefinition && hasAction('query-tool', { connId: m.conn_id, dbname: m.dbname }) ? [{ label: t('Open definition in query tool'), action: () => openDefinition({ node }) }] : []),
    ...(isSystemSchema(m.schema) ?
      [] :
      [
          '-',
          ...(hasDefinition ? [{ label: t('Edit definition …'), perm: ['ddl.alter', 'query.run'], action: () => editDefinition({ node }) }] : []),
          { label: t('Properties …'), action: () => editRoutine({ node }) },
          { label: t('Rename …'), perm: 'ddl.alter', action: () => editRoutine({ node, renameOnly: true }) },
          { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropRoutine({ node }) },
        ]),
    '-',
    refreshItem(node, tree),
  ];
}

const TYPE_BADGE = { enum: 'ENUM', composite: 'ROW', range: 'RANGE' };

function decorateType(node) {
  const m = node.metadata;
  m.badge = m.kind === 'domain' ? m.base_type : TYPE_BADGE[m.kind];
  m.title = lines(
    `${TYPE_KIND_LABEL[m.kind] ?? m.kind} ${m.schema}.${node.label}`,
    m.kind === 'enum' && t('Values: {values}', { values: (m.values ?? []).join(', ') || '–' }),
    m.kind === 'composite' && tn('{n} attribute', '{n} attributes', m.attributes ?? 0),
    m.kind === 'range' && t('Subtype: {type}', { type: m.base_type }),
    m.kind === 'domain' && t('Base type: {type}', { type: `${m.base_type}${m.not_null ? ' NOT NULL' : ''}` }),
    m.owner && t('Owner: {owner}', { owner: m.owner }),
    m.comment,
  );
  return node;
}

function typeMenu(node, tree) {
  const m = node.metadata;
  const kindItems = {
    enum: [
      { label: t('Add value …'), perm: 'ddl.action', action: () => addEnumValue({ node }) },
      { label: t('Rename value …'), perm: 'ddl.action', action: () => renameEnumValue({ node }) },
    ],
    composite: [
      { label: t('Add attribute …'), perm: 'ddl.action', action: () => addAttribute({ node }) },
      { label: t('Rename attribute …'), perm: 'ddl.action', action: () => renameAttribute({ node }) },
      { label: t('Remove attribute …'), perm: 'ddl.action', action: () => dropAttribute({ node }) },
    ],
    domain: [
      { label: t('Add CHECK constraint …'), perm: 'ddl.action', action: () => addDomainConstraint({ node }) },
      { label: t('Validate constraint …'), perm: 'ddl.action', action: () => validateDomainConstraint({ node }) },
      { label: t('Rename constraint …'), perm: 'ddl.action', action: () => renameDomainConstraint({ node }) },
      { label: t('Remove constraint …'), perm: 'ddl.action', action: () => dropDomainConstraint({ node }) },
    ],
  };
  return [
    ...(isSystemSchema(m.schema) ?
      [] :
      [
          { label: t('Properties …'), action: () => editType({ node }) },
          ...(kindItems[m.kind] ? ['-', ...kindItems[m.kind]] : []),
          '-',
          { label: t('Rename …'), perm: 'ddl.alter', action: () => editType({ node, renameOnly: true }) },
          { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropType({ node }) },
          '-',
        ]),
    refreshItem(node, tree),
  ];
}

function createTypeItems(m, kinds = ['enum', 'composite', 'range', 'domain']) {
  const labels = {
    enum: t('Create enum type …'),
    composite: t('Create composite type …'),
    range: t('Create range type …'),
    domain: t('Create domain …'),
  };
  return kinds.map((kind) => ({ label: labels[kind], perm: 'ddl.create', action: () => createType({ m, kind }) }));
}

function extensionMenu(node, tree) {
  return [
    { label: t('Properties …'), action: () => editExtension({ node }) },
    { label: t('Remove …'), perm: 'ddl.drop', danger: true, action: () => dropExtension({ node }) },
    '-',
    refreshItem(node, tree),
  ];
}

function decorateColumn(node) {
  const m = node.metadata;
  m.badge = m.data_type;
  node.className = m.is_primary_key ? 'tree-pk' : '';
  m.title = lines(
    `${node.label} ${m.data_type}${m.nullable ? '' : ' NOT NULL'}`,
    m.is_primary_key && t('Primary key'),
    m.is_identity && t('Identity'),
    m.is_generated && t('Generated'),
    m.default_value && t('Default: {value}', { value: m.default_value }),
    m.comment,
  );
  return node;
}

function decorateIndex(node) {
  const m = node.metadata;
  const state = indexStatus({ ...m, name: node.label });
  m.badge = state === 'leftover' ? t('LEFTOVER') : state === 'invalid' ? t('INVALID') : m.is_primary ? 'PK' : m.is_unique ? 'UNIQUE' : m.method;
  if (m.is_clustered && state === 'valid') m.badge = m.is_primary ? 'PK CLUSTER' : 'CLUSTER'; // the method stays in the tooltip
  node.className = state === 'leftover' || state === 'invalid' ? 'tree-invalid' : '';
  m.title = lines(
    m.definition,
    t('Size: {size}', { size: formatBytes(m.size_bytes) }),
    state === 'invalid' && t('INVALID – not used for queries; rebuild or delete it'),
    state === 'leftover' && t('Leftover of a failed REINDEX CONCURRENTLY – delete it'),
    m.is_clustered && t('Clustering index of the table (CLUSTER / REPACK USING INDEX)'),
  );
  return node;
}

function decorateConstraint(node) {
  const m = node.metadata;
  m.badge = CONSTRAINT_LABEL[m.kind] ?? m.kind;
  m.title = lines(definitionText(m), m.deferrable && 'DEFERRABLE', !m.validated && 'NOT VALID', m.comment);
  return node;
}

function decorateTrigger(node) {
  const m = node.metadata;
  const disabled = m.enabled === 'disabled';
  m.badge = disabled ? t('off') : m.enabled === 'origin' ? null : m.enabled.toUpperCase(); // REPLICA, ALWAYS
  node.className = disabled ? 'tree-disabled' : '';
  m.title = lines(definitionText(m), enabledLabel(m.enabled), m.inherited && t('Cloned from the partitioned table'), m.comment);
  return node;
}

function relationChildren(node) {
  const m = node.metadata;
  // Children and folders know their table (for the structure dialogs)
  const rel = {
    ...m,
    nodeId: node.id,
    type: node.type,
    editable: isEditableTable(node),
    triggers: !isSystemSchema(m.schema) && ['table', 'partitioned_table', 'view'].includes(node.type),
  };
  const withRelation = (child) => ({ ...child, metadata: { ...child.metadata, relation: rel } });
  const load = (what, decorate) => async () =>
    (await api.get(`${tablePath(m)}/${what}`, { toast: false })).map((child) => decorate(withRelation(child)));
  const context = (group) => ({ group, relation: rel });
  const folders = [folder(node.id, 'columns', t('Columns'), load('columns', decorateColumn), { context: context('columns') })];
  if (node.type !== 'view')
    folders.push(folder(node.id, 'indexes', t('Indexes'), load('indexes', decorateIndex), { context: context('indexes') }));
  if (node.type === 'table' || node.type === 'partitioned_table')
    folders.push(folder(node.id, 'constraints', t('Constraints'), load('constraints', decorateConstraint), { context: context('constraints') }));
  if (['table', 'partitioned_table', 'view'].includes(node.type))
    folders.push(folder(node.id, 'triggers', t('Triggers'), load('triggers', decorateTrigger), { context: context('triggers') }));
  if (node.type === 'partitioned_table')
    folders.push(folder(node.id, 'partitions', t('Partitions'), load('partitions', decorateRelation)));
  return folders;
}

function relationMenu(node, tree) {
  const m = node.metadata;
  const items = [];
  if (hasAction('table-data', { connId: m.conn_id, dbname: m.dbname }))
    items.push({
      label: t('View data'),
      action: () => runAction('table-data', { connId: m.conn_id, dbname: m.dbname, schema: m.schema, table: m.table, kind: node.type }),
    });
  items.push(...queryToolItem(m));
  if (node.type === 'table' || node.type === 'partitioned_table') {
    items.push(...erdItem(t('ERD with neighbour tables'), { connId: m.conn_id, dbname: m.dbname, schema: m.schema, table: m.table }));
  }
  if ((node.type === 'view' || node.type === 'materialized_view') && !isSystemSchema(m.schema)) {
    items.push(
      '-',
      { label: t('Properties …'), action: () => editView({ node }) },
      { label: t('Rename …'), perm: 'ddl.alter', action: () => editView({ node, renameOnly: true }) },
      ...(node.type === 'materialized_view' ? [{ label: t('Refresh …'), perm: 'ddl.action', action: () => refreshMatview({ node }) }] : []),
      { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropView({ node }) },
    );
  }
  if ((node.type === 'table' || node.type === 'partitioned_table') && !isSystemSchema(m.schema)) {
    items.push(
      '-',
      { label: t('Properties …'), action: () => editTable({ node, tree }) },
      { label: t('Rename …'), perm: 'ddl.alter', action: () => editTable({ node, tree, renameOnly: true }) },
      { label: t('Empty …'), perm: 'ddl.action', danger: true, action: () => truncateTable({ node, tree }) },
      { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropTable({ node, tree }) },
    );
  }
  if (['table', 'partitioned_table', 'materialized_view'].includes(node.type)) {
    items.push(
      '-',
      ...maintenanceItems(dbContext(m), { tables: [[m.schema, m.table]] }, t('Table {name}', { name: `${m.schema}.${m.table}` })),
      { label: t('Rewrite table …'), perm: 'maintenance.run', action: () => openRewrite({ context: dbContext(m), schema: m.schema, table: m.table, kind: node.type, onDone: () => tree.refresh(node.id) }) },
    );
  }
  items.push('-', refreshItem(node, tree));
  return items;
}

const dbContext = (m) => ({ connId: m.conn_id, dbname: m.dbname });

function maintenanceStatusItem(context, schema) {
  return { label: t('Maintenance status'), perm: 'maintenance.view', action: () => openMaintenanceStatus(context, schema) };
}

function indexOverviewItem(context, schema, label) {
  return { label: t('Index overview …'), perm: 'maintenance.view', action: () => openIndexOverview(context, schema, label) };
}

const isSystemSchema = (name) => /^(pg_|information_schema$)/u.test(name);

/** Ordinary or partitioned table outside the system schemas. */
function isEditableTable(node) {
  return (node.type === 'table' || node.type === 'partitioned_table') && !isSystemSchema(node.metadata.schema);
}

// Menus of the structure nodes below a table (columns, constraints, indexes)
function columnMenu(node, tree) {
  if (!node.metadata.relation?.editable) return [];
  return [
    { label: t('Properties …'), action: () => editColumn({ node, tree }) },
    { label: t('Rename …'), perm: 'ddl.alter', action: () => editColumn({ node, tree, renameOnly: true }) },
    { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropColumn({ node, tree }) },
  ];
}

function constraintMenu(node, tree) {
  if (!node.metadata.relation?.editable || node.metadata.kind === 'not_null') return [];
  return [
    { label: t('Properties …'), action: () => editConstraint({ node, tree }) },
    ...(node.metadata.validated ? [] : [{ label: t('Validate …'), perm: 'ddl.action', action: () => validateConstraint({ node, tree }) }]),
    { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropConstraint({ node, tree }) },
  ];
}

function indexMenu(node, tree) {
  if (!node.metadata.relation?.editable && node.metadata.relation?.type !== 'materialized_view') return [];
  const leftover = indexStatus({ ...node.metadata, name: node.label }) === 'leftover';
  return [
    { label: t('Properties …'), action: () => editIndex({ node, tree }) },
    ...(leftover ? [] : [{ label: t('Rebuild …'), perm: 'ddl.action', action: () => reindex({ node, tree }) }]),
    ...(leftover || !node.metadata.is_valid ?
      [] :
      [{ label: node.metadata.is_clustered ? t('Remove clustering index …') : t('Set as clustering index …'), action: () => clusterIndex({ node, tree }) }]),
    { label: leftover ? t('Delete leftover …') : t('Delete …'), danger: true, action: () => dropIndex({ node, tree }) },
  ];
}

function triggerMenu(node, tree) {
  const m = node.metadata;
  if (!m.relation?.triggers) return [];
  // Views cannot enable/disable triggers (ALTER TABLE only for tables)
  const switchable = m.relation.type !== 'view';
  return [
    { label: t('Properties …'), action: () => editTrigger({ node, tree }) },
    { label: t('Rename …'), perm: 'ddl.alter', action: () => editTrigger({ node, tree, renameOnly: true }) },
    ...(!switchable ?
      [] :
      m.enabled === 'disabled' ?
        [{ label: t('Enable …'), perm: 'ddl.action', action: () => enableTrigger({ node, tree }) }] :
        [
            { label: t('Disable …'), perm: 'ddl.action', action: () => disableTrigger({ node, tree }) },
            { label: t('Change firing …'), perm: 'ddl.action', action: () => enableTrigger({ node, tree, mode: m.enabled }) },
          ]),
    { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropTrigger({ node, tree }) },
  ];
}

// "Add ..." entries of the folders below a table
function structureFolderItems(node, tree) {
  const { group, relation: rel } = node.metadata.context ?? {};
  if (!rel) return [];
  if (group === 'columns' && rel.editable) return [{ label: t('Add column …'), perm: 'ddl.create', action: () => addColumn({ rel, tree }) }];
  if (group === 'constraints' && rel.editable) return [{ label: t('Add constraint …'), perm: 'ddl.create', action: () => addConstraint({ rel, tree }) }];
  if (group === 'triggers' && rel.triggers) return [{ label: t('Create trigger …'), perm: 'ddl.create', action: () => createTrigger({ rel, tree }) }];
  if (group === 'indexes' && (rel.editable || rel.type === 'materialized_view')) {
    return [{ label: t('Create index …'), perm: 'ddl.create', action: () => createIndex({ rel, tree }) }];
  }
  return [];
}

function sequenceMenu(node, tree) {
  const m = node.metadata;
  return [
    ...queryToolItem(m),
    ...(isSystemSchema(m.schema) ?
      [] :
      [
          '-',
          { label: t('Properties …'), action: () => editSequence({ node }) },
          { label: t('Rename …'), perm: 'ddl.alter', action: () => editSequence({ node, renameOnly: true }) },
          { label: t('Set value …'), perm: 'ddl.action', action: () => setSequenceValue({ node }) },
          { label: t('Restart …'), perm: 'ddl.action', action: () => restartSequence({ node }) },
          { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropSequence({ node }) },
        ]),
    '-',
    refreshItem(node, tree),
  ];
}

function relationActivate(node, tree) {
  const m = node.metadata;
  if (hasAction('table-data', { connId: m.conn_id, dbname: m.dbname }))
    runAction('table-data', { connId: m.conn_id, dbname: m.dbname, schema: m.schema, table: m.table, kind: node.type });
  else tree.toggle(node.id);
}

// ---- Schemas: create, change, drop -----------------------------------------

const schemaContext = (m) => ({ connId: m.conn_id, dbname: m.dbname });
const databaseNodeId = (m) => nodeId('conn', m.conn_id, 'db', m.dbname);
const schemaNodeId = (m, name) => nodeId('conn', m.conn_id, 'db', m.dbname, 'schema', name);
// Table data tabs of a schema (see grid.js)
const schemaTabPrefix = (m, name) => `data:${m.conn_id}:${m.dbname}:${name}:`;

/** Reload the database node and select a schema in it. */
async function showSchema(tree, m, name) {
  const dbId = databaseNodeId(m);
  await tree.refresh(dbId);
  if (!name) return;
  await tree.expand(dbId);
  tree.select(schemaNodeId(m, name), { focus: true });
}

function createSchema(node, tree) {
  const m = node.metadata;
  const context = schemaContext(m);
  openObjectDialog({
    title: t('Create schema in “{database}”', { database: m.dbname }),
    context,
    kind: 'schema',
    fields: [
      { name: 'name', label: t('Name'), required: true, maxlength: '63' },
      {
        name: 'owner',
        label: t('Owner'),
        type: 'select',
        options: () => roleOptions(context),
        emptyLabel: t('(current user)'),
      },
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    ],
    successMessage: (values) => t('Schema “{name}” created', { name: values.name }),
    onDone: (_result, values) => showSchema(tree, m, values.name),
  });
}

async function editSchema(node, tree, { renameOnly = false } = {}) {
  const m = node.metadata;
  const context = schemaContext(m);
  let current = { name: m.schema, owner: m.owner, comment: m.comment };
  try {
    current = await api.get(`${databasePath(context)}/ddl/schema`, { query: { name: m.schema }, toast: false });
  } catch {
    // fall back to the tree's metadata
  }
  const fields = [{ name: 'name', label: t('Name'), required: true, maxlength: '63' }];
  if (!renameOnly) {
    fields.push(
      { name: 'owner', label: t('Owner'), type: 'select', required: true, options: () => roleOptions(context) },
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    );
  }
  openObjectDialog({
    title: renameOnly ? t('Rename schema “{name}”', { name: m.schema }) : t('Schema “{name}”', { name: m.schema }),
    context,
    kind: 'schema',
    fields,
    initial: { name: current.name, owner: current.owner ?? '', comment: current.comment ?? '' },
    target: { name: m.schema },
    submitLabel: renameOnly ? t('Rename') : t('Save'),
    successMessage: (values) => t('Schema “{name}” saved', { name: values.name }),
    onDone: (_result, values) => {
      if (values.name !== m.schema) closeTabs(schemaTabPrefix(m, m.schema));
      showSchema(tree, m, values.name);
    },
  });
}

/** "2 tables, 1 view" - what CASCADE would drop as well. */
function objectSummary(objects) {
  return [
    [objects.tables, tn('{n} table', '{n} tables', objects.tables)],
    [objects.views, tn('{n} view', '{n} views', objects.views)],
    [objects.materialized_views, tn('{n} materialized view', '{n} materialized views', objects.materialized_views)],
    [objects.sequences, tn('{n} sequence', '{n} sequences', objects.sequences)],
    [objects.functions, tn('{n} function', '{n} functions', objects.functions)],
    [objects.types, tn('{n} type', '{n} types', objects.types)],
  ]
    .filter(([count]) => count > 0)
    .map(([, text]) => text)
    .join(', ');
}

function dropSchema(node, tree) {
  const m = node.metadata;
  const context = schemaContext(m);
  const warning = api
    .get(`${databasePath(context)}/ddl/schema`, { query: { name: m.schema }, toast: false })
    .then((properties) => {
      const summary = objectSummary(properties.objects);
      return summary ? t('The schema contains {objects}. Without CASCADE it cannot be dropped.', { objects: summary }) : null;
    });
  confirmDropDialog({
    title: t('Delete schema'),
    context,
    kind: 'schema',
    target: { name: m.schema },
    message: t('Really delete schema “{name}” in database “{database}”?', { name: m.schema, database: m.dbname }),
    warning,
    successMessage: t('Schema “{name}” deleted', { name: m.schema }),
    onDone: () => {
      closeTabs(schemaTabPrefix(m, m.schema));
      showSchema(tree, m, null);
    },
  });
}

export function initObjectTree() {
  registerNodeType('server', {
    children: async (node, tree) => {
      const conn = node.metadata.connection;
      const databases = await api.get(`/api/connections/${conn.id}/databases`, { toast: false });
      // Menus of this server and its databases show only what the user may use
      await loadProfilePermissions(conn.id);
      // the server shows when one of its databases nears wraparound
      tree.items.get(node.id)?.li.classList.toggle('tree-alert', databases.some((db) => isAlarming(db.metadata.wraparound_level)));
      // One request after the other: they share the session's connection
      const fetchRoles = async () => (await api.get(`/api/connections/${conn.id}/tree/roles`, { toast: false })).map(decorateRole);
      const roles = await fetchRoles();
      return [
        ...databases.map(decorateDatabase),
        folder(node.id, 'roles', t('Roles'), cachedThenFresh(roles, fetchRoles), {
          count: roles.length,
          context: { group: 'roles', conn, serverNodeId: node.id },
        }),
      ];
    },
  });

  registerNodeType('database', {
    children: async (node) => {
      const m = node.metadata;
      const fetchSchemas = () => api.get(`${dbPath(m)}/schemas`, { toast: false });
      const schemas = await fetchSchemas();
      const user = schemas.filter((s) => !s.metadata.is_system);
      const system = schemas.filter((s) => s.metadata.is_system);
      const reloadSystem = async () => (await fetchSchemas()).filter((s) => s.metadata.is_system);
      // One request after the other: they share the session's connection
      const fetchExtensions = async () => (await api.get(`${dbPath(m)}/extensions`, { toast: false })).map(decorateExtension);
      const extensions = await fetchExtensions();
      return [
        ...user,
        folder(node.id, 'extensions', t('Extensions'), cachedThenFresh(extensions, fetchExtensions), {
          count: extensions.length,
          context: { group: 'extensions', database: m },
        }),
        ...(system.length ?
          [folder(node.id, 'catalogs', t('System catalogs'), cachedThenFresh(system, reloadSystem), { count: system.length })] :
          []),
      ];
    },
    menu: (node, tree) => {
      const serverId = serverNodeId(node.metadata.conn_id);
      const maintenanceDb = tree.get(serverId)?.metadata?.connection?.maintenance_db;
      const spec = { node, tree, serverNodeId: serverId, maintenanceDb };
      const isMaintenance = node.metadata.dbname === maintenanceDb;
      return [
        ...queryToolItem(node.metadata),
        ...terminalItem(node.metadata),
        ...(node.has_children ? erdItem(t('ERD of all schemas'), { connId: node.metadata.conn_id, dbname: node.metadata.dbname }) : []),
        '-',
        ...(node.has_children ?
          [
              { label: t('Create schema …'), perm: 'ddl.create', action: () => createSchema(node, tree) },
              { label: t('Install extension …'), perm: 'ddl.create', action: () => createExtension({ m: node.metadata }) },
            ] :
          []),
        ...(node.has_children ?
          [
              '-',
              ...maintenanceItems(dbContext(node.metadata), {}, t('Database {name}', { name: node.metadata.dbname })),
              reindexSystemItem(dbContext(node.metadata)),
              indexOverviewItem(dbContext(node.metadata), null, t('Database {name}', { name: node.metadata.dbname })),
              maintenanceStatusItem(dbContext(node.metadata), null),
            ] :
          []),
        '-',
        { label: t('Properties …'), action: () => editDatabase(spec) },
        ...(isMaintenance ?
          [] :
          [
              { label: t('Rename …'), perm: 'ddl.alter', action: () => editDatabase({ ...spec, renameOnly: true }) },
              { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropDatabase(spec) },
            ]),
        '-',
        refreshItem(node, tree),
      ];
    },
  });

  registerNodeType('schema', {
    children: async (node) => {
      const m = node.metadata;
      const fetchRelations = async () =>
        (await api.get(`${dbPath(m)}/schemas/${enc(m.schema)}/relations`, { toast: false })).map(decorateRelation);
      const relations = await fetchRelations();
      // One request after the other: they share the session's connection
      const fetchRoutines = async () =>
        (await api.get(`${dbPath(m)}/schemas/${enc(m.schema)}/functions`, { toast: false })).map(decorateRoutine);
      const routines = await fetchRoutines();
      const fetchTypes = async () => (await api.get(`${dbPath(m)}/schemas/${enc(m.schema)}/types`, { toast: false })).map(decorateType);
      const types = await fetchTypes();
      const groups = (list, fetch, specs) =>
        specs.map((group) => {
          const pick = (items) => items.filter((r) => group.types.includes(r.type));
          const members = pick(list);
          const load = cachedThenFresh(members, async () => pick(await fetch()));
          return folder(node.id, group.key, group.label, load, { count: members.length, context: { group: group.key, schema: m } });
        });
      return [
        ...groups(relations, fetchRelations, RELATION_GROUPS),
        ...groups(routines, fetchRoutines, ROUTINE_GROUPS),
        ...groups(types, fetchTypes, TYPE_GROUPS),
      ];
    },
    menu: (node, tree) => [
      ...queryToolItem(node.metadata),
      ...erdItem(t('ERD'), { connId: node.metadata.conn_id, dbname: node.metadata.dbname, schema: node.metadata.schema }),
      ...(node.metadata.is_system ?
        [] :
        [
            '-',
            { label: t('Create table …'), perm: 'ddl.create', action: () => createTable({ m: node.metadata, tree }) },
            { label: t('Create view …'), perm: 'ddl.create', action: () => createView({ m: node.metadata, kind: 'view' }) },
            { label: t('Create materialized view …'), perm: 'ddl.create', action: () => createView({ m: node.metadata, kind: 'matview' }) },
            { label: t('Create sequence …'), perm: 'ddl.create', action: () => createSequence({ m: node.metadata }) },
            { label: t('Create function …'), perm: ROUTINE_CREATE, action: () => createRoutine({ m: node.metadata, kind: 'function' }) },
            { label: t('Create procedure …'), perm: ROUTINE_CREATE, action: () => createRoutine({ m: node.metadata, kind: 'procedure' }) },
            ...createTypeItems(node.metadata),
            '-',
            { label: t('Properties …'), action: () => editSchema(node, tree) },
            { label: t('Rename …'), perm: 'ddl.alter', action: () => editSchema(node, tree, { renameOnly: true }) },
            { label: t('Delete …'), perm: 'ddl.drop', danger: true, action: () => dropSchema(node, tree) },
          ]),
      '-',
      ...maintenanceItems(dbContext(node.metadata), { schema: node.metadata.schema }, t('Schema {name}', { name: node.metadata.schema })),
      indexOverviewItem(dbContext(node.metadata), node.metadata.schema, t('Schema {name}', { name: node.metadata.schema })),
      maintenanceStatusItem(dbContext(node.metadata), node.metadata.schema),
      '-',
      refreshItem(node, tree),
    ],
  });

  registerNodeType('folder', {
    children: (node) => node.metadata.load(),
    menu: (node, tree) => {
      const context = node.metadata.context;
      const inSchema = context?.schema && !context.schema.is_system;
      const items = [
        ...(inSchema && context.group === 'tables' ? [{ label: t('Create table …'), perm: 'ddl.create', action: () => createTable({ m: context.schema, tree }) }] : []),
        ...(context?.schema && context.group === 'tables' ?
          erdItem(t('ERD'), { connId: context.schema.conn_id, dbname: context.schema.dbname, schema: context.schema.schema }) :
          []),
        ...(inSchema && context.group === 'views' ? [{ label: t('Create view …'), perm: 'ddl.create', action: () => createView({ m: context.schema, kind: 'view' }) }] : []),
        ...(inSchema && context.group === 'matviews' ?
          [{ label: t('Create materialized view …'), perm: 'ddl.create', action: () => createView({ m: context.schema, kind: 'matview' }) }] :
          []),
        ...(context?.group === 'roles' ? createRoleItems(context.conn, context.serverNodeId, tree) : []),
        ...(context?.group === 'extensions' ?
          [{ label: t('Install extension …'), perm: 'ddl.create', action: () => createExtension({ m: context.database }) }] :
          []),
        ...(inSchema && context.group === 'functions' ?
          [{ label: t('Create function …'), perm: ROUTINE_CREATE, action: () => createRoutine({ m: context.schema, kind: 'function' }) }] :
          []),
        ...(inSchema && context.group === 'procedures' ?
          [{ label: t('Create procedure …'), perm: ROUTINE_CREATE, action: () => createRoutine({ m: context.schema, kind: 'procedure' }) }] :
          []),
        ...(inSchema && context.group === 'types' ? createTypeItems(context.schema, ['enum', 'composite', 'range']) : []),
        ...(inSchema && context.group === 'domains' ? createTypeItems(context.schema, ['domain']) : []),
        ...(inSchema && context.group === 'sequences' ?
          [{ label: t('Create sequence …'), perm: 'ddl.create', action: () => createSequence({ m: context.schema }) }] :
          []),
        ...structureFolderItems(node, tree),
      ];
      return [...items, ...(items.length ? ['-'] : []), refreshItem(node, tree)];
    },
  });

  registerNodeType('column', { menu: columnMenu });
  registerNodeType('constraint', { menu: constraintMenu });
  registerNodeType('index', { menu: indexMenu });
  registerNodeType('trigger', { menu: triggerMenu, activate: (node, tree) => (node.metadata.relation?.triggers ? editTrigger({ node, tree }) : null) });

  ['function', 'procedure'].forEach((type) =>
    registerNodeType(type, {
      menu: routineMenu,
      activate: (node) => (isSystemSchema(node.metadata.schema) ? openDefinition({ node }) : editRoutine({ node })),
    }),
  );

  ['type', 'domain'].forEach((type) =>
    registerNodeType(type, {
      menu: typeMenu,
      activate: (node) => (isSystemSchema(node.metadata.schema) ? null : editType({ node })),
    }),
  );

  ['login_role', 'group_role'].forEach((type) =>
    registerNodeType(type, { menu: roleMenu, activate: (node, tree) => editRole(roleSpec(node, tree)) }),
  );

  registerNodeType('extension', { menu: extensionMenu, activate: (node) => editExtension({ node }) });

  registerNodeType('sequence', {
    menu: sequenceMenu,
    activate: (node) => (isSystemSchema(node.metadata.schema) ? null : editSequence({ node })),
  });

  for (const type of ['table', 'partitioned_table', 'view', 'materialized_view']) {
    registerNodeType(type, { children: relationChildren, menu: relationMenu, activate: relationActivate });
  }
}

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Views and materialized views: create (also from the query tool),
// properties incl. definition, rename/move, refresh and drop
// (see Service::DDL::View and ::MaterializedView).

import { api } from './api.js';
import { closeTabs, confirmDropDialog, ddlPath, nameList, nodeId, openObjectDialog, roleOptions, sqlEditorField } from './ddl.js';
import { formatBytes } from './format.js';
import { t } from './i18n.js';
import { getTabs, getTree, registerAction } from './workspace.js';

const context = (m) => ({ connId: m.conn_id, dbname: m.dbname });
const choices = (values) => async () => (values ?? []).map((v) => [v, v]);
const KINDS = {
  view: { kind: 'view', folder: 'views', nodeType: 'view' },
  matview: { kind: 'matview', folder: 'matviews', nodeType: 'materialized_view' },
};

/** @param {?{context: object, source: string, name?: string}} explain */
const sqlEditor = (initial, explain = null) => sqlEditorField({ initial, label: t('Definition (query)'), placeholder: 'SELECT …', explain });
const explainSource = (kind) => (kind === 'matview' ? 'materialized_view' : 'view');

function tableDataTab(m, schema, name) {
  const id = `data:${m.conn_id}:${m.dbname}:${schema}:${name}`;
  return (tab) => tab.id === id;
}

/** Reload a schema node and select a view in its folder. */
async function showView(m, kind, schema, name) {
  const tree = getTree();
  if (!tree) return;
  const schemaId = nodeId('conn', m.conn_id, 'db', m.dbname, 'schema', schema);
  await tree.refresh(schemaId);
  if (!name || !tree.get(schemaId)) return;
  await tree.expand(schemaId);
  await tree.expand(`${schemaId}/folder/${KINDS[kind].folder}`);
  tree.select(nodeId('conn', m.conn_id, 'db', m.dbname, 'rel', schema, name), { focus: true });
}

/**
 * Create a view or materialized view.
 * @param {{m: {conn_id: number, dbname: string, schema?: string}, kind: 'view'|'matview', definition?: string}} spec
 *   without m.schema the dialog asks for it (query tool)
 */
export async function createView({ m, kind, definition = '' }) {
  const ctx = context(m);
  let options;
  try {
    options = await api.get(`${ddlPath(ctx, kind)}/options`);
  } catch {
    return;
  }
  const fields = [
    ...(m.schema ? [] : [{ name: 'schema', label: t('Schema'), type: 'select', required: true, options: choices(options.schemas) }]),
    { name: 'name', label: t('Name'), required: true, maxlength: '63' },
    { name: 'definition', type: 'custom', create: () => sqlEditor(definition, { context: ctx, source: explainSource(kind) }) },
    { name: 'owner', label: t('Owner'), type: 'select', options: () => roleOptions(ctx), emptyLabel: t('(current user)') },
    ...optionFields(kind, options),
    { name: 'comment', label: t('Comment'), type: 'textarea' },
  ];
  openObjectDialog({
    title: kind === 'view' ? t('Create view') : t('Create materialized view'),
    context: ctx,
    kind,
    fields,
    initial: m.schema ? {} : { schema: options.schemas.includes('public') ? 'public' : options.schemas[0] },
    transform: (values) => ({
      ...values,
      schema: values.schema ?? m.schema,
      ...(kind === 'matview' ? { with_data: !values.no_data } : {}),
      no_data: undefined,
    }),
    successMessage: (values) =>
      kind === 'view' ? t('View “{name}” created', { name: values.name }) : t('Materialized view “{name}” created', { name: values.name }),
    onDone: (_result, values) => showView(m, kind, values.schema ?? m.schema, values.name),
  });
}

function optionFields(kind, options, { editing = false } = {}) {
  if (kind === 'matview') {
    return [
      ...(editing ? [] : [{ name: 'no_data', label: t('WITH NO DATA (fill later with “Refresh”)'), type: 'checkbox' }]),
      { name: 'tablespace', label: t('Tablespace'), type: 'select', options: choices(options.tablespaces), emptyLabel: t('(default)') },
    ];
  }
  return [
    { name: 'security_barrier', label: t('security_barrier (conditions cannot leak data)'), type: 'checkbox' },
    ...(options.server_version_num >= 150000 ?
      [{ name: 'security_invoker', label: t('security_invoker (privileges of the querying user)'), type: 'checkbox' }] :
      []),
    {
      name: 'check_option',
      label: 'CHECK OPTION',
      type: 'select',
      options: async () => options.check_options.map((v) => [v, v.toUpperCase()]),
      emptyLabel: '–',
      hint: t('Changes through the view must satisfy its WHERE condition.'),
    },
  ];
}

/** @param {{node: object, renameOnly?: boolean}} spec */
export async function editView({ node, renameOnly = false }) {
  const m = node.metadata;
  const kind = node.type === 'materialized_view' ? 'matview' : 'view';
  const ctx = context(m);
  const target = { schema: m.schema, name: m.table };
  let props;
  let options;
  try {
    [props, options] = await Promise.all([api.get(ddlPath(ctx, kind), { query: target }), api.get(`${ddlPath(ctx, kind)}/options`)]);
  } catch {
    return;
  }
  const fields = [{ name: 'name', label: t('Name'), required: true, maxlength: '63' }];
  if (!renameOnly) {
    fields.push(
      { name: 'schema', label: t('Schema'), type: 'select', required: true, options: choices(options.schemas) },
      {
        name: 'definition',
        type: 'custom',
        create: () => sqlEditor(props.definition, { context: ctx, source: explainSource(kind), name: `${m.schema}.${m.table}` }),
      },
      { name: 'owner', label: t('Owner'), type: 'select', required: true, options: () => roleOptions(ctx) },
      ...optionFields(kind, options, { editing: true }),
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    );
  }
  const info = renameOnly ?
    [] :
    [
        ...(kind === 'matview' ?
          [
              [t('Size'), formatBytes(props.total_bytes)],
              [t('Filled'), props.populated ? t('yes') : t('no (WITH NO DATA, needs a refresh)')],
            ] :
          []),
        [t('Depending views'), nameList(props.dependent_views, props.hidden.dependent_views) || '–'],
        [
          t('Note'),
          kind === 'matview' ?
            t('A new definition recreates the materialized view (owner, comment and indexes are kept, privileges are not).') :
            t('A new definition must keep the existing columns (new ones may be added at the end).'),
        ],
      ];
  openObjectDialog({
    title: renameOnly ? t('Rename “{name}”', { name: m.table }) : t('“{name}”', { name: `${m.schema}.${m.table}` }),
    context: ctx,
    kind,
    info,
    fields,
    initial: {
      name: props.name,
      schema: props.schema,
      definition: props.definition,
      owner: props.owner,
      comment: props.comment ?? '',
      security_barrier: props.security_barrier,
      security_invoker: props.security_invoker,
      check_option: props.check_option ?? '',
      tablespace: props.tablespace ?? '',
    },
    target,
    submitLabel: renameOnly ? t('Rename') : t('Save'),
    successMessage: (values) => t('“{name}” saved', { name: values.name ?? m.table }),
    onDone: (_result, values) => {
      const name = values.name ?? m.table;
      const schema = values.schema ?? m.schema;
      if (name !== m.table || schema !== m.schema || values.definition !== undefined) closeTabs(tableDataTab(m, m.schema, m.table));
      if (schema !== m.schema) showView(m, kind, m.schema, null);
      showView(m, kind, schema, name);
    },
  });
}

export function refreshMatview({ node }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = { schema: m.schema, name: m.table };
  confirmDropDialog({
    title: t('Refresh materialized view'),
    context: ctx,
    kind: 'matview',
    action: 'refresh',
    submitLabel: t('Refresh'),
    cascade: false,
    target,
    message: t('Run the query of “{name}” again and store the result?', { name: `${m.schema}.${m.table}` }),
    warning: api
      .get(ddlPath(ctx, 'matview'), { query: target, toast: false })
      .then((props) => (props.has_unique_index ? null : t('CONCURRENTLY needs a unique index on plain columns; without it reading is blocked during the refresh.'))),
    options: [{ name: 'concurrently', label: t('CONCURRENTLY (readers are not blocked)') }],
    successMessage: t('“{name}” refreshed', { name: m.table }),
    onDone: () => getTabs().get(`data:${m.conn_id}:${m.dbname}:${m.schema}:${m.table}`)?.data?.view?.load(),
  });
}

export function dropView({ node }) {
  const m = node.metadata;
  const kind = node.type === 'materialized_view' ? 'matview' : 'view';
  const ctx = context(m);
  const target = { schema: m.schema, name: m.table };
  confirmDropDialog({
    title: kind === 'view' ? t('Delete view') : t('Delete materialized view'),
    context: ctx,
    kind,
    target,
    message: t('Really delete “{name}”?', { name: `${m.schema}.${m.table}` }),
    warning: api
      .get(ddlPath(ctx, kind), { query: target, toast: false })
      .then((props) => nameList(props.dependent_views, props.hidden.dependent_views))
      .then((views) => (views ? `${t('Depending on it (dropped with CASCADE):')} ${views}` : null)),
    successMessage: t('“{name}” deleted', { name: m.table }),
    onDone: () => {
      closeTabs(tableDataTab(m, m.schema, m.table));
      showView(m, kind, m.schema, null);
    },
  });
}

// Query tool: "Save as view …"
registerAction('create-view', ({ connId, dbname, definition }) =>
  createView({ m: { conn_id: connId, dbname }, kind: 'view', definition }),
);

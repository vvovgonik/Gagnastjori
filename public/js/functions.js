// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Functions, procedures and aggregates: create and replace through the SQL
// editor, open the definition in the query tool, properties (attributes,
// owner, comment), rename/move and drop (see Service::DDL::Function).
// Overloads share a name; the identity arguments tell them apart.

import { api } from './api.js';
import { confirmDropDialog, ddlPath, nodeId, openObjectDialog, roleOptions, sqlEditorField } from './ddl.js';
import { t } from './i18n.js';
import { getTree, hasAction, runAction } from './workspace.js';

const context = (m) => ({ connId: m.conn_id, dbname: m.dbname });
const choices = (values) => async () => (values ?? []).map((v) => [v, v]);
const targetOf = (m) => ({ schema: m.schema, name: m.name, arguments: m.arguments });
const MAX_SHOWN = 10;

const KIND_LABEL = {
  function: t('Function'),
  window: t('Window function'),
  aggregate: t('Aggregate function'),
  procedure: t('Procedure'),
};

/** Statement skeleton for a new function or procedure in a schema. */
function template(kind, schema) {
  const name = `${quoteIdent(schema)}.new_${kind}`;
  return kind === 'procedure' ?
    `CREATE OR REPLACE PROCEDURE ${name}()\nLANGUAGE plpgsql\nAS $$\nBEGIN\n  \nEND;\n$$;\n` :
    `CREATE OR REPLACE FUNCTION ${name}()\nRETURNS integer\nLANGUAGE sql\nAS $$\n  SELECT 1\n$$;\n`;
}

function quoteIdent(name) {
  return /^[a-z_][a-z0-9_]*$/u.test(name) ? name : `"${name.replaceAll('"', '""')}"`;
}

/** Reload a schema node and open its functions or procedures folder. */
async function showRoutines(m, schema, folderKey) {
  const tree = getTree();
  if (!tree) return;
  const schemaId = nodeId('conn', m.conn_id, 'db', m.dbname, 'schema', schema);
  await tree.refresh(schemaId);
  if (!tree.get(schemaId)) return;
  await tree.expand(schemaId);
  await tree.expand(`${schemaId}/folder/${folderKey}`);
}

const folderOf = (kind) => (kind === 'procedure' ? 'procedures' : 'functions');

/** @param {{m: {conn_id: number, dbname: string, schema: string}, kind: 'function'|'procedure'}} spec */
export function createRoutine({ m, kind }) {
  openObjectDialog({
    title:
      kind === 'procedure' ?
        t('Create procedure in “{schema}”', { schema: m.schema }) :
        t('Create function in “{schema}”', { schema: m.schema }),
    context: context(m),
    kind: 'function',
    info: [[t('Note'), t('Exactly one CREATE [OR REPLACE] FUNCTION or PROCEDURE statement.')]],
    fields: [
      {
        name: 'definition',
        type: 'custom',
        create: () => sqlEditorField({ label: t('Definition'), initial: template(kind, m.schema), explain: { context: context(m), source: kind } }),
      },
    ],
    successMessage: () => (kind === 'procedure' ? t('Procedure created') : t('Function created')),
    onDone: () => showRoutines(m, m.schema, folderOf(kind)),
  });
}

async function properties(m) {
  return api.get(ddlPath(context(m), 'function'), { query: targetOf(m) });
}

/** Definition in a new query tool tab (to read, copy or run) */
export async function openDefinition({ node }) {
  let props;
  try {
    props = await properties(node.metadata);
  } catch {
    return;
  }
  if (hasAction('query-tool')) runAction('query-tool', { connId: node.metadata.conn_id, dbname: node.metadata.dbname, sql: props.definition });
}

/** Replace the definition (CREATE OR REPLACE) in a dialog with SQL editor */
export async function editDefinition({ node }) {
  const m = node.metadata;
  let props;
  try {
    props = await properties(m);
  } catch {
    return;
  }
  openObjectDialog({
    title: t('Definition of “{name}”', { name: node.label }),
    context: context(m),
    kind: 'function',
    info: [[t('Note'), t('Changed arguments create a new overload; the return type cannot change.')]],
    fields: [
      {
        name: 'definition',
        type: 'custom',
        create: () =>
          sqlEditorField({
            label: t('Definition'),
            initial: props.definition,
            explain: { context: context(m), source: props.kind === 'procedure' ? 'procedure' : 'function', name: `${m.schema}.${node.label}` },
          }),
      },
    ],
    initial: { definition: props.definition },
    target: targetOf(m),
    successMessage: () => t('“{name}” saved', { name: m.name }),
    onDone: () => showRoutines(m, m.schema, folderOf(props.kind)),
  });
}

/** @param {{node: object, renameOnly?: boolean}} spec */
export async function editRoutine({ node, renameOnly = false }) {
  const m = node.metadata;
  const ctx = context(m);
  let props;
  let options;
  try {
    [props, options] = await Promise.all([properties(m), api.get(`${ddlPath(ctx, 'function')}/options`)]);
  } catch {
    return;
  }
  const isFunction = props.kind === 'function' || props.kind === 'window';
  const fields = [{ name: 'name', label: t('Name'), required: true, maxlength: '63' }];
  if (!renameOnly) {
    fields.push(
      { name: 'schema', label: t('Schema'), type: 'select', required: true, options: choices(options.schemas) },
      { name: 'owner', label: t('Owner'), type: 'select', required: true, options: () => roleOptions(ctx) },
      ...(isFunction ?
        [
            {
              name: 'volatility',
              label: t('Volatility'),
              type: 'select',
              required: true,
              options: async () => options.volatility.map((v) => [v, v.toUpperCase()]),
            },
            {
              name: 'parallel',
              label: t('Parallel'),
              type: 'select',
              required: true,
              options: async () => options.parallel.map((v) => [v, `PARALLEL ${v.toUpperCase()}`]),
            },
            { name: 'cost', label: t('Cost'), hint: t('Estimated execution cost (in units of cpu_operator_cost).') },
            { name: 'strict', label: t('STRICT (NULL argument returns NULL without a call)'), type: 'checkbox' },
            { name: 'leakproof', label: t('LEAKPROOF (no side channels; superusers only)'), type: 'checkbox' },
          ] :
        []),
      ...(props.kind === 'aggregate' ?
        [] :
        [{ name: 'security_definer', label: t('SECURITY DEFINER (runs with the privileges of the owner)'), type: 'checkbox' }]),
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    );
  }
  const dependents = props.dependents.slice(0, MAX_SHOWN).join(', ') + (props.dependents.length > MAX_SHOWN ? ' …' : '');
  const info = renameOnly ?
    [] :
    [
        [t('Kind'), KIND_LABEL[props.kind] ?? props.kind],
        [t('Arguments'), props.full_arguments || '–'],
        [t('Returns'), props.returns ?? '–'],
        [t('Language'), props.language],
        ...(props.extension ? [[t('Extension'), props.extension]] : []),
        [t('Overloads'), String(props.overloads)],
        [t('Used by'), dependents || '–'],
      ];
  openObjectDialog({
    title: renameOnly ?
      t('Rename “{name}”', { name: node.label }) :
      t('{kind} “{name}”', { kind: KIND_LABEL[props.kind] ?? props.kind, name: node.label }),
    context: ctx,
    kind: 'function',
    info,
    fields,
    initial: { ...props, comment: props.comment ?? '' },
    target: targetOf(m),
    submitLabel: renameOnly ? t('Rename') : t('Save'),
    successMessage: (values) => t('“{name}” saved', { name: values.name ?? m.name }),
    onDone: (_result, values) => {
      const schema = values.schema ?? m.schema;
      if (schema !== m.schema) showRoutines(m, m.schema, folderOf(props.kind));
      showRoutines(m, schema, folderOf(props.kind));
    },
  });
}

export function dropRoutine({ node }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = targetOf(m);
  confirmDropDialog({
    title: m.kind === 'procedure' ? t('Delete procedure') : t('Delete function'),
    context: ctx,
    kind: 'function',
    target,
    message: t('Really delete “{name}”?', { name: `${m.schema}.${node.label}` }),
    warning: api.get(ddlPath(ctx, 'function'), { query: target, toast: false }).then((props) => {
      if (!props.dependents.length) return null;
      const shown = props.dependents.slice(0, MAX_SHOWN).join(', ');
      return `${t('Depending on it (dropped with CASCADE):')} ${shown}${props.dependents.length > MAX_SHOWN ? ' …' : ''}`;
    }),
    successMessage: t('“{name}” deleted', { name: m.name }),
    onDone: () => showRoutines(m, m.schema, folderOf(m.kind)),
  });
}

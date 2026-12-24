// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Sequences: create, properties (incl. OWNED BY), rename/move, set value,
// restart and drop (see Service::DDL::Sequence). Numbers are bigint and stay
// strings all the way.

import { api } from './api.js';
import { confirmDropDialog, ddlPath, nodeId, openObjectDialog, roleOptions } from './ddl.js';
import { t } from './i18n.js';
import { getTree } from './workspace.js';

const context = (m) => ({ connId: m.conn_id, dbname: m.dbname });
const choices = (values) => async () => (values ?? []).map((v) => [v, v]);

// OWNED BY travels as {table, column}; the select holds it as JSON
const ownedByValue = (owned) => (owned ? JSON.stringify([owned.table, owned.column]) : '');
const ownedByObject = (value) => {
  if (!value) return null;
  const [table, column] = JSON.parse(value);
  return { table, column };
};
const withOwnedBy = (values) => ('owned_by' in values ? { ...values, owned_by: ownedByObject(values.owned_by) } : values);

/** Column a sequence belongs to; null: none */
function ownerLabel(props) {
  if (props.hidden.owned_by) return t('(not visible to you)');
  return props.owned_by ? `${props.owned_by.table}.${props.owned_by.column}` : null;
}

async function ownedByOptions(ctx, schema) {
  const options = await api.get(`${ddlPath(ctx, 'sequence')}/options`, { query: { schema }, toast: false });
  return options.columns.map((c) => [ownedByValue(c), `${c.table}.${c.column}`]);
}

/** Reload a schema node and select a sequence in its folder. */
async function showSequence(m, schema, name) {
  const tree = getTree();
  if (!tree) return;
  const schemaId = nodeId('conn', m.conn_id, 'db', m.dbname, 'schema', schema);
  await tree.refresh(schemaId);
  if (!name || !tree.get(schemaId)) return;
  await tree.expand(schemaId);
  await tree.expand(`${schemaId}/folder/sequences`);
  tree.select(nodeId('conn', m.conn_id, 'db', m.dbname, 'rel', schema, name), { focus: true });
}

/** Number fields of CREATE/ALTER SEQUENCE */
function numberFields() {
  const limitHint = t('Empty: the limit of the data type.');
  return [
    { name: 'increment', label: t('Increment'), placeholder: '1' },
    { name: 'minvalue', label: t('Minimum'), hint: limitHint },
    { name: 'maxvalue', label: t('Maximum'), hint: limitHint },
    { name: 'start', label: t('Start value') },
    { name: 'cache', label: t('Cache'), placeholder: '1', hint: t('Values handed out in advance per session.') },
    { name: 'cycle', label: t('CYCLE (start again after the limit)'), type: 'checkbox' },
  ];
}

/** @param {{m: {conn_id: number, dbname: string, schema: string}}} spec */
export async function createSequence({ m }) {
  const ctx = context(m);
  let options;
  try {
    options = await api.get(`${ddlPath(ctx, 'sequence')}/options`);
  } catch {
    return;
  }
  openObjectDialog({
    title: t('Create sequence in “{schema}”', { schema: m.schema }),
    context: ctx,
    kind: 'sequence',
    fields: [
      { name: 'name', label: t('Name'), required: true, maxlength: '63' },
      { name: 'data_type', label: t('Data type'), type: 'select', required: true, options: choices(options.data_types) },
      ...numberFields(),
      {
        name: 'owned_by',
        label: t('Owned by column'),
        type: 'select',
        options: () => ownedByOptions(ctx, m.schema),
        emptyLabel: '–',
        hint: t('Dropping the column (or table) drops the sequence as well.'),
      },
      { name: 'owner', label: t('Owner'), type: 'select', options: () => roleOptions(ctx), emptyLabel: t('(current user)') },
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    ],
    initial: { data_type: 'bigint' },
    transform: (values) => withOwnedBy({ ...values, schema: m.schema, cycle: values.cycle || undefined }),
    successMessage: (values) => t('Sequence “{name}” created', { name: values.name }),
    onDone: (_result, values) => showSequence(m, m.schema, values.name),
  });
}

/** @param {{node: object, renameOnly?: boolean}} spec */
export async function editSequence({ node, renameOnly = false }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = { schema: m.schema, name: m.table };
  let props;
  let options;
  try {
    [props, options] = await Promise.all([
      api.get(ddlPath(ctx, 'sequence'), { query: target }),
      api.get(`${ddlPath(ctx, 'sequence')}/options`),
    ]);
  } catch {
    return;
  }
  const fields = [{ name: 'name', label: t('Name'), required: true, maxlength: '63' }];
  if (!renameOnly) {
    fields.push(
      { name: 'schema', label: t('Schema'), type: 'select', required: true, options: choices(options.schemas) },
      { name: 'data_type', label: t('Data type'), type: 'select', required: true, options: choices(options.data_types) },
      ...numberFields(),
      // An identity sequence belongs to its column: no OWNED BY, no owner of its own
      ...(props.identity ?
        [] :
        [
            // The table of the column is not visible to the user: shown as info only
            ...(props.hidden.owned_by ? [] : [{
              name: 'owned_by',
              label: t('Owned by column'),
              type: 'select',
              options: () => ownedByOptions(ctx, m.schema),
              emptyLabel: '–',
            }]),
            { name: 'owner', label: t('Owner'), type: 'select', required: true, options: () => roleOptions(ctx) },
          ]),
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    );
  }
  const owner = ownerLabel(props);
  const info = renameOnly ?
    [] :
    [
        [t('Last value'), props.last_value ?? t('(not used yet)')],
        ...(props.identity ? [[t('Identity column'), owner]] : []),
        ...(!props.identity && props.hidden.owned_by ? [[t('Owned by column'), owner]] : []),
      ];
  openObjectDialog({
    title: renameOnly ? t('Rename “{name}”', { name: m.table }) : t('Sequence “{name}”', { name: `${m.schema}.${m.table}` }),
    context: ctx,
    kind: 'sequence',
    info,
    fields,
    initial: {
      ...props,
      owned_by: ownedByValue(props.owned_by),
      comment: props.comment ?? '',
    },
    target,
    transformChanges: withOwnedBy,
    submitLabel: renameOnly ? t('Rename') : t('Save'),
    successMessage: (values) => t('“{name}” saved', { name: values.name ?? m.table }),
    onDone: (_result, values) => {
      const schema = values.schema ?? m.schema;
      if (schema !== m.schema) showSequence(m, m.schema, null);
      showSequence(m, schema, values.name ?? m.table);
    },
  });
}

/** setval: the next value is value + increment, or value itself */
export async function setSequenceValue({ node }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = { schema: m.schema, name: m.table };
  let props;
  try {
    props = await api.get(ddlPath(ctx, 'sequence'), { query: target });
  } catch {
    return;
  }
  openObjectDialog({
    title: t('Set value of “{name}”', { name: `${m.schema}.${m.table}` }),
    context: ctx,
    kind: 'sequence',
    action: 'setval',
    target,
    info: [[t('Last value'), props.last_value ?? t('(not used yet)')]],
    fields: [
      { name: 'value', label: t('Value'), required: true },
      { name: 'is_called', label: t('Value counts as used (next value = value + increment)'), type: 'checkbox' },
    ],
    initial: { value: props.last_value ?? props.start, is_called: true },
    submitLabel: t('Set value'),
    successMessage: () => t('Value of “{name}” set', { name: m.table }),
  });
}

/** ALTER SEQUENCE ... RESTART [WITH value] */
export function restartSequence({ node }) {
  const m = node.metadata;
  openObjectDialog({
    title: t('Restart “{name}”', { name: `${m.schema}.${m.table}` }),
    context: context(m),
    kind: 'sequence',
    action: 'restart',
    target: { schema: m.schema, name: m.table },
    fields: [{ name: 'value', label: t('Restart with'), hint: t('Empty: the start value of the sequence.') }],
    submitLabel: t('Restart'),
    successMessage: () => t('“{name}” restarted', { name: m.table }),
  });
}

export function dropSequence({ node }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = { schema: m.schema, name: m.table };
  confirmDropDialog({
    title: t('Delete sequence'),
    context: ctx,
    kind: 'sequence',
    target,
    message: t('Really delete “{name}”?', { name: `${m.schema}.${m.table}` }),
    warning: api.get(ddlPath(ctx, 'sequence'), { query: target, toast: false }).then((props) =>
      props.identity ?
        t('Belongs to the identity column {column}: drop the identity there instead.', {
            column: ownerLabel(props),
          }) :
        ownerLabel(props) ?
          t('Owned by column {column}.', { column: ownerLabel(props) }) :
          null,
    ),
    cascadeLabel: t('Also drop column defaults using it (CASCADE)'),
    successMessage: t('“{name}” deleted', { name: m.table }),
    onDone: () => showSequence(m, m.schema, null),
  });
}

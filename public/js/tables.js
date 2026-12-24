// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Tables: create (with columns, primary key, partitioning), properties,
// rename/move, copy, truncate and drop - one or several at once (see
// Service::DDL::Table).

import { api } from './api.js';
import { closeTabs, confirmDropDialog, ddlPath, nameList, nodeId, openObjectDialog, roleOptions } from './ddl.js';
import { h } from './dom.js';
import { formatBytes, formatCount } from './format.js';
import { t, tc, tn } from './i18n.js';
import { autovacuumChanges, autovacuumKeys, globalPlaceholder } from './table-autovacuum.js';

const context = (m) => ({ connId: m.conn_id, dbname: m.dbname });
const schemaNodeId = (m, schema) => nodeId('conn', m.conn_id, 'db', m.dbname, 'schema', schema);
const tableNodeId = (m, schema, name) => nodeId('conn', m.conn_id, 'db', m.dbname, 'rel', schema, name);
const choices = (values) => async () => (values ?? []).map((v) => [v, v]);
let listCounter = 0;

/** Reload a schema node and select a table in its "Tables" folder. */
async function showTable(tree, m, schema, name) {
  const schemaId = schemaNodeId(m, schema);
  await tree.refresh(schemaId);
  if (!name) return;
  await tree.expand(schemaId);
  await tree.expand(`${schemaId}/folder/tables`);
  tree.select(tableNodeId(m, schema, name), { focus: true });
}

/** The table data tab of exactly this table (see grid.js). */
function closeTableTab(m, schema, name) {
  const id = `data:${m.conn_id}:${m.dbname}:${schema}:${name}`;
  closeTabs((tab) => tab.id === id);
}

/** Editable list of columns; value() returns the API's column objects. */
function columnsEditor(types) {
  const listId = `ddl-types-${++listCounter}`;
  const datalist = h('datalist', { id: listId }, ...types.map((type) => h('option', { value: type })));
  const body = h('tbody');
  const cell = (prop, control) => h('td', { dataset: { field: prop } }, control, h('small', { class: 'field-error', hidden: true }));

  // data-field names follow the row order (columns.<i>.<prop>) for field errors
  const renumber = () => {
    [...body.rows].forEach((tr, i) => {
      for (const td of tr.querySelectorAll('td[data-prop]')) td.dataset.field = `columns.${i}.${td.dataset.prop}`;
    });
  };

  const addRow = (column = {}) => {
    const inputs = {
      name: h('input', { value: column.name ?? '', 'aria-label': t('Column name'), spellcheck: 'false', autocomplete: 'off' }),
      type: h('input', { value: column.type ?? '', list: listId, 'aria-label': t('Type'), spellcheck: 'false', autocomplete: 'off' }),
      length: h('input', { value: column.length ?? '', 'aria-label': t('Length/precision'), placeholder: '20', size: '5' }),
      not_null: h('input', { type: 'checkbox', checked: Boolean(column.not_null), 'aria-label': 'NOT NULL' }),
      primary_key: h('input', { type: 'checkbox', checked: Boolean(column.primary_key), 'aria-label': t('Primary key') }),
      identity: h(
        'select',
        { 'aria-label': t('Identity') },
        h('option', { value: '', text: '–' }),
        h('option', { value: 'by_default', text: 'BY DEFAULT', selected: column.identity === 'by_default' }),
        h('option', { value: 'always', text: 'ALWAYS', selected: column.identity === 'always' }),
      ),
      default: h('input', { value: column.default ?? '', 'aria-label': t('Default'), spellcheck: 'false', placeholder: 'now()' }),
    };
    const remove = h('button', {
      class: 'btn btn-small',
      type: 'button',
      text: '×',
      title: t('Remove column'),
      on: {
        click: () => {
          tr.remove();
          renumber();
        },
      },
    });
    const tr = h(
      'tr',
      {},
      ...Object.entries(inputs).map(([prop, control]) => {
        const td = cell(`columns.x.${prop}`, control);
        td.dataset.prop = prop;
        return td;
      }),
      h('td', {}, remove),
    );
    tr.inputs = inputs;
    body.append(tr);
    renumber();
    return inputs;
  };

  const header = [t('Name'), t('Type'), t('Length'), 'NOT NULL', 'PK', t('Identity'), t('Default'), ''];
  const element = h(
    'div',
    { class: 'ddl-columns' },
    h('span', { class: 'ddl-columns-title', text: t('Columns') }),
    datalist,
    h('div', { class: 'ddl-columns-scroll' }, h('table', {}, h('thead', {}, h('tr', {}, ...header.map((text) => h('th', { text })))), body)),
    h('small', { class: 'field-error', hidden: true }),
    h('button', {
      class: 'btn btn-small',
      type: 'button',
      text: t('+ Add column'),
      on: { click: () => addRow().name.focus() },
    }),
  );
  element.dataset.field = 'columns';
  addRow({ name: 'id', type: 'bigint', identity: 'by_default', primary_key: true });
  addRow();

  return {
    element,
    value: () =>
      [...body.rows]
        .map((tr) => tr.inputs)
        .filter((i) => i.name.value.trim() || i.type.value.trim())
        .map((i) => ({
          name: i.name.value.trim(),
          type: i.type.value.trim(),
          ...(i.length.value.trim() ? { length: i.length.value.trim() } : {}),
          not_null: i.not_null.checked,
          primary_key: i.primary_key.checked,
          ...(i.identity.value ? { identity: i.identity.value } : {}),
          ...(i.default.value.trim() ? { default: i.default.value.trim() } : {}),
        })),
  };
}

/**
 * @param {{m: {conn_id: number, dbname: string, schema: string}, tree: object, onDone?: (values: object) => void}} spec
 *   onDone replaces showing the new table in the tree (e.g. the ERD shows it)
 */
export async function createTable({ m, tree, onDone = null }) {
  const ctx = context(m);
  let options;
  try {
    options = await api.get(`${ddlPath(ctx, 'table')}/options`);
  } catch {
    return;
  }
  openObjectDialog({
    title: t('Create table in “{schema}”', { schema: m.schema }),
    context: ctx,
    kind: 'table',
    fields: [
      { name: 'name', label: t('Name'), required: true, maxlength: '63' },
      { name: 'columns', type: 'custom', create: () => columnsEditor(options.types) },
      { name: 'owner', label: t('Owner'), type: 'select', options: () => roleOptions(ctx), emptyLabel: t('(current user)') },
      {
        name: 'partition_method',
        label: t('Partitioning'),
        type: 'select',
        options: async () => options.partition_methods.map((v) => [v, `PARTITION BY ${v.toUpperCase()}`]),
        emptyLabel: t('(not partitioned)'),
      },
      {
        name: 'partition_columns',
        label: t('Partition key'),
        placeholder: 'created_at',
        hint: t('Column names, separated by commas. The primary key must contain them.'),
      },
      { name: 'unlogged', label: t('UNLOGGED (faster, not crash-safe, not replicated)'), type: 'checkbox' },
      { name: 'tablespace', label: t('Tablespace'), type: 'select', options: choices(options.tablespaces), emptyLabel: t('(default)') },
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    ],
    transform: ({ partition_method: method, partition_columns: keys, unlogged, ...values }) => ({
      ...values,
      schema: m.schema,
      ...(unlogged ? { unlogged: true } : {}),
      ...(method ?
        {
            partition: {
              method,
              columns: (keys ?? '')
                .split(',')
                .map((k) => k.trim())
                .filter(Boolean),
            },
          } :
        {}),
    }),
    successMessage: (values) => t('Table “{name}” created', { name: values.name }),
    onDone: (_result, values) => (onDone ? onDone(values) : showTable(tree, m, m.schema, values.name)),
  });
}

/** @param {{node: object, tree: object, renameOnly?: boolean, onDone?: (values: object) => void}} spec */
/**
 * Custom field of the table dialog: autovacuum storage parameters of the
 * table and its TOAST table; empty = global setting (placeholder).
 * value() → {name: value | null} of the changed parameters, or '' for none.
 */
function autovacuumField(parameters, stored, hasToast) {
  return {
    name: 'autovacuum',
    type: 'custom',
    create: () => {
      const inputs = new Map();
      const control = (parameter, key) => {
        const value = stored[key] ?? '';
        const range = parameter.type === 'bool' ? '' : t('{min} to {max}', { min: formatCount(parameter.min), max: formatCount(parameter.max) });
        const input =
          parameter.type === 'bool' ?
            h(
              'select',
              { name: key, 'aria-label': key },
              h('option', { value: '', text: t('(global: {value})', { value: globalPlaceholder(parameter) }) }),
              h('option', { value: 'true', text: 'on' }),
              h('option', { value: 'false', text: 'off' }),
            ) :
            h('input', {
              name: key,
              'aria-label': key,
              value,
              placeholder: globalPlaceholder(parameter),
              title: range,
              inputmode: 'decimal',
              autocomplete: 'off',
              spellcheck: 'false',
            });
        if (parameter.type === 'bool') input.value = value === 'true' || value === 'false' ? value : value === 'on' ? 'true' : value === 'off' ? 'false' : '';
        inputs.set(key, input);
        return h('td', { dataset: { field: `autovacuum.${key}` } }, input, h('small', { class: 'field-error', hidden: true }));
      };
      const set = Object.keys(stored).length;
      const element = h(
        'details',
        { class: 'autovacuum-section', open: set > 0 },
        h('summary', { text: set ? tn('Autovacuum ({n} parameter set)', 'Autovacuum ({n} parameters set)', set) : t('Autovacuum') }),
        h('p', {
          class: 'field-hint',
          text: t('Storage parameters of this table; empty fields use the global setting (shown greyed). Changes apply from the next autovacuum run.'),
        }),
        h(
          'table',
          { class: 'autovacuum-table' },
          h('thead', {}, h('tr', {}, h('th', { text: t('Parameter') }), h('th', { text: t('Table') }), hasToast ? h('th', { text: t('TOAST table') }) : null)),
          h(
            'tbody',
            {},
            ...parameters.map((parameter) =>
              h(
                'tr',
                {},
                h('th', { class: 'mono', scope: 'row', text: parameter.name, title: parameter.setting ? t('Global setting: {name} = {value} ({source})', { name: parameter.setting, value: globalPlaceholder(parameter), source: parameter.source ?? '' }) : '' }),
                control(parameter, parameter.name),
                hasToast ? (parameter.toast ? control(parameter, `toast.${parameter.name}`) : h('td')) : null,
              ),
            ),
          ),
        ),
      );
      const keys = autovacuumKeys(parameters, hasToast);
      return { element, value: () => autovacuumChanges(keys, stored, Object.fromEntries([...inputs].map(([key, input]) => [key, input.value]))) };
    },
  };
}

export async function editTable({ node, tree, renameOnly = false, onDone = null }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = { schema: m.schema, name: m.table };
  let props;
  let options;
  try {
    [props, options] = await Promise.all([
      api.get(ddlPath(ctx, 'table'), { query: target }),
      renameOnly ? null : api.get(`${ddlPath(ctx, 'table')}/options`),
    ]);
  } catch {
    return;
  }
  const fields = [{ name: 'name', label: t('Name'), required: true, maxlength: '63' }];
  if (!renameOnly) {
    fields.push(
      {
        name: 'schema',
        label: t('Schema'),
        type: 'select',
        required: true,
        options: choices(options.schemas),
        hint: t('Moving to another schema keeps the data.'),
      },
      { name: 'owner', label: t('Owner'), type: 'select', required: true, options: () => roleOptions(ctx) },
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    );
    // partitioned tables take no storage parameters (their partitions do)
    if (props.relkind !== 'p' && options.autovacuum?.length) fields.push(autovacuumField(options.autovacuum, props.autovacuum ?? {}, props.has_toast));
  }
  const info = renameOnly ?
    [] :
    [
        [t('Rows (estimated)'), props.estimated_rows === null ? null : formatCount(props.estimated_rows)],
        [t('Size'), formatBytes(props.total_bytes)],
        [t('Persistence'), props.unlogged ? 'UNLOGGED' : 'LOGGED'],
        [t('Tablespace'), props.tablespace ?? t('(default)')],
        ...(props.partition_key ? [[t('Partition key'), props.partition_key], [t('Partitions'), String(props.partitions)]] : []),
      ];

  openObjectDialog({
    title: renameOnly ? t('Rename table “{name}”', { name: m.table }) : t('Table “{name}”', { name: `${m.schema}.${m.table}` }),
    context: ctx,
    kind: 'table',
    info,
    fields,
    initial: { name: props.name, schema: props.schema, owner: props.owner, comment: props.comment ?? '' },
    target,
    submitLabel: renameOnly ? t('Rename') : t('Save'),
    successMessage: (values) => t('Table “{name}” saved', { name: values.name ?? m.table }),
    onDone: (_result, values) => {
      const name = values.name ?? m.table;
      const schema = values.schema ?? m.schema;
      if (name !== m.table || schema !== m.schema) closeTableTab(m, m.schema, m.table);
      if (onDone) return onDone({ ...values, name, schema });
      if (schema !== m.schema) showTable(tree, m, m.schema, null);
      showTable(tree, m, schema, name);
    },
  });
}

/** What depends on a table: views and foreign keys of other tables. */
function dependencyWarning(props, intro) {
  const items = [...props.dependent_views.map((v) => t('View {name}', { name: v })), ...props.referencing_foreign_keys.map((f) => t('Foreign key {name}', { name: f }))];
  const shown = nameList(items, props.hidden.dependent_views + props.hidden.referencing_foreign_keys);
  return shown ? `${intro} ${shown}` : null;
}

export function truncateTable({ node }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = { schema: m.schema, name: m.table };
  confirmDropDialog({
    title: t('Empty table'),
    context: ctx,
    kind: 'table',
    action: 'truncate',
    submitLabel: tc('verb', 'Empty'),
    target,
    message: t('Really delete all rows of table “{name}”? This cannot be undone.', { name: `${m.schema}.${m.table}` }),
    warning: api
      .get(ddlPath(ctx, 'table'), { query: target, toast: false })
      .then((props) => nameList(props.referencing_foreign_keys, props.hidden.referencing_foreign_keys))
      .then((keys) =>
        keys ?
          t('Referenced by {keys}. Without CASCADE the table cannot be emptied; with CASCADE those tables are emptied too.', {
              keys,
            }) :
          null,
      ),
    cascadeLabel: t('Also empty tables referencing it (CASCADE)'),
    options: [{ name: 'restart_identity', label: t('Restart identity columns and sequences (RESTART IDENTITY)') }],
    successMessage: t('Table “{name}” emptied', { name: m.table }),
  });
}

export function dropTable({ node, tree, onDone = null }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = { schema: m.schema, name: m.table };
  confirmDropDialog({
    title: t('Delete table'),
    context: ctx,
    kind: 'table',
    target,
    message: t('Really delete table “{name}” with all its data?', { name: `${m.schema}.${m.table}` }),
    warning: api
      .get(ddlPath(ctx, 'table'), { query: target, toast: false })
      .then((props) => dependencyWarning(props, t('Depending on it (dropped with CASCADE):'))),
    successMessage: t('Table “{name}” deleted', { name: m.table }),
    onDone: () => {
      closeTableTab(m, m.schema, m.table);
      if (onDone) onDone();
      else showTable(tree, m, m.schema, null);
    },
  });
}

/**
 * Copy a table: structure (LIKE … INCLUDING ALL), optionally foreign keys and rows.
 * @param {{node: {metadata: {conn_id: number, dbname: string, schema: string, table: string}}, tree: object,
 *          name?: string, onDone?: (values: {schema: string, name: string}) => void}} spec
 *   name: suggested name of the copy (default <table>_copy); onDone replaces showing the copy in the tree
 */
export async function copyTable({ node, tree, name = null, onDone = null }) {
  const m = node.metadata;
  const ctx = context(m);
  let options;
  try {
    options = await api.get(`${ddlPath(ctx, 'table')}/options`);
  } catch {
    return;
  }
  openObjectDialog({
    title: t('Copy table “{name}”', { name: `${m.schema}.${m.table}` }),
    context: ctx,
    kind: 'table',
    action: 'copy',
    target: { schema: m.schema, name: m.table },
    info: [[t('Source'), `${m.schema}.${m.table}`]],
    fields: [
      { name: 'schema', label: t('Schema'), type: 'select', required: true, options: choices(options.schemas) },
      { name: 'name', label: t('Name'), required: true, maxlength: '63' },
      { name: 'foreign_keys', label: t('Copy foreign keys (a reference to the table itself points to the copy)'), type: 'checkbox' },
      { name: 'data', label: t('Copy rows'), type: 'checkbox' },
    ],
    initial: { schema: m.schema, name: name ?? `${m.table}_copy`, foreign_keys: true, data: false },
    submitLabel: tc('verb', 'Copy'),
    successMessage: (values) => t('Table “{name}” created', { name: values.name }),
    onDone: (_result, values) => {
      if (onDone) onDone({ schema: values.schema, name: values.name });
      else showTable(tree, m, values.schema, values.name);
    },
  });
}

/**
 * Confirm and drop several tables in one statement.
 * @param {{m: {conn_id: number, dbname: string}, tables: Array<{schema: string, name: string}>,
 *          notes?: string[], warning?: Promise<string|null>|string|null, onDone?: () => void}} spec
 */
export function dropTables({ m, tables, notes = [], warning = null, onDone = null }) {
  const n = tables.length;
  confirmDropDialog({
    title: t('Really delete?'),
    context: context(m),
    kind: 'table',
    target: { tables },
    message: tn('Really delete {n} table with all its data?', 'Really delete {n} tables with all their data?', n),
    list: tables.map((table) => `${table.schema}.${table.name}`),
    notes,
    warning,
    successMessage: tn('{n} table deleted', '{n} tables deleted', n),
    onDone: () => {
      for (const table of tables) closeTableTab(m, table.schema, table.name);
      onDone?.();
    },
  });
}

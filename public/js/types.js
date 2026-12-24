// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Types and domains: create enum, composite and range types and domains,
// properties (rename, move, owner, comment; default and NOT NULL of
// domains), enum values, composite attributes, domain CHECK constraints and
// drop (see Service::DDL::Type and Service::DDL::Domain).

import { api } from './api.js';
import { confirmDropDialog, ddlPath, nameList, nodeId, openObjectDialog, roleOptions } from './ddl.js';
import { h } from './dom.js';
import { t } from './i18n.js';
import { getTree } from './workspace.js';

const context = (m) => ({ connId: m.conn_id, dbname: m.dbname });
const choices = (values) => async () => (values ?? []).map((v) => [v, v]);
const targetOf = (m) => ({ schema: m.schema, name: m.name });
const kindOf = (m) => (m.kind === 'domain' ? 'domain' : 'type');
const folderOf = (kind) => (kind === 'domain' ? 'domains' : 'types');
const MAX_SHOWN = 10;
let listCounter = 0;

export const TYPE_KIND_LABEL = {
  enum: t('Enum type'),
  composite: t('Composite type'),
  range: t('Range type'),
  domain: t('Domain'),
};

const shortList = (props, list) => nameList(props[list] ?? [], props.hidden?.[list], MAX_SHOWN);

/** Reload a schema node and open its types or domains folder. */
async function showTypes(m, schema, kind, name = null) {
  const tree = getTree();
  if (!tree) return;
  const schemaId = nodeId('conn', m.conn_id, 'db', m.dbname, 'schema', schema);
  await tree.refresh(schemaId);
  if (!tree.get(schemaId)) return;
  await tree.expand(schemaId);
  await tree.expand(`${schemaId}/folder/${folderOf(kind)}`);
  if (name) tree.select(nodeId('conn', m.conn_id, 'db', m.dbname, 'type', schema, name), { focus: true });
}

async function properties(m, options = {}) {
  return api.get(ddlPath(context(m), kindOf(m)), { query: targetOf(m), ...options });
}

async function typeOptions(m) {
  return api.get(`${ddlPath(context(m), 'type')}/options`);
}

/**
 * Editable rows (enum values, composite attributes) as a custom dialog field.
 * Inputs carry data-field "<field>.<i>" (single column) or "<field>.<i>.<prop>"
 * so that field errors of the API show next to them.
 * @param {{field: string, title: string, addLabel: string, columns: Array<{prop: string, label: string,
 *          placeholder?: string, suggestions?: string[]}>, rows?: object[]}} spec
 */
function listEditor({ field, title, addLabel, columns, rows = [{}] }) {
  const single = columns.length === 1;
  const lists = Object.fromEntries(
    columns
      .filter((c) => c.suggestions)
      .map((c) => [c.prop, h('datalist', { id: `ddl-list-${++listCounter}` }, ...c.suggestions.map((v) => h('option', { value: v })))]),
  );
  const body = h('tbody');
  const renumber = () => {
    [...body.rows].forEach((tr, i) => {
      for (const td of tr.querySelectorAll('td[data-prop]')) td.dataset.field = single ? `${field}.${i}` : `${field}.${i}.${td.dataset.prop}`;
    });
  };
  const addRow = (row = {}) => {
    const inputs = Object.fromEntries(
      columns.map((c) => [
        c.prop,
        h('input', {
          value: row[c.prop] ?? '',
          'aria-label': c.label,
          placeholder: c.placeholder ?? '',
          list: lists[c.prop]?.id ?? null,
          spellcheck: 'false',
          autocomplete: 'off',
        }),
      ]),
    );
    const tr = h(
      'tr',
      {},
      ...columns.map((c) => h('td', { dataset: { prop: c.prop } }, inputs[c.prop], h('small', { class: 'field-error', hidden: true }))),
      h(
        'td',
        {},
        h('button', {
          class: 'btn btn-small',
          type: 'button',
          text: '×',
          title: t('Remove'),
          on: {
            click: () => {
              tr.remove();
              renumber();
            },
          },
        }),
      ),
    );
    tr.inputs = inputs;
    body.append(tr);
    renumber();
    return inputs;
  };
  const element = h(
    'div',
    { class: 'ddl-columns', dataset: { field } },
    h('span', { class: 'ddl-columns-title', text: title }),
    ...Object.values(lists),
    h(
      'div',
      { class: 'ddl-columns-scroll' },
      h('table', {}, h('thead', {}, h('tr', {}, ...columns.map((c) => h('th', { text: c.label })), h('th'))), body),
    ),
    h('small', { class: 'field-error', hidden: true }),
    h('button', { class: 'btn btn-small', type: 'button', text: addLabel, on: { click: () => addRow()[columns[0].prop].focus() } }),
  );
  rows.forEach(addRow);
  const filled = () =>
    [...body.rows]
      .map((tr) => Object.fromEntries(Object.entries(tr.inputs).map(([prop, input]) => [prop, input.value.trim()])))
      .filter((row) => Object.values(row).some(Boolean));
  return {
    element,
    value: () =>
      single ?
        filled().map((row) => row[columns[0].prop]) :
        filled().map((row) => Object.fromEntries(Object.entries(row).filter(([, v]) => v !== ''))),
  };
}

const common = (ctx) => [
  { name: 'owner', label: t('Owner'), type: 'select', options: () => roleOptions(ctx), emptyLabel: t('(current user)') },
  { name: 'comment', label: t('Comment'), type: 'textarea' },
];

/** @param {{m: {conn_id: number, dbname: string, schema: string}, kind: 'enum'|'composite'|'range'|'domain'}} spec */
export async function createType({ m, kind }) {
  const ctx = context(m);
  let options;
  try {
    options = await typeOptions(m);
  } catch {
    return;
  }
  const name = { name: 'name', label: t('Name'), required: true, maxlength: '63' };
  const typeField = (fieldName, label) => ({ name: fieldName, label, required: true, suggestions: options.types, placeholder: 'integer' });
  const specs = {
    enum: {
      title: t('Create enum type in “{schema}”', { schema: m.schema }),
      fields: [
        name,
        {
          name: 'values',
          type: 'custom',
          create: () =>
            listEditor({
              field: 'values',
              title: t('Values (in sort order)'),
              addLabel: t('+ Add value'),
              columns: [{ prop: 'value', label: t('Value') }],
              rows: [{}, {}],
            }),
        },
      ],
    },
    composite: {
      title: t('Create composite type in “{schema}”', { schema: m.schema }),
      fields: [
        name,
        {
          name: 'attributes',
          type: 'custom',
          create: () =>
            listEditor({
              field: 'attributes',
              title: t('Attributes'),
              addLabel: t('+ Add attribute'),
              columns: [
                { prop: 'name', label: t('Name') },
                { prop: 'type', label: t('Type'), suggestions: options.types },
                { prop: 'length', label: t('Length'), placeholder: '20' },
              ],
              rows: [{}, {}],
            }),
        },
      ],
    },
    range: {
      title: t('Create range type in “{schema}”', { schema: m.schema }),
      fields: [name, { ...typeField('subtype', t('Subtype')), placeholder: 'numeric', hint: t('Type of the range bounds; needs a default B-tree operator class.') }],
    },
    domain: {
      title: t('Create domain in “{schema}”', { schema: m.schema }),
      fields: [
        name,
        typeField('type', t('Base type')),
        { name: 'length', label: t('Length/precision'), placeholder: '20' },
        { name: 'default', label: t('Default'), placeholder: '0' },
        { name: 'not_null', label: 'NOT NULL', type: 'checkbox' },
        { name: 'constraints.0.name', label: t('CHECK constraint name'), maxlength: '63', hint: t('Empty: chosen by PostgreSQL.') },
        { name: 'constraints.0.check', label: t('CHECK expression'), placeholder: 'VALUE > 0', hint: t('VALUE stands for the value being checked.') },
      ],
    },
  };
  const spec = specs[kind];
  openObjectDialog({
    title: spec.title,
    context: ctx,
    kind: kind === 'domain' ? 'domain' : 'type',
    fields: [...spec.fields, ...common(ctx)],
    transform: ({ 'constraints.0.name': checkName, 'constraints.0.check': check, not_null: notNull, ...values }) => ({
      ...values,
      schema: m.schema,
      ...(kind === 'domain' ? {} : { kind }),
      ...(notNull ? { not_null: true } : {}),
      ...(check ? { constraints: [{ check, ...(checkName ? { name: checkName } : {}) }] } : {}),
    }),
    successMessage: (values) => t('“{name}” created', { name: values.name }),
    onDone: (_result, values) => showTypes(m, m.schema, kind, values.name),
  });
}

/** Description of the kind specific properties for the info list */
function details(props) {
  if (props.kind === 'enum') return [[t('Values'), props.values.join(', ') || '–']];
  if (props.kind === 'composite') {
    return [[t('Attributes'), props.attributes.map((a) => `${a.name} ${a.type}${a.collation ? ` COLLATE ${a.collation}` : ''}`).join(', ') || '–']];
  }
  if (props.kind === 'range') {
    return [
      [t('Subtype'), props.subtype],
      [t('Multirange type'), props.multirange_type],
      ...(props.collation ? [[t('Collation'), props.collation]] : []),
      ...(props.canonical ? [[t('Canonical function'), props.canonical]] : []),
      ...(props.subtype_diff ? [[t('Subtype difference'), props.subtype_diff]] : []),
    ];
  }
  return [
    [t('Base type'), props.base_type],
    ...(props.collation ? [[t('Collation'), props.collation]] : []),
    [
      t('CHECK constraints'),
      props.constraints.map((c) => `${c.name}: ${c.definition}${c.validated ? '' : ` (${t('not validated')})`}`).join('; ') || '–',
    ],
  ];
}

/** @param {{node: object, renameOnly?: boolean}} spec */
export async function editType({ node, renameOnly = false }) {
  const m = node.metadata;
  const ctx = context(m);
  const isDomain = m.kind === 'domain';
  let props;
  let options;
  try {
    [props, options] = await Promise.all([properties(m), renameOnly ? null : typeOptions(m)]);
  } catch {
    return;
  }
  const fields = [{ name: 'name', label: t('Name'), required: true, maxlength: '63' }];
  if (!renameOnly) {
    fields.push(
      { name: 'schema', label: t('Schema'), type: 'select', required: true, options: choices(options.schemas) },
      { name: 'owner', label: t('Owner'), type: 'select', required: true, options: () => roleOptions(ctx) },
      ...(isDomain ?
        [
            { name: 'default', label: t('Default'), hint: t('Empty: no default.') },
            { name: 'not_null', label: 'NOT NULL', type: 'checkbox' },
          ] :
        []),
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    );
  }
  const info = renameOnly ?
    [] :
    [
        [t('Kind'), TYPE_KIND_LABEL[props.kind] ?? props.kind],
        ...details(props),
        ...(props.extension ? [[t('Extension'), props.extension]] : []),
        [t('Used by columns'), shortList(props, 'columns') || '–'],
        [t('Used by'), shortList(props, 'dependents') || '–'],
      ];
  openObjectDialog({
    title: renameOnly ?
      t('Rename “{name}”', { name: m.name }) :
      t('{kind} “{name}”', { kind: TYPE_KIND_LABEL[props.kind] ?? props.kind, name: `${m.schema}.${m.name}` }),
    context: ctx,
    kind: kindOf(m),
    info,
    fields,
    initial: { ...props, default: props.default ?? '', comment: props.comment ?? '' },
    target: targetOf(m),
    submitLabel: renameOnly ? t('Rename') : t('Save'),
    successMessage: (values) => t('“{name}” saved', { name: values.name ?? m.name }),
    onDone: (_result, values) => {
      const schema = values.schema ?? m.schema;
      if (schema !== m.schema) showTypes(m, m.schema, m.kind);
      showTypes(m, schema, m.kind, values.name ?? m.name);
    },
  });
}

/** Dialog for an action of a type or domain (POST .../action/:action). */
async function typeAction(node, { action, title, fields, submitLabel, successMessage, transform = null, needs = null }) {
  const m = node.metadata;
  let props = null;
  if (needs) {
    try {
      props = await properties(m);
    } catch {
      return;
    }
  }
  openObjectDialog({
    title,
    context: context(m),
    kind: kindOf(m),
    action,
    target: targetOf(m),
    fields: typeof fields === 'function' ? fields(props) : fields,
    transform,
    submitLabel,
    successMessage: () => successMessage,
    onDone: () => showTypes(m, m.schema, m.kind, m.name),
  });
}

const select = (name, label, values) => ({ name, label, type: 'select', required: true, options: choices(values) });
const cascadeField = { name: 'cascade', label: t('Also change typed tables (CASCADE)'), type: 'checkbox' };

export function addEnumValue({ node }) {
  const m = node.metadata;
  return typeAction(node, {
    action: 'add_value',
    title: t('Add value to “{name}”', { name: `${m.schema}.${m.name}` }),
    needs: true,
    fields: (props) => [
      { name: 'value', label: t('Value'), required: true },
      {
        name: 'position',
        label: t('Position'),
        type: 'select',
        emptyLabel: t('(at the end)'),
        options: async () => [
          ...props.values.map((v) => [`before:${v}`, t('Before “{value}”', { value: v })]),
          ...props.values.map((v) => [`after:${v}`, t('After “{value}”', { value: v })]),
        ],
      },
    ],
    transform: ({ position, ...values }) => {
      if (!position) return values;
      const at = position.indexOf(':');
      return { ...values, [position.slice(0, at)]: position.slice(at + 1) };
    },
    submitLabel: t('Add'),
    successMessage: t('Value added'),
  });
}

export function renameEnumValue({ node }) {
  const m = node.metadata;
  return typeAction(node, {
    action: 'rename_value',
    title: t('Rename value of “{name}”', { name: `${m.schema}.${m.name}` }),
    needs: true,
    fields: (props) => [select('value', t('Value'), props.values), { name: 'new_value', label: t('New name'), required: true }],
    submitLabel: t('Rename'),
    successMessage: t('Value renamed'),
  });
}

export async function addAttribute({ node }) {
  const m = node.metadata;
  let options;
  try {
    options = await typeOptions(m);
  } catch {
    return;
  }
  typeAction(node, {
    action: 'add_attribute',
    title: t('Add attribute to “{name}”', { name: `${m.schema}.${m.name}` }),
    fields: [
      { name: 'name', label: t('Name'), required: true, maxlength: '63' },
      { name: 'type', label: t('Type'), required: true, suggestions: options.types, placeholder: 'integer' },
      { name: 'length', label: t('Length/precision'), placeholder: '20' },
      cascadeField,
    ],
    submitLabel: t('Add'),
    successMessage: t('Attribute added'),
  });
}

export function renameAttribute({ node }) {
  const m = node.metadata;
  return typeAction(node, {
    action: 'rename_attribute',
    title: t('Rename attribute of “{name}”', { name: `${m.schema}.${m.name}` }),
    needs: true,
    fields: (props) => [
      select('name', t('Attribute'), props.attributes.map((a) => a.name)),
      { name: 'new_name', label: t('New name'), required: true, maxlength: '63' },
      cascadeField,
    ],
    submitLabel: t('Rename'),
    successMessage: t('Attribute renamed'),
  });
}

export function dropAttribute({ node }) {
  const m = node.metadata;
  return typeAction(node, {
    action: 'drop_attribute',
    title: t('Remove attribute of “{name}”', { name: `${m.schema}.${m.name}` }),
    needs: true,
    fields: (props) => [select('name', t('Attribute'), props.attributes.map((a) => a.name)), cascadeField],
    submitLabel: t('Remove'),
    successMessage: t('Attribute removed'),
  });
}

export function addDomainConstraint({ node }) {
  const m = node.metadata;
  return typeAction(node, {
    action: 'add_constraint',
    title: t('Add CHECK constraint to “{name}”', { name: `${m.schema}.${m.name}` }),
    fields: [
      { name: 'name', label: t('Name'), maxlength: '63', hint: t('Empty: chosen by PostgreSQL.') },
      { name: 'check', label: t('CHECK expression'), required: true, placeholder: 'VALUE > 0', hint: t('VALUE stands for the value being checked.') },
      { name: 'not_valid', label: t('NOT VALID (do not check existing values now)'), type: 'checkbox' },
    ],
    submitLabel: t('Add'),
    successMessage: t('Constraint added'),
  });
}

const constraintNames = (props, filter = () => true) => props.constraints.filter(filter).map((c) => c.name);

export function validateDomainConstraint({ node }) {
  const m = node.metadata;
  return typeAction(node, {
    action: 'validate_constraint',
    title: t('Validate constraint of “{name}”', { name: `${m.schema}.${m.name}` }),
    needs: true,
    fields: (props) => [select('name', t('Constraint'), constraintNames(props, (c) => !c.validated))],
    submitLabel: t('Validate'),
    successMessage: t('Constraint validated'),
  });
}

export function renameDomainConstraint({ node }) {
  const m = node.metadata;
  return typeAction(node, {
    action: 'rename_constraint',
    title: t('Rename constraint of “{name}”', { name: `${m.schema}.${m.name}` }),
    needs: true,
    fields: (props) => [select('name', t('Constraint'), constraintNames(props)), { name: 'new_name', label: t('New name'), required: true, maxlength: '63' }],
    submitLabel: t('Rename'),
    successMessage: t('Constraint renamed'),
  });
}

export function dropDomainConstraint({ node }) {
  const m = node.metadata;
  return typeAction(node, {
    action: 'drop_constraint',
    title: t('Remove constraint of “{name}”', { name: `${m.schema}.${m.name}` }),
    needs: true,
    fields: (props) => [select('name', t('Constraint'), constraintNames(props))],
    submitLabel: t('Remove'),
    successMessage: t('Constraint removed'),
  });
}

export function dropType({ node }) {
  const m = node.metadata;
  const ctx = context(m);
  confirmDropDialog({
    title: m.kind === 'domain' ? t('Delete domain') : t('Delete type'),
    context: ctx,
    kind: kindOf(m),
    target: targetOf(m),
    message: t('Really delete “{name}”?', { name: `${m.schema}.${m.name}` }),
    warning: properties(m, { toast: false }).then((props) => {
      const [columns, dependents] = [shortList(props, 'columns'), shortList(props, 'dependents')];
      return [
        columns && `${t('Columns using it (dropped with CASCADE):')} ${columns}`,
        dependents && `${t('Depending on it (dropped with CASCADE):')} ${dependents}`,
      ]
        .filter(Boolean)
        .join('\n') || null;
    }),
    cascadeLabel: t('Also drop columns and objects using it (CASCADE)'),
    successMessage: t('“{name}” deleted', { name: m.name }),
    onDone: () => showTypes(m, m.schema, m.kind),
  });
}

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Triggers of tables and views: create, properties (rename, comment),
// enable/disable and drop (see Service::DDL::Trigger). The trigger function
// is chosen from the existing functions RETURNS trigger.

import { explainButton } from './ai-explain.js';
import { api } from './api.js';
import { confirmDropDialog, ddlPath, definitionText, openObjectDialog } from './ddl.js';
import { h } from './dom.js';
import { t } from './i18n.js';
import { afterChange } from './structure.js';

const context = (rel) => ({ connId: rel.conn_id, dbname: rel.dbname });
const targetOf = (node) => ({ schema: node.metadata.relation.schema, table: node.metadata.relation.table, name: node.label });
const list = (text) =>
  (text ?? '')
    .split(',')
    .map((v) => v.trim())
    .filter(Boolean);

const TIMING_LABEL = { before: 'BEFORE', after: 'AFTER', instead_of: 'INSTEAD OF' };
const LEVEL_LABEL = { row: 'FOR EACH ROW', statement: 'FOR EACH STATEMENT' };
const ENABLED_LABEL = {
  origin: t('enabled'),
  disabled: t('disabled'),
  replica: t('enabled (replica only)'),
  always: t('enabled (always)'),
};

export const enabledLabel = (mode) => ENABLED_LABEL[mode] ?? mode;

/** @param {{rel: object, tree: object}} spec rel: relation metadata (see objects.js) */
export async function createTrigger({ rel, tree }) {
  const ctx = context(rel);
  let options;
  try {
    options = await api.get(`${ddlPath(ctx, 'trigger')}/options`, { query: { schema: rel.schema, table: rel.table } });
  } catch {
    return;
  }
  const isView = rel.type === 'view';
  openObjectDialog({
    title: t('Create trigger on “{table}”', { table: `${rel.schema}.${rel.table}` }),
    context: ctx,
    kind: 'trigger',
    info: options.functions.length ? [] : [[t('Note'), t('There is no trigger function yet (RETURNS trigger): create one first.')]],
    fields: [
      { name: 'name', label: t('Name'), required: true, maxlength: '63' },
      {
        name: 'timing',
        label: t('Timing'),
        type: 'select',
        required: true,
        options: async () => options.timings.map((v) => [v, TIMING_LABEL[v]]),
        hint: t('INSTEAD OF only on views (row level, without WHEN).'),
      },
      ...options.events.map((event) => ({ name: `event_${event}`, label: event.toUpperCase(), type: 'checkbox' })),
      {
        name: 'update_columns',
        label: t('Only for UPDATE OF columns'),
        suggestions: options.columns ?? [],
        placeholder: 'price, name',
        hint: t('Comma-separated; empty: every UPDATE.'),
      },
      {
        name: 'level',
        label: t('Level'),
        type: 'select',
        required: true,
        options: async () => options.levels.map((v) => [v, LEVEL_LABEL[v]]),
        hint: t('TRUNCATE only per statement.'),
      },
      { name: 'when', label: t('WHEN condition'), placeholder: 'NEW.price IS DISTINCT FROM OLD.price' },
      {
        name: 'function',
        label: t('Trigger function'),
        type: 'select',
        required: true,
        options: async () => options.functions.map((f) => [JSON.stringify([f.schema, f.name]), `${f.schema}.${f.name}()`]),
      },
      { name: 'arguments', label: t('Arguments'), type: 'textarea', hint: t('One per line, passed as text (TG_ARGV).') },
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    ],
    initial: { timing: isView ? 'instead_of' : 'before', level: 'row', event_insert: true, event_update: true },
    transform: (values) => {
      const result = { ...values, schema: rel.schema, table: rel.table };
      result.events = options.events.filter((event) => values[`event_${event}`]);
      for (const event of options.events) delete result[`event_${event}`];
      result.update_columns = list(values.update_columns);
      result.arguments = (values.arguments ?? '').split('\n').filter((line) => line !== '');
      if (values.function) {
        const [schema, name] = JSON.parse(values.function);
        result.function = { schema, name };
      }
      return result;
    },
    successMessage: (values) => t('Trigger “{name}” created', { name: values.name }),
    onDone: () => afterChange(tree, rel, 'triggers'),
  });
}

/** Rename and comment; the definition is shown read-only */
export async function editTrigger({ node, tree, renameOnly = false }) {
  const rel = node.metadata.relation;
  let props;
  try {
    props = await api.get(ddlPath(context(rel), 'trigger'), { query: targetOf(node) });
  } catch {
    return;
  }
  openObjectDialog({
    title: renameOnly ? t('Rename “{name}”', { name: node.label }) : t('Trigger “{name}”', { name: node.label }),
    context: context(rel),
    kind: 'trigger',
    info: renameOnly ?
      [] :
      [
          [
            t('Definition'),
            h(
              'span',
              { class: 'ddl-info-sql' },
              definitionText(props),
              props.definition ? explainButton(() => ({ context: context(rel), sql: props.definition, source: 'trigger', name: props.name })) : null,
            ),
          ],
          [t('State'), enabledLabel(props.enabled)],
          ...(props.function ? [[t('Trigger function'), `${props.function.schema}.${props.function.name}()`]] : []),
          ...(props.inherited ? [[t('Note'), t('Cloned from the trigger of the partitioned table.')]] : []),
        ],
    fields: [
      { name: 'name', label: t('Name'), required: true, maxlength: '63' },
      ...(renameOnly ? [] : [{ name: 'comment', label: t('Comment'), type: 'textarea' }]),
    ],
    initial: { name: props.name, comment: props.comment ?? '' },
    target: targetOf(node),
    submitLabel: renameOnly ? t('Rename') : t('Save'),
    successMessage: (values) => t('“{name}” saved', { name: values.name ?? node.label }),
    onDone: () => afterChange(tree, rel, 'triggers'),
  });
}

/** ENABLE [REPLICA | ALWAYS] TRIGGER */
export function enableTrigger({ node, tree, mode = 'origin' }) {
  const rel = node.metadata.relation;
  openObjectDialog({
    title: t('Enable trigger “{name}”', { name: node.label }),
    context: context(rel),
    kind: 'trigger',
    action: 'enable',
    target: targetOf(node),
    fields: [
      {
        name: 'mode',
        label: t('Fires'),
        type: 'select',
        required: true,
        options: async () => [
          ['origin', t('normally (not during replication)')],
          ['replica', t('only for replicated changes (session_replication_role = replica)')],
          ['always', t('always')],
        ],
      },
    ],
    initial: { mode },
    submitLabel: t('Enable'),
    successMessage: () => t('Trigger “{name}” enabled', { name: node.label }),
    onDone: () => afterChange(tree, rel, 'triggers'),
  });
}

export function disableTrigger({ node, tree }) {
  const rel = node.metadata.relation;
  confirmDropDialog({
    title: t('Disable trigger'),
    context: context(rel),
    kind: 'trigger',
    action: 'disable',
    cascade: false,
    target: targetOf(node),
    message: t('Disable trigger “{name}” on “{table}”? It stays defined but does not fire.', {
      name: node.label,
      table: `${rel.schema}.${rel.table}`,
    }),
    submitLabel: t('Disable'),
    successMessage: t('Trigger “{name}” disabled', { name: node.label }),
    onDone: () => afterChange(tree, rel, 'triggers'),
  });
}

export function dropTrigger({ node, tree }) {
  const rel = node.metadata.relation;
  confirmDropDialog({
    title: t('Delete trigger'),
    context: context(rel),
    kind: 'trigger',
    target: targetOf(node),
    cascade: false,
    message: t('Really delete trigger “{name}” on “{table}”?', { name: node.label, table: `${rel.schema}.${rel.table}` }),
    successMessage: t('“{name}” deleted', { name: node.label }),
    onDone: () => afterChange(tree, rel, 'triggers'),
  });
}

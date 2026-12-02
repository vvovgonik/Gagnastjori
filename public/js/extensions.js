// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Extensions of a database: install (with schema, version, CASCADE),
// properties (update, move, comment) and remove (see Service::DDL::Extension).

import { api } from './api.js';
import { confirmDropDialog, ddlPath, nodeId, openObjectDialog } from './ddl.js';
import { h } from './dom.js';
import { fieldRow } from './forms.js';
import { t } from './i18n.js';
import { getTree } from './workspace.js';

const context = (m) => ({ connId: m.conn_id, dbname: m.dbname });
const choices = (values) => async () => (values ?? []).map((v) => [v, v]);
const MAX_SHOWN = 10;

/** Reload the extensions folder of a database and select an extension in it. */
async function showExtension(m, name) {
  const tree = getTree();
  if (!tree) return;
  const dbId = nodeId('conn', m.conn_id, 'db', m.dbname);
  await tree.refresh(dbId);
  if (!name || !tree.get(dbId)) return;
  await tree.expand(dbId);
  await tree.expand(`${dbId}/folder/extensions`);
  tree.select(nodeId('conn', m.conn_id, 'db', m.dbname, 'extension', name), { focus: true });
}

/** Why the current user may not install an extension (null if they may). */
function rightsWarning(ext, options) {
  if (options.is_superuser) return null;
  if (!ext.trusted) return t('Only superusers can install “{name}” (not a trusted extension).', { name: ext.name });
  if (!options.can_create) return t('Installing needs the CREATE privilege on the database.');
  return null;
}

/**
 * Name and version fields of the install dialog: choosing an extension shows
 * its description, requirements and rights and offers its versions.
 */
function extensionPicker(options) {
  const available = options.available.filter((ext) => !ext.installed_version);
  const byName = Object.fromEntries(available.map((ext) => [ext.name, ext]));
  const nameSelect = h(
    'select',
    { name: 'name' },
    ...available.map((ext) => h('option', { value: ext.name, text: `${ext.name} (${ext.default_version})` })),
  );
  const versionSelect = h('select', { name: 'version' });
  const about = h('small', { class: 'field-hint' });
  const warning = h('p', { class: 'ddl-warning', hidden: true });

  const update = () => {
    const ext = byName[nameSelect.value];
    if (!ext) return;
    versionSelect.replaceChildren(
      h('option', { value: '', text: t('Default ({version})', { version: ext.default_version }) }),
      ...ext.versions.filter((v) => v !== ext.default_version).map((v) => h('option', { value: v, text: v })),
    );
    about.textContent = [
      ext.comment,
      ext.requires.length && t('Requires: {extensions}', { extensions: ext.requires.join(', ') }),
      ext.schema && t('Always installed in schema {schema}.', { schema: ext.schema }),
      ext.trusted && t('Trusted: users with CREATE on the database may install it.'),
    ]
      .filter(Boolean)
      .join(' · ');
    const text = rightsWarning(ext, options);
    warning.textContent = text ?? '';
    warning.hidden = !text;
  };
  nameSelect.addEventListener('change', update);
  update();

  const nameRow = fieldRow('name', `${t('Extension')} *`, nameSelect);
  nameRow.querySelector('.field-error').before(about);
  return {
    empty: !available.length,
    name: { element: h('div', { class: 'ddl-extension' }, nameRow, warning), value: () => nameSelect.value },
    version: { element: fieldRow('version', t('Version'), versionSelect), value: () => versionSelect.value },
  };
}

/** @param {{m: {conn_id: number, dbname: string}}} spec */
export async function createExtension({ m }) {
  const ctx = context(m);
  let options;
  try {
    options = await api.get(`${ddlPath(ctx, 'extension')}/options`);
  } catch {
    return;
  }
  const picker = extensionPicker(options);
  openObjectDialog({
    title: t('Install extension in “{database}”', { database: m.dbname }),
    context: ctx,
    kind: 'extension',
    info: picker.empty ? [[t('Note'), t('All available extensions are installed already.')]] : [],
    fields: [
      { name: 'name', type: 'custom', create: () => picker.name },
      { name: 'version', type: 'custom', create: () => picker.version },
      {
        name: 'schema',
        label: t('Schema'),
        type: 'select',
        options: choices(options.schemas),
        emptyLabel: t('(default)'),
        hint: t('Where the objects of the extension are created.'),
      },
      { name: 'cascade', label: t('Also install required extensions (CASCADE)'), type: 'checkbox' },
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    ],
    transform: (values) => ({ ...values, cascade: values.cascade || undefined }),
    submitLabel: t('Install'),
    successMessage: (values) => t('Extension “{name}” installed', { name: values.name }),
    onDone: (_result, values) => showExtension(m, values.name),
  });
}

/** @param {{node: object}} spec */
export async function editExtension({ node }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = { name: m.extension };
  let props;
  let options;
  try {
    [props, options] = await Promise.all([
      api.get(ddlPath(ctx, 'extension'), { query: target }),
      api.get(`${ddlPath(ctx, 'extension')}/options`),
    ]);
  } catch {
    return;
  }
  const list = (values) => (values.length ? values.join(', ') : '–');
  openObjectDialog({
    title: t('Extension “{name}”', { name: m.extension }),
    context: ctx,
    kind: 'extension',
    info: [
      [t('Description'), props.description],
      [t('Default version'), props.default_version],
      [t('Objects'), String(props.members)],
      [t('Requires'), list(props.requires)],
      [t('Required by'), list(props.required_by)],
    ],
    fields: [
      {
        name: 'version',
        label: t('Version'),
        type: 'select',
        required: true,
        options: async () => [[props.version, props.version], ...props.update_versions.map((v) => [v, t('Update to {version}', { version: v })])],
        hint: props.update_versions.length ? null : t('No update available.'),
      },
      // Only relocatable extensions can change their schema
      ...(props.relocatable ?
        [{ name: 'schema', label: t('Schema'), type: 'select', required: true, options: choices(options.schemas) }] :
        []),
      { name: 'comment', label: t('Comment'), type: 'textarea' },
    ],
    initial: { version: props.version, schema: props.schema, comment: props.comment ?? '' },
    target,
    successMessage: () => t('“{name}” saved', { name: m.extension }),
    onDone: () => showExtension(m, m.extension),
  });
}

export function dropExtension({ node }) {
  const m = node.metadata;
  const ctx = context(m);
  const target = { name: m.extension };
  confirmDropDialog({
    title: t('Remove extension'),
    context: ctx,
    kind: 'extension',
    target,
    message: t('Really remove extension “{name}” with all its objects from “{database}”?', { name: m.extension, database: m.dbname }),
    warning: api.get(ddlPath(ctx, 'extension'), { query: target, toast: false }).then((props) => {
      const dependents = [...props.required_by.map((name) => t('extension {name}', { name })), ...props.dependents];
      if (!dependents.length) return null;
      const shown = dependents.slice(0, MAX_SHOWN).join(', ');
      const more = dependents.length > MAX_SHOWN ? ' …' : '';
      return `${t('Depending on it (dropped with CASCADE):')} ${shown}${more}`;
    }),
    submitLabel: t('Remove'),
    successMessage: t('Extension “{name}” removed', { name: m.extension }),
    onDone: () => showExtension(m, null),
  });
}

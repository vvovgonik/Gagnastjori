// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Index overview of a schema or of the database (GET .../maintenance/indexes,
// Controller::Maintenance): size, scans since the last statistics reset and
// validity, as help to decide which indexes to rebuild or drop. Invalid
// indexes (pg_index.indisvalid = false) can be rebuilt (REINDEX INDEX
// CONCURRENTLY) or deleted, leftovers of a failed REINDEX CONCURRENTLY
// (…_ccnew, …_ccold) deleted - each with SQL preview.

import { api } from './api.js';
import { confirmDropDialog, databasePath } from './ddl.js';
import { openDialog } from './dialog.js';
import { h } from './dom.js';
import { formatBytes, formatCount } from './format.js';
import { statusBox } from './forms.js';
import { t, tn } from './i18n.js';
import { indexStatus } from './index-status.js';

const STATUS_LABEL = {
  leftover: () => t('Leftover of a failed rebuild'),
  invalid: () => t('INVALID'),
  unused: () => t('Not used'),
  valid: () => t('valid'),
};

/** Ask to rebuild an invalid index (REINDEX INDEX CONCURRENTLY). */
export function rebuildInvalidIndex(context, index, onDone) {
  confirmDropDialog({
    title: t('Rebuild index'),
    context,
    kind: 'index',
    action: 'reindex',
    submitLabel: t('Rebuild'),
    cascade: false,
    options: [{ name: 'concurrently', label: t('CONCURRENTLY (does not block writes, takes longer)'), checked: true }],
    target: { schema: index.schema, name: index.name },
    message: t('Rebuild the invalid index “{name}” from the table data (REINDEX)?', { name: index.name }),
    notes: [t('If the index is invalid because a unique index found duplicates, the rebuild fails again: remove the duplicates first or delete the index.')],
    successMessage: t('Index “{name}” rebuilt', { name: index.name }),
    onDone,
  });
}

/** Ask to delete a leftover of a failed REINDEX CONCURRENTLY (…_ccnew/…_ccold) or an invalid index. */
export function dropInvalidIndex(context, index, onDone) {
  confirmDropDialog({
    title: t('Delete index'),
    context,
    kind: 'index',
    cascade: false,
    options: [{ name: 'concurrently', label: t('CONCURRENTLY (does not block writes; not together with CASCADE)'), checked: !index.is_partitioned }],
    target: { schema: index.schema, name: index.name },
    message: index.is_leftover ?
      t('Delete “{name}”, the leftover of a failed REINDEX CONCURRENTLY? The original index stays.', { name: index.name }) :
      t('Really delete the invalid index “{name}”?', { name: index.name }),
    successMessage: t('Index “{name}” deleted', { name: index.name }),
    onDone,
  });
}

/**
 * Dialog with the indexes of a schema or (no schema) of the database.
 * @param {{connId: number|string, dbname: string}} context
 * @param {string|null} schema
 * @param {string} label  what is shown
 */
export function openIndexOverview(context, schema, label) {
  const status = statusBox();
  const onlyProblems = h('input', { type: 'checkbox', name: 'problems' });
  const tbody = h('tbody');
  const note = h('p', { class: 'field-hint' });
  let rows = [];

  const render = () => {
    const shown = onlyProblems.checked ? rows.filter((row) => indexStatus(row) !== 'valid') : rows;
    tbody.replaceChildren(
      ...shown.map((row) => {
        const state = indexStatus(row);
        const actions = [];
        if (!row.is_valid && !row.is_leftover) {
          actions.push(h('button', { class: 'btn btn-small', type: 'button', text: t('Rebuild …'), on: { click: () => rebuildInvalidIndex(context, row, load) } }));
        }
        if (!row.is_valid) {
          actions.push(h('button', { class: 'btn btn-small btn-danger-outline', type: 'button', text: t('Delete …'), on: { click: () => dropInvalidIndex(context, row, load) } }));
        }
        return h(
          'tr',
          { class: `index-overview-${state}` },
          h('td', { class: 'mono', text: schema ? row.table : `${row.schema}.${row.table}` }),
          h('td', { class: 'mono', text: row.name, title: row.definition }),
          h('td', { class: 'num', text: formatBytes(row.size_bytes) }),
          h('td', { class: 'num', text: row.scans === null ? '–' : formatCount(row.scans) }),
          h('td', { text: STATUS_LABEL[state]() }),
          h('td', { class: 'index-overview-actions' }, ...actions),
        );
      }),
    );
    if (!shown.length) tbody.append(h('tr', {}, h('td', { colspan: '6', text: onlyProblems.checked ? t('No problems found.') : t('No indexes.') })));
  };

  async function load() {
    try {
      const query = schema ? { schema } : {};
      const answer = await api.get(`${databasePath(context)}/maintenance/indexes`, { query, toast: false });
      rows = answer.indexes;
      const problems = rows.filter((row) => !row.is_valid).length;
      note.textContent = [
        problems ?
          tn(
              '{n} invalid index – rebuild or delete it; it costs writes but is not used for queries.',
              '{n} invalid indexes – rebuild or delete them; they cost writes but are not used for queries.',
              problems,
            ) :
          null,
        t('Scans count since the last statistics reset; unused indexes that do not enforce a constraint are candidates for deletion.'),
        answer.truncated ? t('Only the first {n} indexes are shown.', { n: rows.length }) : null,
      ]
        .filter(Boolean)
        .join(' ');
      status.hide();
      render();
    } catch (err) {
      status.show('error', err.message, err.detail);
    }
  }

  onlyProblems.addEventListener('change', render);
  const header = [t('Table'), t('Index'), t('Size'), t('Scans'), t('Status'), ''];
  const body = h(
    'div',
    { class: 'form-grid index-overview' },
    h('p', { class: 'maintenance-target', text: label }),
    h('label', { class: 'checkbox' }, onlyProblems, h('span', { text: t('Only invalid and unused indexes') })),
    status.element,
    h('div', { class: 'index-overview-scroll' }, h('table', {}, h('thead', {}, h('tr', {}, ...header.map((text) => h('th', { text })))), tbody)),
    note,
  );
  openDialog({
    title: t('Index overview'),
    className: 'dialog-index-overview',
    body,
    buttons: [{ label: t('Refresh'), action: () => load() }, { label: t('Close') }],
  });
  load();
}

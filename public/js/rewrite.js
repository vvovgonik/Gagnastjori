// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Rewrite a table to give space back (bloat) or to order it by an index
// (POST .../maintenance/rewrite, Service::Maintenance::rewrite_sql): up to
// PostgreSQL 18 VACUUM FULL or CLUSTER, from 19 on REPACK (also
// CONCURRENTLY). The dialog tells the size, the extra disk space and the
// locks first, runs outside a transaction, can cancel and shows the size
// before and after.

import { api } from './api.js';
import { databasePath } from './ddl.js';
import { openDialog } from './dialog.js';
import { h } from './dom.js';
import { formatBytes, formatDecimal } from './format.js';
import { statusBox } from './forms.js';
import { t } from './i18n.js';
import { showToast } from './toast.js';

const REPACK_VERSION = 190000;

/**
 * @param {{context: {connId: number|string, dbname: string}, schema: string, table: string,
 *   kind?: string, onDone?: () => void}} spec  kind: table | partitioned_table | materialized_view
 */
export async function openRewrite({ context, schema, table, kind = 'table', onDone }) {
  const url = `${databasePath(context)}/maintenance/rewrite`;
  let server;
  let indexes;
  let current;
  try {
    [server, indexes, current] = await Promise.all([
      api.get(`${databasePath(context)}/maintenance/options`, { toast: false }),
      api.get(`${databasePath(context)}/tables/${encodeURIComponent(schema)}/${encodeURIComponent(table)}/indexes`, { toast: false }),
      api.post(url, { tables: [[schema, table]], preview: true }, { toast: false }),
    ]);
  } catch (err) {
    showToast(err.message, { type: 'error', detail: err.detail });
    return;
  }
  const repack = server.server_version_num >= REPACK_VERSION;
  const specs = server.rewrite ?? [];
  const clustered = indexes.find((index) => index.metadata.is_clustered)?.label ?? null;
  const commands = repack ?
    { none: 'REPACK', index: 'REPACK USING INDEX' } :
    { none: 'VACUUM FULL', index: 'CLUSTER' };

  const radio = (value, label, checked) =>
    h('label', { class: 'checkbox' }, h('input', { type: 'radio', name: 'order', value, checked }), h('span', { text: label }));
  const orderNone = radio('none', t('Without order – give the space back ({command})', { command: commands.none }), true);
  const orderIndex = radio('index', t('Order the rows by an index ({command})', { command: commands.index }), false);
  const indexSelect = h(
    'select',
    { name: 'index', 'aria-label': t('Index') },
    h('option', { value: '', text: clustered ? t('Clustering index of the table ({name})', { name: clustered }) : t('(choose an index)') }),
    ...indexes.filter((index) => index.metadata.is_valid).map((index) => h('option', { value: index.label, text: index.label })),
  );
  const boxes = new Map();
  const LABELS = {
    verbose: () => t('VERBOSE – show a detailed report'),
    analyze: () => t('ANALYZE – update the planner statistics as well'),
    concurrently: () => t('CONCURRENTLY – keep the table usable while it is rewritten'),
  };
  const options = specs
    .filter((spec) => !(spec.name === 'concurrently' && kind !== 'table'))
    .map((spec) => {
      const box = h('input', { type: 'checkbox', name: spec.name });
      boxes.set(spec.name, box);
      return h('label', { class: 'checkbox', dataset: { field: `options.${spec.name}` } }, box, h('span', { text: LABELS[spec.name]?.() ?? spec.name }), h('small', { class: 'field-error', hidden: true }));
    });
  const notes = h('div', { class: 'maintenance-notes' });
  const sqlBox = h('pre', { class: 'ddl-preview-sql mono', hidden: true });
  const output = h('pre', { class: 'maintenance-output mono', hidden: true });
  const status = statusBox();

  const order = () => (orderIndex.querySelector('input').checked ? 'index' : 'none');
  const request = () => {
    const values = { order: order() };
    if (values.order === 'index' && indexSelect.value) values.index = indexSelect.value;
    for (const [name, box] of boxes) if (box.checked) values[name] = true;
    return { tables: [[schema, table]], options: values };
  };

  const update = () => {
    const byIndex = order() === 'index';
    indexSelect.disabled = !byIndex;
    const analyze = boxes.get('analyze');
    if (analyze) {
      analyze.disabled = byIndex && !repack; // CLUSTER cannot analyze
      if (analyze.disabled) analyze.checked = false;
    }
    renderNotes();
    sqlBox.hidden = true;
  };

  const renderNotes = () => {
    const byIndex = order() === 'index';
    const concurrently = boxes.get('concurrently')?.checked ?? false;
    notes.replaceChildren(
      ...[
        [t('Size now: {size} (table, indexes and TOAST). Rewriting needs about as much free disk space again.', { size: formatBytes(current.size_bytes) }), false],
        concurrently ?
          [t('CONCURRENTLY: reads and writes go on (SHARE UPDATE EXCLUSIVE); the table is locked exclusively only for the final swap. It needs a primary key or replica identity, is not possible for unlogged and partitioned tables, and is not MVCC-safe: transactions with an older snapshot may see the table empty afterwards.'), true] :
          [t('The table is locked exclusively (ACCESS EXCLUSIVE) for the whole rewrite – no reads, no writes.'), true],
        [t('Autovacuum never rewrites a table; plain VACUUM makes the space reusable and is usually enough. Rewrite only heavily bloated tables, or to order the rows by an index.'), false],
        byIndex && !indexSelect.value && !clustered ? [t('The table has no clustering index: choose an index.'), true] : null,
        repack ? [t('From PostgreSQL 19 on REPACK replaces VACUUM FULL (deprecated) and CLUSTER.'), false] : null,
      ]
        .filter(Boolean)
        .map(([text, warning]) => h('p', { class: warning ? 'ai-sql-modifying' : 'field-hint', text })),
    );
  };

  let runId = null;
  const previewButton = h('button', { class: 'btn', type: 'button', text: t('Show SQL'), on: { click: () => showSql() } });
  const runButton = h('button', { class: 'btn btn-primary', type: 'button', text: t('Rewrite table'), on: { click: () => execute() } });
  const cancelButton = h('button', { class: 'btn btn-danger-outline', type: 'button', text: t('■ Cancel'), hidden: true, on: { click: () => cancelRun() } });

  const fieldErrors = (fields) => {
    for (const label of body.querySelectorAll('[data-field]')) {
      const box = label.querySelector('.field-error');
      const message = fields?.[label.dataset.field];
      box.hidden = !message;
      box.textContent = message ?? '';
    }
  };

  async function showSql() {
    try {
      const answer = await api.post(url, { ...request(), preview: true }, { toast: false });
      sqlBox.textContent = `${answer.sql.join(';\n')};`;
      sqlBox.hidden = false;
      fieldErrors({});
      status.hide();
    } catch (err) {
      fieldErrors(err.fields);
      status.show('error', err.message, err.detail);
    }
  }

  async function execute() {
    runId = crypto.randomUUID();
    runButton.disabled = true;
    previewButton.disabled = true;
    cancelButton.hidden = false;
    output.hidden = true;
    status.show('info', t('Running …'));
    try {
      const answer = await api.post(url, { ...request(), run_id: runId }, { toast: false });
      sqlBox.textContent = `${answer.sql.join(';\n')};`;
      sqlBox.hidden = false;
      const saved = answer.size_before ? (1 - answer.size_after / answer.size_before) * 100 : 0;
      status.show(
        'success',
        t('Done in {ms} ms.', { ms: answer.duration_ms }),
        answer.size_after === undefined ?
          null :
          t('Size: {before} → {after} ({saved} % less)', { before: formatBytes(answer.size_before), after: formatBytes(answer.size_after), saved: formatDecimal(saved) }),
      );
      current = { size_bytes: answer.size_after };
      renderNotes();
      showNotices(answer.notices);
      fieldErrors({});
      showToast(t('Table {name} rewritten', { name: `${schema}.${table}` }), { type: 'success' });
      onDone?.();
    } catch (err) {
      fieldErrors(err.fields);
      status.show('error', err.sqlstate === '57014' ? t('Cancelled.') : err.message, [err.detail, err.hint].filter(Boolean).join('\n') || null);
      showNotices(err.notices);
    } finally {
      runId = null;
      runButton.disabled = false;
      previewButton.disabled = false;
      cancelButton.hidden = true;
    }
  }

  function showNotices(notices) {
    output.textContent = (notices ?? []).join('\n\n');
    output.hidden = !notices?.length;
  }

  async function cancelRun() {
    if (!runId) return;
    try {
      await api.post(`${databasePath(context)}/query/cancel`, { run_id: runId }, { toast: false });
    } catch {
      // the run ended meanwhile
    }
  }

  const body = h(
    'div',
    { class: 'form-grid maintenance-form' },
    h('p', { class: 'maintenance-target', text: t('Table {name}', { name: `${schema}.${table}` }) }),
    orderNone,
    orderIndex,
    h('label', { class: 'field' }, h('span', { text: t('Index') }), indexSelect),
    ...options,
    notes,
    h('div', { class: 'ai-sql-actions' }, previewButton, runButton, cancelButton),
    sqlBox,
    status.element,
    output,
  );
  body.addEventListener('change', update);
  update();
  openDialog({ title: t('Rewrite table'), className: 'dialog-maintenance', body, buttons: [{ label: t('Close') }] });
}

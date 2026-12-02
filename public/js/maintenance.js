// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Routine maintenance: VACUUM, ANALYZE and REINDEX for tables, a schema or
// the whole database, REINDEX also for the system catalogs (POST
// .../maintenance/:command, Controller::Maintenance). The dialog offers the
// options of the server version, shows the statement (preview), runs it
// outside a transaction, can cancel it and shows the messages of the server
// (VERBOSE output, skipped tables).

import { api } from './api.js';
import { databasePath } from './ddl.js';
import { openDialog } from './dialog.js';
import { h } from './dom.js';
import { statusBox } from './forms.js';
import { t } from './i18n.js';
import { maintenanceRequest, NOT_WITH_FULL, NOT_WITH_SYSTEM } from './maintenance-request.js';
import { showToast } from './toast.js';

const optionsCache = new Map(); // "connId/dbname" → promise of the options

const LABELS = {
  full: () => t('FULL – rewrite the table and give the space back to the operating system'),
  freeze: () => t('FREEZE – freeze all rows (as for a wraparound vacuum)'),
  verbose: () => t('VERBOSE – show a detailed report'),
  analyze: () => t('ANALYZE – update the planner statistics as well'),
  skip_locked: () => t('SKIP_LOCKED – skip tables that are locked'),
  index_cleanup: () => t('Index cleanup (INDEX_CLEANUP)'),
  truncate: () => t('TRUNCATE – give empty pages at the end back to the operating system'),
  process_toast: () => t('PROCESS_TOAST – include the TOAST table'),
  process_main: () => t('PROCESS_MAIN – include the table itself'),
  parallel: () => t('Parallel workers for the indexes (PARALLEL)'),
  buffer_usage_limit: () => t('Buffer limit (BUFFER_USAGE_LIMIT)'),
  disable_page_skipping: () => t('DISABLE_PAGE_SKIPPING – do not skip any page'),
  concurrently: () => t('CONCURRENTLY – do not block writes (takes longer)'),
  tablespace: () => t('Move the indexes to tablespace (TABLESPACE)'),
};

const HINTS = {
  truncate: () => t('Needs a short exclusive lock at the end; switch off on busy tables.'),
  parallel: () => t('Empty: PostgreSQL decides; 0: no parallel workers.'),
  buffer_usage_limit: () => t('e.g. 256kB, 16MB; 0: no limit; empty: vacuum_buffer_usage_limit.'),
  disable_page_skipping: () => t('Only when data corruption is suspected.'),
  skip_locked: () => t('Without it VACUUM waits for locks of other sessions.'),
};

const TITLES = { vacuum: 'VACUUM', analyze: 'ANALYZE', reindex: 'REINDEX' };

/** Notes of the REINDEX dialog on the locks, by target and CONCURRENTLY. */
function reindexNotes(target, concurrently) {
  if (target.system) {
    return [t('REINDEX SYSTEM rebuilds the indexes of the system catalogs with exclusive locks – other sessions of the database have to wait. Only when catalog indexes are suspected to be corrupt.')];
  }
  return [
    concurrently ?
      t('CONCURRENTLY does not block writes but takes longer: each index is built with two passes over the table, and a table can have only one index build at a time. If it fails, an invalid index (…_ccnew) is left behind – delete it or rebuild again.') :
      t('Without CONCURRENTLY writes to the table are blocked while its indexes are rebuilt, and each index is locked exclusively (ACCESS EXCLUSIVE): queries that would use it wait.'),
    target.tables ? t('The indexes of the TOAST table are rebuilt as well.') : null,
    !target.tables && concurrently ? t('With CONCURRENTLY the system catalogs are skipped.') : null,
  ].filter(Boolean);
}

function maintenanceOptions(context) {
  const key = `${context.connId}/${context.dbname}`;
  if (!optionsCache.has(key)) {
    const promise = api.get(`${databasePath(context)}/maintenance/options`, { toast: false });
    promise.catch(() => optionsCache.delete(key));
    optionsCache.set(key, promise);
  }
  return optionsCache.get(key);
}

/**
 * Dialog for VACUUM, ANALYZE or REINDEX.
 * @param {{context: {connId: number|string, dbname: string}, command: 'vacuum'|'analyze'|'reindex',
 *   target: {tables?: Array<[string, string]>, schema?: string, system?: boolean}, label: string, onDone?: () => void,
 *   preset?: Record<string, boolean|string>, columns?: string[]}} spec
 *   target: some tables (REINDEX: one), a schema, nothing for the whole database or (REINDEX)
 *   system for its system catalogs; label: what is maintained; preset: initial values of options (e.g. {freeze: true});
 *   columns: initial columns of an ANALYZE of one table
 */
export async function openMaintenance({ context, command, target, label, onDone, preset = {}, columns: presetColumns = [] }) {
  let server;
  try {
    server = await maintenanceOptions(context);
  } catch (err) {
    showToast(err.message, { type: 'error', detail: err.detail });
    return;
  }
  const specs = (server[command] ?? []).filter((spec) => !(target.system && NOT_WITH_SYSTEM.includes(spec.name)));
  const url = `${databasePath(context)}/maintenance/${command}`;
  const inputs = new Map();
  const field = (spec) => {
    let input;
    if (spec.type === 'bool') {
      input = h('input', { type: 'checkbox', name: spec.name, checked: Boolean(preset[spec.name] ?? spec.initial ?? spec.default) });
    } else if (spec.type === 'name') {
      input = h('select', { name: spec.name }, new Option(t('(unchanged)'), ''), ...(spec.choices ?? []).map((choice) => new Option(choice, choice)));
    } else if (spec.type === 'choice') {
      input = h('select', { name: spec.name }, new Option(t('(default)'), ''), ...spec.choices.map((choice) => new Option(choice.toUpperCase(), choice)));
    } else {
      input = h('input', {
        name: spec.name,
        type: spec.type === 'integer' ? 'number' : 'text',
        min: spec.min ?? null,
        max: spec.max ?? null,
        placeholder: spec.type === 'size' ? '256kB' : '',
        autocomplete: 'off',
        spellcheck: 'false',
      });
    }
    inputs.set(spec.name, input);
    const text = LABELS[spec.name]?.() ?? spec.name.toUpperCase();
    const hint = HINTS[spec.name]?.();
    if (spec.type === 'bool') {
      return h('label', { class: 'checkbox', dataset: { field: spec.name } }, input, h('span', { text: text }), hint ? h('small', { class: 'field-hint', text: hint }) : null);
    }
    return h('label', { class: 'field', dataset: { field: spec.name } }, h('span', { text }), input, hint ? h('small', { class: 'field-hint', text: hint }) : null);
  };
  const single = target.tables?.length === 1 && command !== 'reindex';
  const columns = single ?
    h('input', { name: 'columns', autocomplete: 'off', spellcheck: 'false', placeholder: 'id, created_at', value: presetColumns.join(', ') }) :
    null;
  const fullWarning = h('p', {
    class: 'ai-sql-modifying',
    hidden: true,
    text: [
      t('VACUUM FULL locks each table exclusively (ACCESS EXCLUSIVE) while it is rewritten – no reads or writes – and needs about as much free disk space as the table. Plain VACUUM is usually enough.'),
      specs.find((spec) => spec.name === 'full')?.deprecated ? t('From PostgreSQL 19 on VACUUM FULL is deprecated; use REPACK.') : null,
    ]
      .filter(Boolean)
      .join(' '),
  });
  const skipWarning = h('p', { class: 'ai-sql-modifying', hidden: true, text: t('DISABLE_PAGE_SKIPPING reads every page of the table; only when data corruption is suspected.') });
  const reindexBox = h('div', { class: 'maintenance-notes', hidden: command !== 'reindex' });
  const notSuperuser = command === 'reindex' && target.system && !server.is_superuser;
  const sqlBox = h('pre', { class: 'ddl-preview-sql mono', hidden: true });
  const output = h('pre', { class: 'maintenance-output mono', hidden: true });
  const status = statusBox();
  const values = () => Object.fromEntries([...inputs].map(([name, input]) => [name, input.type === 'checkbox' ? input.checked : input.value]));
  const request = () => maintenanceRequest(specs, values(), target, columns?.value ?? '');

  const update = () => {
    const full = inputs.get('full')?.checked ?? false;
    const analyze = inputs.get('analyze')?.checked ?? command === 'analyze';
    for (const name of NOT_WITH_FULL) if (inputs.has(name)) inputs.get(name).disabled = full;
    if (inputs.has('buffer_usage_limit')) inputs.get('buffer_usage_limit').disabled = full && !analyze;
    if (columns) {
      columns.disabled = !analyze;
      columns.closest('label').hidden = !analyze;
    }
    fullWarning.hidden = !full;
    skipWarning.hidden = !(inputs.get('disable_page_skipping')?.checked && !full);
    if (command === 'reindex') {
      reindexBox.replaceChildren(
        ...reindexNotes(target, inputs.get('concurrently')?.checked ?? false).map((text) => h('p', { class: target.system ? 'ai-sql-modifying' : 'field-hint', text })),
        notSuperuser ? h('p', { class: 'ai-sql-modifying', text: t('Only superusers can rebuild the indexes of the system catalogs.') }) : '',
      );
    }
    sqlBox.hidden = true;
  };

  let runId = null;
  const preview = h('button', { class: 'btn', type: 'button', text: t('Show SQL'), on: { click: () => showSql() } });
  const runLabels = { vacuum: () => t('Run VACUUM'), analyze: () => t('Run ANALYZE'), reindex: () => t('Run REINDEX') };
  const doneLabels = { vacuum: () => t('VACUUM finished'), analyze: () => t('ANALYZE finished'), reindex: () => t('REINDEX finished') };
  const run = h('button', { class: 'btn btn-primary', type: 'button', text: runLabels[command](), disabled: notSuperuser, on: { click: () => execute() } });
  const cancel = h('button', { class: 'btn btn-danger-outline', type: 'button', text: t('■ Cancel'), hidden: true, on: { click: () => cancelRun() } });

  async function showSql() {
    try {
      const answer = await api.post(url, { ...request(), preview: true }, { toast: false });
      sqlBox.textContent = `${answer.sql.join(';\n')};`;
      sqlBox.hidden = false;
      status.hide();
    } catch (err) {
      status.show('error', err.message, err.detail);
    }
  }

  async function execute() {
    runId = crypto.randomUUID();
    run.disabled = true;
    preview.disabled = true;
    cancel.hidden = false;
    output.hidden = true;
    status.show('info', t('Running …'));
    try {
      const answer = await api.post(url, { ...request(), run_id: runId }, { toast: false });
      sqlBox.textContent = `${answer.sql.join(';\n')};`;
      sqlBox.hidden = false;
      status.show('success', t('Done in {ms} ms.', { ms: answer.duration_ms }), answer.notices_collected ? null : t('The messages of the server could not be collected (another maintenance run is collecting).'));
      showNotices(answer.notices);
      showToast(doneLabels[command](), { type: 'success' });
      onDone?.();
    } catch (err) {
      const message = err.sqlstate === '57014' ? t('Cancelled.') : err.message;
      status.show('error', message, [err.detail, err.hint].filter(Boolean).join('\n') || null);
      showNotices(err.notices);
    } finally {
      runId = null;
      run.disabled = notSuperuser;
      preview.disabled = false;
      cancel.hidden = true;
    }
  }

  function showNotices(notices) {
    output.textContent = (notices ?? []).join('\n\n');
    output.hidden = !notices?.length;
  }

  async function cancelRun() {
    if (!runId) return;
    cancel.disabled = true;
    try {
      await api.post(`${databasePath(context)}/query/cancel`, { run_id: runId }, { toast: false });
    } catch {
      // the run ended meanwhile
    } finally {
      cancel.disabled = false;
    }
  }

  const body = h(
    'div',
    { class: 'form-grid maintenance-form' },
    h('p', { class: 'maintenance-target', text: label }),
    ...specs.map(field),
    columns ?
      h('label', { class: 'field', dataset: { field: 'columns' } }, h('span', { text: t('Only these columns (ANALYZE)') }), columns, h('small', { class: 'field-hint', text: t('Column names, separated by commas; empty: all columns.') })) :
      null,
    fullWarning,
    skipWarning,
    reindexBox,
    h('div', { class: 'ai-sql-actions' }, preview, run, cancel),
    sqlBox,
    status.element,
    output,
  );
  body.addEventListener('change', update);
  update();
  openDialog({
    title: TITLES[command],
    className: 'dialog-maintenance',
    body,
    buttons: [{ label: t('Close') }], // a running statement goes on; its end is shown as a toast
  });
}

/** Menu entries VACUUM …, ANALYZE … and (not for several tables) Rebuild indexes … for a target. */
export function maintenanceItems(context, target, label, onDone) {
  return [
    { label: t('VACUUM …'), perm: 'maintenance.run', action: () => openMaintenance({ context, command: 'vacuum', target, label, onDone }) },
    { label: t('ANALYZE …'), perm: 'maintenance.run', action: () => openMaintenance({ context, command: 'analyze', target, label, onDone }) },
    ...(target.tables?.length > 1 ?
      [] :
      [{ label: t('Rebuild indexes …'), perm: 'maintenance.run', action: () => openMaintenance({ context, command: 'reindex', target, label, onDone }) }]),
  ];
}

/** Menu entry for REINDEX SYSTEM of a database (the dialog checks for a superuser). */
export function reindexSystemItem(context, onDone) {
  return {
    label: t('Rebuild system catalog indexes …'),
    perm: 'maintenance.run',
    action: () =>
      openMaintenance({ context, command: 'reindex', target: { system: true }, label: t('System catalogs of database {name}', { name: context.dbname }), onDone }),
  };
}

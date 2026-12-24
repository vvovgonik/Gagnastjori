// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Create, change and drop database objects (DDL) through dialogs with an SQL
// preview. The backend builds the statements (POST/PATCH/DELETE
// /api/connections/:id/db/:dbname/ddl/:kind, see Controller::DDL); with
// "preview" it only returns them.

import * as cm from '../vendor/codemirror.js';
import { explainButton } from './ai-explain.js';
import { fixButton, fixInDialog } from './ai-fix.js';
import { api, ApiError } from './api.js';
import { cspNonce } from './csp.js';
import { openDialog } from './dialog.js';
import { h } from './dom.js';
import { fieldRow, showFieldErrors, statusBox } from './forms.js';
import { t, tn } from './i18n.js';
import { showToast } from './toast.js';
import { getTabs, hasAction, runAction } from './workspace.js';

/** API base of a database: /api/connections/:id/db/:dbname */
export function databasePath({ connId, dbname }) {
  return `/api/connections/${connId}/db/${encodeURIComponent(dbname)}`;
}

/**
 * DDL endpoint of an object kind. context.level 'server' for objects of the
 * whole server (databases), otherwise below the database context.dbname.
 */
export function ddlPath(context, kind) {
  return context.level === 'server' ?
    `/api/connections/${context.connId}/ddl/${kind}` :
    `${databasePath(context)}/ddl/${kind}`;
}

/** URL escaping like Mojo::Util::url_escape (tree node ids are built with it). */
export function urlEscape(text) {
  return encodeURIComponent(String(text)).replace(/[!'()*]/gu, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
}

/** Tree node id from its parts, e.g. nodeId('conn', 1, 'db', 'app', 'schema', 'public'). */
export function nodeId(...parts) {
  return parts.map(urlEscape).join('/');
}

/**
 * Names for a message or info line: at most max of them, then how many more
 * the user may not see (the server counts those, but does not name them).
 * @param {string[]} names
 * @param {number|undefined} hidden  props.hidden[list]
 * @param {number} [max]
 * @returns {string}  '' without names and hidden objects
 */
export function nameList(names, hidden, max = Infinity) {
  const shown = names.slice(0, max).join(', ') + (names.length > max ? ' …' : '');
  return [shown, hidden ? tn('{n} object not visible to you', '{n} objects not visible to you', hidden) : ''].filter(Boolean).join(', ');
}

/** Messages of the server of an answer or error of maintenance; '' without any. */
export function noticesText({ notices, hidden }) {
  const count = hidden?.notices;
  return [...(notices ?? []), count ? tn('{n} message about objects not visible to you', '{n} messages about objects not visible to you', count) : '']
    .filter(Boolean).join('\n\n');
}

/** Definition of a constraint or trigger; null when it names an object the user may not see. */
export function definitionText(props) {
  return props.hidden?.definition ? t('Refers to an object that is not visible to you.') : props.definition;
}

/**
 * Close tabs of renamed or dropped objects: those whose id starts with
 * prefix (a string) or for which prefix (a function of the tab) is true.
 */
export function closeTabs(prefix) {
  const tabs = getTabs();
  const matches = typeof prefix === 'function' ? prefix : (tab) => tab.id.startsWith(prefix);
  for (const [id, tab] of [...tabs.tabs.entries()]) {
    if (matches({ ...tab, id })) tabs.close(id);
  }
}

/** Roles of the server for owner fields: [[value, label], ...] */
export async function roleOptions(context) {
  const path = context.level === 'server' ? `/api/connections/${context.connId}/roles` : `${databasePath(context)}/roles`;
  const roles = await api.get(path, { toast: false });
  return roles.map((role) => [role.name, role.name]);
}

/**
 * SQL editor (CodeMirror) as a custom dialog field: {element, value()}.
 * explain: offer "Explain SQL" (AI assistant) for the current content.
 * @param {{name?: string, label: string, initial?: string, placeholder?: string, required?: boolean,
 *   explain?: {context: {connId: number, dbname: string}, source?: string, name?: string}}} spec
 */
export function sqlEditorField({ name = 'definition', label, initial = '', placeholder = '', required = true, explain = null }) {
  const host = h('div', { class: 'ddl-sql-editor' });
  const view = new cm.EditorView({
    parent: host,
    state: cm.EditorState.create({
      doc: initial ?? '',
      extensions: [
        cm.EditorView.cspNonce.of(cspNonce()),
        cm.lineNumbers(),
        cm.history(),
        cm.drawSelection(),
        cm.bracketMatching(),
        cm.closeBrackets(),
        cm.syntaxHighlighting(cm.classHighlighter),
        cm.sql({ dialect: cm.PostgreSQL, upperCaseKeywords: true }),
        cm.placeholder(placeholder),
        cm.keymap.of([...cm.closeBracketsKeymap, ...cm.defaultKeymap, ...cm.historyKeymap, cm.indentWithTab]),
      ],
    }),
  });
  const element = h(
    'div',
    { class: 'field', dataset: { field: name } },
    h(
      'span',
      { class: 'field-label-row' },
      h('span', { text: required ? `${label} *` : label }),
      explain ? explainButton(() => ({ ...explain, sql: view.state.doc.toString() })) : null,
    ),
    host,
    h('small', { class: 'field-error', hidden: true }),
  );
  return { element, value: () => view.state.doc.toString() };
}

let suggestionCounter = 0;

const statements = (sql) => (sql ?? []).map((s) => `${s};`).join('\n');

/**
 * SQL preview area: a <details> with the statements, copy button and
 * "open in query tool".
 */
function sqlPreview(context) {
  const pre = h('pre', { class: 'ddl-preview-sql mono' });
  const copy = h('button', {
    class: 'btn btn-small',
    type: 'button',
    text: t('Copy'),
    on: {
      click: async () => {
        try {
          await navigator.clipboard.writeText(pre.textContent);
          showToast(t('SQL copied'), { type: 'success' });
        } catch {
          showToast(t('Copying is not allowed by the browser'), { type: 'error' });
        }
      },
    },
  });
  const openTool = hasAction('query-tool') ?
    h('button', {
        class: 'btn btn-small',
        type: 'button',
        text: t('Open in query tool'),
        on: { click: () => runAction('query-tool', { ...context, sql: pre.textContent }) },
      }) :
    null;
  const element = h(
    'details',
    { class: 'ddl-preview', hidden: true },
    h('summary', { text: t('SQL') }),
    pre,
    h('div', { class: 'ddl-preview-actions' }, copy, openTool),
  );
  return {
    element,
    show(sql, open = true) {
      pre.textContent = statements(sql);
      element.hidden = !pre.textContent;
      element.open = open;
    },
  };
}

function errorDetail(err) {
  return [err.detail, err.hint && t('Hint: {hint}', { hint: err.hint })].filter(Boolean).join('\n') || null;
}

/** Error of executed DDL, with "Explain error" (AI assistant) for the failed statement. */
function showDdlError(status, context, err) {
  // the assistant works on a database: not for server-level objects without one
  const failed = Array.isArray(err.sql) && context.dbname ? err.sql[(err.statement ?? 1) - 1] : null;
  const button = failed ?
    fixButton(err, () =>
      fixInDialog({
        context,
        sql: failed,
        error: { message: err.message, detail: err.detail, hint: err.hint, sqlstate: err.sqlstate, position: err.position },
      }),
    ) :
    null;
  status.show('error', err.message, errorDetail(err), button);
}

function input(field, value) {
  if (field.type === 'custom') {
    field.component = field.create(value);
    return field.component.element;
  }
  if (field.type === 'checkbox') {
    return h('input', { type: 'checkbox', name: field.name, checked: Boolean(value) });
  }
  if (field.type === 'number') {
    return h('input', {
      type: 'number',
      name: field.name,
      value: value ?? '',
      min: field.min ?? null,
      max: field.max ?? null,
      placeholder: field.placeholder ?? '',
    });
  }
  if (field.type === 'password') {
    // Never prefilled; the browser must not offer the user's own passwords
    return h('input', { type: 'password', name: field.name, value: '', autocomplete: 'new-password', placeholder: field.placeholder ?? '' });
  }
  if (field.type === 'textarea') {
    return h('textarea', { name: field.name, rows: '3', text: value ?? '', placeholder: field.placeholder ?? '' });
  }
  if (field.type === 'select') {
    const select = h('select', { name: field.name, disabled: true }, h('option', { value: '', text: t('Loading …') }));
    Promise.resolve(field.options())
      .then((options) => {
        const values = options.map(([v]) => v);
        select.replaceChildren(
          ...(field.required ? [] : [h('option', { value: '', text: field.emptyLabel ?? '' })]),
          ...options.map(([v, label]) => h('option', { value: v, text: label })),
          // Keep a current value the list does not contain
          ...(value && !values.includes(value) ? [h('option', { value, text: value })] : []),
        );
        select.value = value ?? '';
        // A required choice without a (known) value starts with the first option
        if (field.required && !select.value && options.length) select.value = options[0][0];
        select.disabled = false;
      })
      .catch(() => {
        select.replaceChildren(h('option', { value: value ?? '', text: value ?? '' }));
        select.disabled = false;
      });
    return select;
  }
  let list = null;
  if (field.suggestions) {
    list = `ddl-suggestions-${++suggestionCounter}`;
    field.datalist = h('datalist', { id: list }, ...field.suggestions.map((v) => h('option', { value: v })));
  }
  return h('input', {
    name: field.name,
    value: value ?? '',
    maxlength: field.maxlength ?? null,
    spellcheck: 'false',
    autocomplete: 'off',
    placeholder: field.placeholder ?? '',
    list,
  });
}

/**
 * Dialog to create (no target) or change (target given) an object.
 * @param {{title: string, context: {connId: number, dbname: string, level?: 'server'}, kind: string,
 *          info?: Array<[string, string]>, transform?: (values: object) => object,
 *          fields: Array<{name: string, label: string, type?: 'text'|'textarea'|'select'|'checkbox'|'number'|'password',
 *                         required?: boolean, min?: string, max?: string,
 *                         create?: (initial) => {element: Node, value: () => any}, suggestions?: string[],
 *                         hint?: string, placeholder?: string, maxlength?: string, emptyLabel?: string,
 *                         options?: () => Promise<Array<[string, string]>>}>,
 *          initial?: Record<string, string|null>, target?: object|null, submitLabel?: string,
 *          transformChanges?: (changes: object) => object, action?: string,
 *          successMessage?: (values: object) => string, onDone?: (result: object, values: object) => void}} spec
 *   transform: adjusts the values of a create (or action) request, transformChanges those of a change;
 *   action: run POST .../action/:action with {target, options: values} (e.g. setval)
 */
export function openObjectDialog({
  title,
  context,
  kind,
  fields,
  info = [],
  transform = null,
  transformChanges = null,
  action = null,
  initial = {},
  target = null,
  submitLabel,
  successMessage,
  onDone,
}) {
  const url = ddlPath(context, kind);
  const inputs = Object.fromEntries(fields.map((field) => [field.name, input(field, initial[field.name])]));
  const row = (field) =>
    field.type === 'custom' ?
      h('div', { class: 'ddl-custom' }, inputs[field.name]) :
      field.type === 'checkbox' ?
      h('label', { class: 'checkbox', dataset: { field: field.name } }, inputs[field.name], h('span', { text: field.label })) :
      fieldRow(field.name, field.label + (field.required ? ' *' : ''), inputs[field.name], field.hint);
  const status = statusBox();
  const preview = sqlPreview(context);
  const body = h(
    'div',
    { class: 'form-grid ddl-form' },
    info.length ?
      h('dl', { class: 'ddl-info' }, ...info.flatMap(([label, value]) => [h('dt', { text: label }), h('dd', null, value ?? '–')])) :
      null,
    ...fields.map(row),
    ...fields.map((field) => field.datalist).filter(Boolean),
    status.element,
    preview.element,
  );

  const values = () => {
    const result = {};
    for (const field of fields) {
      const el = inputs[field.name];
      result[field.name] =
        field.type === 'custom' ?
          field.component.value() :
          field.type === 'checkbox' ?
            el.checked :
            field.type === 'textarea' || field.type === 'password' ?
              el.value :
              el.value.trim();
    }
    return result;
  };

  // create: all given values; change: only what differs from the initial values
  const request = () => {
    const current = values();
    if (action) {
      const data = Object.fromEntries(Object.entries(current).filter(([, v]) => v !== ''));
      return { method: 'post', url: `${url}/action/${action}`, body: { target, options: transform ? transform(data) : data }, current };
    }
    if (!target) {
      const data = Object.fromEntries(Object.entries(current).filter(([, v]) => v !== ''));
      return { method: 'post', body: { values: transform ? transform(data) : data }, current };
    }
    const changes = {};
    for (const field of fields) {
      const before = field.type === 'checkbox' ? Boolean(initial[field.name]) : String(initial[field.name] ?? '');
      if (current[field.name] !== before) changes[field.name] = current[field.name] === '' ? null : current[field.name];
    }
    const empty = !Object.keys(changes).length;
    return { method: 'patch', body: { target, changes: transformChanges ? transformChanges(changes) : changes }, current, empty };
  };

  const send = async (previewOnly) => {
    const { method, url: requestUrl = url, body: payload, current, empty } = request();
    if (empty) {
      status.show('info', t('Nothing to change.'));
      return null;
    }
    showFieldErrors(body, {});
    status.hide();
    try {
      const result = await api[method](requestUrl, { ...payload, preview: previewOnly }, { toast: false });
      preview.show(result.sql, previewOnly);
      return { result, current };
    } catch (err) {
      if (err instanceof ApiError && err.fields) {
        showFieldErrors(body, err.fields);
        status.show('error', t('Please check your input.'));
      } else {
        showDdlError(status, context, err);
      }
      if (err.sql) preview.show(err.sql, true);
      return null;
    }
  };

  const setBusy = (busy) => {
    for (const button of footer.querySelectorAll('button')) button.disabled = busy;
  };

  const { footer } = openDialog({
    title,
    body,
    form: true,
    className: 'dialog-ddl',
    buttons: [
      { label: t('Show SQL'), action: () => send(true) },
      { label: t('Cancel') },
      {
        label: submitLabel ?? (target ? t('Save') : t('Create')),
        variant: 'primary',
        type: 'submit',
        action: async (close) => {
          setBusy(true);
          const done = await send(false);
          setBusy(false);
          if (!done) return;
          close();
          showToast(successMessage ? successMessage(done.current) : t('Done'), { type: 'success' });
          onDone?.(done.result, done.current);
        },
      },
    ],
  });
  body.querySelector('input, textarea, select')?.focus();
}

/**
 * Confirm and drop an object.
 * @param {{title: string, context: {connId: number, dbname: string, level?: 'server'}, kind: string, target: object,
 *          message: string, list?: string[], notes?: string[], warning?: Promise<string|null>|string|null, cascade?: boolean,
 *          options?: Array<{name: string, label: string, checked?: boolean}>, action?: string, submitLabel?: string,
 *          confirmName?: string|null, successMessage?: string, onDone?: (result: object) => void}} spec
 *   list: objects affected, shown as a list below the message; notes: further paragraphs;
 *   cascade: offer CASCADE; options: further checkboxes sent as booleans (e.g. force);
 *   confirmName: the user has to type this name first;
 *   action: run POST .../action/:action with {target, options} instead of DELETE
 */
export function confirmDropDialog({
  title,
  context,
  kind,
  target,
  message,
  list = [],
  notes = [],
  warning = null,
  cascade = true,
  cascadeLabel = null,
  options = [],
  confirmName = null,
  action = null,
  submitLabel = null,
  successMessage,
  onDone,
}) {
  const url = action ? `${ddlPath(context, kind)}/action/${action}` : ddlPath(context, kind);
  const optionBoxes = Object.fromEntries(
    options.map((option) => [option.name, h('input', { type: 'checkbox', name: option.name, checked: Boolean(option.checked) })]),
  );
  const status = statusBox();
  const preview = sqlPreview(context);
  const warningBox = h('p', { class: 'ddl-warning', hidden: true });
  Promise.resolve(warning)
    .then((text) => {
      warningBox.textContent = text ?? '';
      warningBox.hidden = !text;
    })
    .catch(() => {});
  const cascadeBox = h('input', { type: 'checkbox', name: 'cascade' });
  const nameInput = confirmName ? h('input', { name: 'confirm', autocomplete: 'off', spellcheck: 'false' }) : null;

  const body = h(
    'div',
    { class: 'form-grid ddl-form' },
    h('p', { class: 'ddl-message', text: message }),
    list.length ? h('ul', { class: 'ddl-list mono' }, ...list.map((item) => h('li', { text: item }))) : null,
    ...notes.map((note) => h('p', { class: 'ddl-message', text: note })),
    warningBox,
    cascade ?
      h(
          'label',
          { class: 'checkbox' },
          cascadeBox,
          h('span', { text: cascadeLabel ?? t('Also drop dependent objects (CASCADE)') }),
        ) :
      null,
    ...options.map((option) =>
      h('label', { class: 'checkbox' }, optionBoxes[option.name], h('span', { text: option.label })),
    ),
    nameInput ? fieldRow('confirm', t('Type “{name}” to confirm', { name: confirmName }), nameInput) : null,
    status.element,
    preview.element,
  );

  const send = async (previewOnly) => {
    status.hide();
    const chosen = Object.fromEntries(Object.entries(optionBoxes).map(([name, box]) => [name, box.checked]));
    if (cascade) chosen.cascade = cascadeBox.checked;
    try {
      const result = action ?
        await api.post(url, { target, options: chosen, preview: previewOnly }, { toast: false }) :
        await api.delete(url, { body: { target, ...chosen, preview: previewOnly }, toast: false });
      preview.show(result.sql, previewOnly);
      return result;
    } catch (err) {
      showDdlError(status, context, err);
      if (err.sql) preview.show(err.sql, true);
      return null;
    }
  };

  const { footer } = openDialog({
    title,
    body,
    form: true,
    className: 'dialog-ddl',
    buttons: [
      { label: t('Show SQL'), action: () => send(true) },
      { label: t('Cancel') },
      {
        label: submitLabel ?? t('Delete'),
        variant: 'danger',
        type: 'submit',
        action: async (close) => {
          if (nameInput && nameInput.value !== confirmName) return;
          const result = await send(false);
          if (!result) return;
          close();
          showToast(successMessage ?? t('Deleted'), { type: 'success' });
          onDone?.(result);
        },
      },
    ],
  });
  const submit = footer.querySelector('button[type="submit"]');
  if (nameInput) {
    submit.disabled = true;
    nameInput.addEventListener('input', () => {
      submit.disabled = nameInput.value !== confirmName;
    });
    nameInput.focus();
  }
}

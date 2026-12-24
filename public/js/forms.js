// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Shared helpers for form dialogs: field rows, status box, field errors.

import { h } from './dom.js';
import { t } from './i18n.js';

const SCOPE_NAMES = { server: () => t('server'), database: () => t('database'), schema: () => t('schema') };

// Validation messages of the API ("fields": {name: message}) in the UI language
const FIELD_ERRORS = {
  'is required': t('Required'),
  'already exists': t('Name already in use'),
  // Administration (admin.js)
  'is required (1 to 64 characters, no control characters)': t('Required: 1 to 64 characters, no control characters'),
  'is required (1 to 100 characters, no control characters)': t('Required: 1 to 100 characters, no control characters'),
  'must be text of at most 500 characters': t('Text of at most 500 characters'),
  'Password is required': t('Password is required'),
  'is required again when host, port or ssl_mode changes': t('Enter it again: host, port or SSL mode changed'),
  'must be a list of group ids': t('Choose groups from the list'),
  'unknown capability': t('Unknown permission'),
  'effect must be allow or deny': t('Choose allow or deny'),
  'unknown server profile': t('Unknown server'),
  'same capability and scope twice': t('The same permission with the same scope is already in the list'),
  'must be an integer between 1 and 65535': t('Integer between 1 and 65535'),
  'must not contain whitespace': t('Must not contain spaces'),
  'contains control characters': t('Contains control characters'),
  'Unix socket connections are disabled on this server': t('Unix socket connections are disabled'),
  'must not be longer than 63 bytes': t('At most 63 bytes'),
  'must be text': t('Must be text'),
  'contains a NUL character': t('Contains a NUL character'),
  'the prefix pg_ is reserved for system schemas': t('The prefix pg_ is reserved for system schemas'),
  'is not a known type': t('Unknown type'),
  'is not a valid type name': t('Not a valid type name'),
  'must be a number or two numbers like 10,2': t('A number or two numbers like 10,2'),
  'must be a single expression (no ";" or comments)': t('Must be a single expression (no “;” or comments)'),
  'has an unterminated quote': t('Unterminated quote'),
  'cannot be combined with identity': t('Not possible together with identity'),
  'must be an integer': t('Must be an integer'),
  'must be true or false': t('Must be true or false'),
  'is not a valid locale name': t('Not a valid locale name'),
  'requires the locale provider icu': t('Requires the locale provider icu'),
  'is required for the locale provider icu': t('Required for the locale provider icu'),
  'must be a single statement': t('Must be a single statement'),
  'must be a query (SELECT, WITH, VALUES or TABLE)': t('Must be a query (SELECT, WITH, VALUES or TABLE)'),
  'must be a 64-bit integer': t('Must be a 64-bit integer'),
  'must not be zero': t('Must not be zero'),
  'must be at least 1': t('Must be at least 1'),
  'is not a valid version name': t('Not a valid version name'),
  'extensions cannot be renamed': t('Extensions cannot be renamed'),
  'must be CREATE [OR REPLACE] FUNCTION or PROCEDURE': t('Must be CREATE [OR REPLACE] FUNCTION or PROCEDURE'),
  'must be a positive number': t('Must be a positive number'),
  'cannot be changed for procedures': t('Cannot be changed for procedures'),
  'cannot be changed for aggregates': t('Cannot be changed for aggregates'),
  'is not a trigger function (RETURNS trigger, no arguments)': t('Not a trigger function (RETURNS trigger, no arguments)'),
  'choose at least one event': t('Choose at least one event'),
  'INSTEAD OF triggers are row level': t('INSTEAD OF triggers are row level'),
  'not possible for INSTEAD OF triggers': t('Not possible for INSTEAD OF triggers'),
  'TRUNCATE triggers are statement level': t('TRUNCATE triggers are statement level'),
  'only with the event UPDATE': t('Only with the event UPDATE'),
  'only for enum types': t('Only for enum types'),
  'only for composite types': t('Only for composite types'),
  'give either before or after': t('Either before or after'),
  'the prefix pg_ is reserved for predefined roles': t('The prefix pg_ is reserved for predefined roles'),
  'must not be longer than 1000 characters': t('At most 1000 characters'),
  'must not look like an MD5 hash': t('Must not look like an MD5 hash'),
  'must be a date and time (YYYY-MM-DD HH:MM)': t('A date and time (YYYY-MM-DD HH:MM)'),
  'cannot be removed from the role of this connection': t('Gagnastjori is connected as this role'),
  'the role of this connection cannot be renamed': t('Gagnastjori is connected as this role'),
  'must be a whole number': t('Must be a whole number'),
  'must be a number': t('Must be a number'),
  'is not an autovacuum parameter of this server': t('Not an autovacuum parameter of this server'),
  'must be a number of at least -1 (-1..0: share of the rows, above 0: count)': t('A number of at least −1 (−1 to 0: share of the rows, above 0: count)'),
};

// Messages with values: [pattern, translation of the captured {min} and {max}]
const FIELD_ERROR_PATTERNS = [
  [/^Password must be at least (\d+) characters long$/u, (min) => t('The password needs at least {min} characters', { min })],
  [/^(\S+) can be granted per (server|database|schema) at most$/u, (permission, scope) => t('{permission} cannot be narrowed below the {scope}', { permission, scope: SCOPE_NAMES[scope]() })],
  [/^(\S+) can only be granted globally$/u, (permission) => t('{permission} can only be granted for everything', { permission })],
  [/^terminal\.use can only be granted per server/u, () => t('terminal.use can only be granted per server (psql switches databases with \\c; restrict them with REVOKE CONNECT in PostgreSQL)')],
  [/^must be from (-?[\d.]+) to (-?[\d.]+)$/u, (min, max) => t('Must be from {min} to {max}', { min, max })],
  [/^must be a whole number from (-?\d+) to (-?\d+)$/u, (min, max) => t('A whole number from {min} to {max}', { min, max })],
];

export function translateFieldError(message) {
  if (FIELD_ERRORS[message]) return FIELD_ERRORS[message];
  for (const [pattern, translate] of FIELD_ERROR_PATTERNS) {
    const match = pattern.exec(message);
    if (match) return translate(match[1], match[2]);
  }
  return message;
}

/** <label class="field" data-field=name> with label, input, hint and error box. */
export function fieldRow(name, label, input, hint) {
  return h(
    'label',
    { class: 'field', dataset: { field: name } },
    h('span', { text: label }),
    input,
    hint ? h('small', { class: 'field-hint', text: hint }) : null,
    h('small', { class: 'field-error', hidden: true }),
  );
}

/** Show API field errors next to the fields of container (others are cleared). */
export function showFieldErrors(container, fields = {}) {
  for (const el of container.querySelectorAll('[data-field]')) {
    const error = fields?.[el.dataset.field];
    const box = el.querySelector('.field-error');
    if (!box) continue;
    box.hidden = !error;
    box.textContent = error ? translateFieldError(error) : '';
    el.classList.toggle('has-error', Boolean(error));
  }
}

/** Status box of a dialog: show(type, message, detail) / hide(). */
export function statusBox() {
  const element = h('div', { class: 'dialog-status', role: 'status', hidden: true });
  return {
    element,
    /** extra: e.g. a button below the message */
    show(type, message, detail, extra = null) {
      element.hidden = false;
      element.className = `dialog-status dialog-status-${type}`;
      element.replaceChildren(h('strong', { text: message }), ...(detail ? [h('div', { class: 'mono', text: detail })] : []), ...(extra ? [extra] : []));
    },
    hide() {
      element.hidden = true;
    },
  };
}

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// AI assistant (Claude API, Claude Code, Ollama): settings dialog, data
// notice, requests and display of answers. The functions using it (SQL from a
// question, explain, fix, optimize, foreign key suggestions) call
// askAssistant() and renderAnswer(); generated SQL is never executed here.
//
// Backend: GET/PUT /api/ai/settings, POST /api/ai/test,
// POST /api/connections/:id/db/:dbname/ai/:task (see Controller::AI).

import { api, ApiError } from './api.js';
import { parseAnswer } from './ai-format.js';
import { getCurrentUser } from './auth.js';
import { databasePath } from './ddl.js';
import { openDialog } from './dialog.js';
import { h } from './dom.js';
import { fieldRow, showFieldErrors, statusBox } from './forms.js';
import { locale, t } from './i18n.js';
import { icon } from './icons.js';
import { showToast } from './toast.js';

const PROVIDER_HINTS = {
  'claude-api': () => t('Claude by Anthropic, billed per use with your API key.'),
  'claude-code': () => t('Claude Code installed on the Gagnastjóri server, with the subscription of its operator.'),
  ollama: () => t('A local model on an Ollama server; the data stays in your network.'),
};

/** Is the assistant switched on for this installation? */
export function aiAvailable() {
  return Boolean(getCurrentUser()?.ai);
}

/**
 * Send a task to the assistant. Asks for the data notice first when needed
 * (and once more after it was accepted).
 * @param {{connId: number|string, dbname: string}} context
 * @param {'sql'|'explain'|'fix'|'optimize'|'relations'} task
 * @param {object} payload  task input, e.g. {question, schema} or {sql}
 * @param {{signal?: AbortSignal}} [options]
 * @returns {Promise<{answer: string, sql: ?string, statements: number, modifying: boolean,
 *   provider: string, model: string, usage: object, truncated: boolean, context: object, duration_ms: number}>}
 */
export async function askAssistant(context, task, payload, { signal } = {}) {
  const path = `${databasePath(context)}/ai/${task}`;
  try {
    return await api.post(path, payload, { signal, toast: false });
  } catch (err) {
    if (!(err instanceof ApiError) || err.status !== 409) throw err;
    if (!(await confirmDataNotice())) throw err;
    return api.post(path, payload, { signal, toast: false });
  }
}

/** Notice about the data sent to the provider; resolves true once accepted. */
export function confirmDataNotice() {
  return new Promise((resolve) => {
    let accepted = false;
    openDialog({
      title: t('AI assistant: data notice'),
      className: 'dialog-ai-notice',
      body: dataNotice(),
      buttons: [
        { label: t('Cancel') },
        {
          label: t('Accept'),
          variant: 'primary',
          action: async (close) => {
            try {
              await api.put('/api/ai/settings', { consent: true });
              accepted = true;
              close();
            } catch {
              // shown as toast
            }
          },
        },
      ],
      onClose: () => resolve(accepted),
    });
  });
}

function dataNotice() {
  return h(
    'div',
    { class: 'ai-notice' },
    h('p', { text: t('To answer, the assistant sends data to the chosen AI provider:') }),
    h(
      'ul',
      null,
      h('li', { text: t('names, types, keys and comments of tables, views and columns of the database') }),
      h('li', { text: t('your question and the SQL, error messages or execution plans you pass on') }),
      h('li', { text: t('when optimizing: indexes and statistics of the tables involved (row counts, sizes, share of NULLs and distinct values – no values)') }),
      h('li', { text: t('a few sample rows per table – only if you allow it in the settings') }),
    ),
    h('p', {
      text: t(
        'With the Claude API and Claude Code the data goes to Anthropic; with Ollama it stays on your Ollama server. Generated SQL is never executed automatically.',
      ),
    }),
  );
}

/**
 * Settings of the assistant: provider, model, effort, API key, sample rows, data notice.
 * @param {{onSaved?: (settings: object) => void}} [options]
 */
export async function openAssistantSettings({ onSaved } = {}) {
  let settings;
  try {
    settings = await api.get('/api/ai/settings');
  } catch {
    return;
  }
  const status = statusBox();
  const provider = h(
    'select',
    { name: 'provider' },
    ...settings.providers.map((p) => new Option(p.label, p.id)),
  );
  provider.value = settings.provider ?? settings.providers[0]?.id ?? 'claude-api';
  const modelList = h('datalist', { id: `ai-models-${Date.now()}` });
  const model = h('input', { name: 'model', type: 'text', list: modelList.id, autocomplete: 'off', spellcheck: false });
  model.value = settings.model ?? '';
  const effort = h(
    'select',
    { name: 'effort' },
    new Option(t('Default ({effort})', { effort: settings.default_effort }), ''),
    ...settings.efforts.map((value) => new Option(value, value)),
  );
  effort.value = settings.effort ?? '';
  const optimizeEffort = h(
    'select',
    { name: 'optimize_effort' },
    new Option(t('Default ({effort})', { effort: settings.default_optimize_effort }), ''),
    ...settings.efforts.map((value) => new Option(value, value)),
  );
  optimizeEffort.value = settings.optimize_effort ?? '';
  const apiKey = h('input', { name: 'api_key', type: 'password', autocomplete: 'off', spellcheck: false });
  const removeKey = h('input', { type: 'checkbox', name: 'remove_key' });
  const keyState = h('small', { class: 'field-hint' });
  // Without the permission sample rows can only be switched off
  const sampleRows = h('input', {
    type: 'checkbox',
    name: 'sample_rows',
    checked: Boolean(settings.sample_rows),
    disabled: settings.sample_rows_allowed === false && !settings.sample_rows,
  });
  const consent = h('input', { type: 'checkbox', name: 'consent', checked: Boolean(settings.consent) });
  const providerHint = h('small', { class: 'field-hint' });
  const keyRows = h('div', { class: 'ai-key-rows' });

  const update = () => {
    const chosen = settings.providers.find((p) => p.id === provider.value);
    modelList.replaceChildren(...(chosen?.models ?? []).map((name) => new Option(name, name)));
    model.placeholder = provider.value === 'ollama' ? (chosen?.models[0] ?? '') : t('Default ({model})', { model: settings.default_model });
    providerHint.textContent = PROVIDER_HINTS[provider.value]?.() ?? '';
    keyRows.hidden = provider.value !== 'claude-api';
    effort.disabled = provider.value !== 'claude-api';
    optimizeEffort.disabled = provider.value !== 'claude-api';
    keyState.textContent = settings.has_api_key ?
      t('A key is stored (encrypted). Enter a new one to replace it.') :
      settings.global_api_key ?
        t('No own key: the key of this installation is used.') :
        t('No key stored yet.');
  };
  provider.addEventListener('change', update);

  keyRows.append(fieldRow('api_key', t('API key'), apiKey), keyState);
  if (settings.has_api_key) keyRows.append(h('label', { class: 'checkbox' }, removeKey, h('span', { text: t('Remove the stored key') })));
  const form = h(
    'div',
    { class: 'form-grid ai-settings' },
    fieldRow('provider', t('Provider'), provider, null),
    providerHint,
    fieldRow('model', t('Model'), model),
    modelList,
    fieldRow('effort', t('Effort'), effort, t('Higher effort: more thorough answers, more tokens.')),
    fieldRow('optimize_effort', t('Effort for optimizing'), optimizeEffort, t('Reviewing a query with its execution plan is worth more effort.')),
    keyRows,
    h('label', { class: 'checkbox', dataset: { field: 'sample_rows' } }, sampleRows, h('span', { text: t('Send a few sample rows per table') })),
    h('details', { class: 'ai-notice-details' }, h('summary', { text: t('Data notice') }), dataNotice()),
    h('label', { class: 'checkbox', dataset: { field: 'consent' } }, consent, h('span', { text: t('I have read the data notice and agree') })),
    status.element,
  );
  update();

  const values = () => {
    const body = {
      provider: provider.value,
      model: model.value.trim() || null,
      effort: effort.value || null,
      optimize_effort: optimizeEffort.value || null,
      sample_rows: sampleRows.checked,
      consent: consent.checked,
    };
    if (provider.value === 'claude-api') {
      if (apiKey.value.trim()) body.api_key = apiKey.value.trim();
      else if (removeKey.checked) body.api_key = null;
    }
    return body;
  };

  openDialog({
    title: t('AI assistant'),
    className: 'dialog-ai-settings',
    body: form,
    form: true,
    buttons: [
      {
        label: t('Test connection'),
        action: async () => {
          const body = values();
          status.show('info', t('Asking the provider…'));
          try {
            const result = await api.post(
              '/api/ai/test',
              { provider: body.provider, model: body.model, ...(body.api_key ? { api_key: body.api_key } : {}) },
              { toast: false },
            );
            status.show('success', t('The assistant answers ({model}).', { model: result.model ?? result.provider }), usageLine(result.usage));
          } catch (err) {
            status.show('error', errorMessage(err), err.detail);
          }
        },
      },
      { label: t('Cancel') },
      {
        label: t('Save'),
        variant: 'primary',
        type: 'submit',
        action: async (close) => {
          try {
            settings = await api.put('/api/ai/settings', values(), { toast: false });
            showToast(t('Settings of the AI assistant saved.'), { type: 'success' });
            close();
            onSaved?.(settings);
          } catch (err) {
            showFieldErrors(form, err.fields);
            status.show('error', errorMessage(err), err.detail);
          }
        },
      },
    ],
  });
}

/** Message of a failed assistant request in the UI language. */
export function errorMessage(err) {
  if (!(err instanceof ApiError)) return err?.message ?? String(err);
  const messages = {
    'No API key for the Claude API': t('No API key for the Claude API. Enter one in the settings of the AI assistant.'),
    'The AI provider rejected the API key': t('The AI provider rejected the API key.'),
    'Rate limit of the AI provider reached': t('Rate limit of the AI provider reached. Please try again later.'),
    'The AI provider is overloaded, please try again later': t('The AI provider is overloaded. Please try again later.'),
    'The AI provider did not answer in time': t('The AI provider did not answer in time.'),
    'AI provider not reachable': t('The AI provider is not reachable.'),
    'The model declined the request': t('The model declined the request.'),
    'An AI request is already running': t('An AI request is already running.'),
    'Data notice not accepted': t('Please accept the data notice of the AI assistant first.'),
    'Claude Code failed': t('Claude Code failed.'),
    'Claude Code did not answer in time': t('Claude Code did not answer in time.'),
    'Ollama model not found': t('The Ollama model was not found.'),
  };
  return messages[err.message] ?? err.message;
}

/** "1.234 tokens in · 56 out · 1.000 from cache" */
export function usageLine(usage) {
  if (!usage) return '';
  const number = (n) => Number(n ?? 0).toLocaleString(locale);
  const parts = [t('{count} tokens in', { count: number(usage.input_tokens) }), t('{count} out', { count: number(usage.output_tokens) })];
  if (usage.cache_read_input_tokens) parts.push(t('{count} from cache', { count: number(usage.cache_read_input_tokens) }));
  return parts.join(' · ');
}

/**
 * Render an answer (safe Markdown subset) into container.
 * @param {HTMLElement} container
 * @param {string} text
 */
export function renderAnswer(container, text) {
  const inline = (parts) =>
    parts.map((part) =>
      part.type === 'code' ? h('code', { text: part.text }) :
        part.type === 'strong' ? h('strong', { text: part.text }) :
          part.type === 'em' ? h('em', { text: part.text }) :
            document.createTextNode(part.text),
    );
  container.replaceChildren(
    ...parseAnswer(text).map((block) => {
      if (block.type === 'code') return h('pre', { class: `ai-code ${block.lang ? `lang-${block.lang}` : ''}`.trim() }, h('code', { text: block.text }));
      if (block.type === 'heading') return h(`h${Math.min(block.level + 2, 6)}`, null, inline(block.parts));
      if (block.type === 'list') return h(block.ordered ? 'ol' : 'ul', null, block.items.map((item) => h('li', null, inline(item))));
      return h('p', null, inline(block.parts));
    }),
  );
  container.classList.add('ai-answer');
  return container;
}

/** Top bar button that opens the settings (hidden when the assistant is off). */
export function initAssistantButton(button) {
  if (!button) return;
  button.replaceChildren(icon('assistant'));
  button.title = t('AI assistant');
  button.setAttribute('aria-label', t('AI assistant'));
  button.hidden = !aiAvailable();
  button.onclick = () => openAssistantSettings();
}

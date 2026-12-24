// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Central fetch wrapper for the JSON API.
//
// - JSON in/out with Accept: application/json
// - CSRF token on state-changing requests (via auth.js)
// - Errors become ApiError with the server's {error, detail, position, ...}
// - 401 switches the UI back to the login view

import { authHeaders, handleUnauthorized } from './auth.js';
import { showError } from './toast.js';
import { t, tn } from './i18n.js';

export class ApiError extends Error {
  constructor(status, body) {
    super(body?.error ?? (status ? `HTTP ${status}` : t('Network error')));
    this.name = 'ApiError';
    this.status = status;
    this.detail = body?.detail ?? null;
    this.position = body?.position ?? null;
    this.sqlstate = body?.sqlstate ?? null;
    this.hint = body?.hint ?? null;
    this.fields = body?.fields ?? null;
    this.statement = body?.statement ?? null; // 1-based number of the failed statement of a script
    this.sql = body?.sql ?? null; // DDL: the statements that were run
    this.notices = body?.notices ?? null; // maintenance: messages of the server until the error
    this.hidden = body?.hidden ?? null; // what was left out as it names objects the user may not see
    this.permission = body?.permission ?? null; // 403: capability the account lacks
    if (this.permission) {
      this.message = t('Permission denied');
      this.detail = t('Your account lacks the permission {permission}. Ask an administrator.', { permission: this.permission });
    } else if (body?.gained_permission) { // 403: a rename or move that would get around the rules
      this.message = t('Permission denied');
      this.detail = t('With the new name or place, your account would gain the permission {permission} on the object or something in it. Ask an administrator.', { permission: body.gained_permission });
    }
    const { error, detail } = this.hidden ?? {};
    if (error) this.message = t('An object that is not visible to you prevents this.');
    if (detail) this.detail = [this.detail, tn('{n} object not visible to you', '{n} objects not visible to you', detail)].filter(Boolean).join('\n');
  }
}

/**
 * @param {string} method
 * @param {string} path  API path, e.g. '/api/connections'
 * @param {{body?: any, query?: Record<string, any>, signal?: AbortSignal, toast?: boolean}} [options]
 *   toast: show errors as notification (default true; 401 never toasts)
 */
export async function request(method, path, { body, query, signal, toast = true } = {}) {
  const url = new URL(path, window.location.origin);
  for (const [key, value] of Object.entries(query ?? {})) {
    if (value !== undefined && value !== null) url.searchParams.set(key, String(value));
  }

  const headers = authHeaders(method);
  const init = { method, headers, credentials: 'same-origin', signal };
  if (body !== undefined) {
    headers['Content-Type'] = 'application/json';
    init.body = JSON.stringify(body);
  }

  let res;
  try {
    res = await fetch(url, init);
  } catch (err) {
    if (err.name === 'AbortError') throw err;
    const apiErr = new ApiError(0, { error: t('Server not reachable'), detail: err.message });
    if (toast) showError(apiErr);
    throw apiErr;
  }

  const data = await parseBody(res);
  if (res.ok) return data;

  const apiErr = new ApiError(res.status, data);
  if (res.status === 401) {
    handleUnauthorized();
  } else if (toast) {
    showError(apiErr);
  }
  throw apiErr;
}

export const api = {
  get: (path, options) => request('GET', path, options),
  post: (path, body, options) => request('POST', path, { ...options, body }),
  put: (path, body, options) => request('PUT', path, { ...options, body }),
  patch: (path, body, options) => request('PATCH', path, { ...options, body }),
  delete: (path, options) => request('DELETE', path, options),
};

async function parseBody(res) {
  if (res.status === 204) return null;
  const type = res.headers.get('Content-Type') ?? '';
  if (!type.includes('application/json')) {
    const text = await res.text();
    return res.ok ? text : { error: `HTTP ${res.status}`, detail: text.slice(0, 500) || null };
  }
  try {
    return await res.json();
  } catch {
    return res.ok ? null : { error: `HTTP ${res.status}` };
  }
}

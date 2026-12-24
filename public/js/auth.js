// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Authentication: login, logout, current user and CSRF token handling.
//
// The session itself lives in an HttpOnly cookie; this module only keeps the
// CSRF token in memory and adds it to state-changing requests.

const SAFE_METHODS = new Set(['GET', 'HEAD', 'OPTIONS']);

let csrfToken = null;
let currentUser = null;
const listeners = new Set();
// Effective capabilities per server profile (GET /api/connections/:id/permissions):
// connId → { server: Set, databases: Map(dbname → Set) }
const profilePermissions = new Map();

export class AuthError extends Error {
  constructor(status, body) {
    super(body?.error ?? `HTTP ${status}`);
    this.name = 'AuthError';
    this.status = status;
    this.detail = body?.detail ?? null;
  }
}

/** Headers to add to an API request (CSRF token for writes). */
export function authHeaders(method = 'GET') {
  const headers = { Accept: 'application/json' };
  if (!SAFE_METHODS.has(method.toUpperCase()) && csrfToken) {
    headers['X-CSRF-Token'] = csrfToken;
  }
  return headers;
}

/** CSRF token of the session (sent in the start message of the psql terminal). */
export function getCsrfToken() {
  return csrfToken;
}

export function getCurrentUser() {
  return currentUser;
}

/**
 * Whether the current user has a capability (e.g. 'terminal.use'): anywhere,
 * or with a scope { connId, dbname } on that server profile or within that
 * database once its permissions are loaded (loadProfilePermissions).
 * Only for showing or hiding controls – the server checks every request.
 */
export function can(permission, scope = {}) {
  if (!currentUser?.permissions.has(permission)) return false;
  const profile = scope.connId === undefined || scope.connId === null ? null : profilePermissions.get(String(scope.connId));
  if (!profile) return true;
  if (scope.dbname === undefined || scope.dbname === null) return profile.server.has(permission);
  return Boolean(profile.databases.get(scope.dbname)?.has(permission));
}

/**
 * Load the effective permissions on a server profile (when its databases are
 * listed). On failure the scope falls back to the capabilities of /api/me.
 */
export async function loadProfilePermissions(connId) {
  profilePermissions.delete(String(connId));
  try {
    const res = await fetch(`/api/connections/${encodeURIComponent(connId)}/permissions`, {
      credentials: 'same-origin',
      headers: { Accept: 'application/json' },
    });
    if (!res.ok) return;
    const body = await res.json();
    profilePermissions.set(String(connId), {
      server: new Set(body.server ?? []),
      databases: new Map(Object.entries(body.databases ?? {}).map(([name, list]) => [name, new Set(list)])),
    });
  } catch {
    // keep the fallback
  }
}

/** Register a callback(user|null) that fires when the login state changes. */
export function onAuthChange(callback) {
  listeners.add(callback);
  return () => listeners.delete(callback);
}

/** Mark the client as logged out, e.g. after any API call returned 401. */
export function handleUnauthorized() {
  setUser(null);
}

export async function login(username, password) {
  const res = await fetch('/api/login', {
    method: 'POST',
    credentials: 'same-origin',
    headers: { Accept: 'application/json', 'Content-Type': 'application/json' },
    body: JSON.stringify({ username, password }),
  });
  const body = await readJson(res);
  if (!res.ok) throw new AuthError(res.status, body);
  setUser(body);
  return currentUser;
}

export async function logout() {
  const res = await fetch('/api/logout', {
    method: 'POST',
    credentials: 'same-origin',
    headers: authHeaders('POST'),
  });
  if (!res.ok && res.status !== 401) throw new AuthError(res.status, await readJson(res));
  setUser(null);
}

/** Restore the login state from the session cookie (e.g. after a reload). */
export async function fetchMe() {
  const res = await fetch('/api/me', {
    credentials: 'same-origin',
    headers: { Accept: 'application/json' },
  });
  if (res.status === 401) {
    setUser(null);
    return null;
  }
  const body = await readJson(res);
  if (!res.ok) throw new AuthError(res.status, body);
  setUser(body);
  return currentUser;
}

function setUser(body) {
  csrfToken = body?.csrf_token ?? null;
  profilePermissions.clear();
  currentUser = body ?
    {
        id: body.id,
        username: body.username,
        version: body.version,
        locale: body.locale ?? null,
        theme: body.theme ?? null,
        isAdmin: Boolean(body.is_admin),
        permissions: new Set(body.permissions ?? []),
        language: body.language,
        languages: body.languages ?? [],
        ai: Boolean(body.ai),
        serverLog: Boolean(body.server_log),
        terminal: Boolean(body.terminal),
      } :
    null;
  for (const callback of listeners) callback(currentUser);
}

async function readJson(res) {
  if (res.status === 204) return null;
  try {
    return await res.json();
  } catch {
    return null;
  }
}

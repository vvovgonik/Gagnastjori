// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Small, non-blocking notifications in the lower right corner.

import { t } from './i18n.js';

const DEFAULT_TIMEOUT = { info: 4000, success: 3000, error: 8000 };

/**
 * Show a notification.
 * @param {string} message
 * @param {{type?: 'info'|'success'|'error', detail?: string|null, timeout?: number}} [options]
 */
export function showToast(message, { type = 'info', detail = null, timeout } = {}) {
  const container = document.getElementById('toasts');
  if (!container) return;

  const toast = document.createElement('div');
  toast.className = `toast toast-${type}`;
  toast.setAttribute('role', type === 'error' ? 'alert' : 'status');

  const text = document.createElement('div');
  text.className = 'toast-message';
  text.textContent = message;
  toast.append(text);

  if (detail) {
    const extra = document.createElement('div');
    extra.className = 'toast-detail';
    extra.textContent = detail;
    toast.append(extra);
  }

  const close = document.createElement('button');
  close.type = 'button';
  close.className = 'toast-close';
  close.setAttribute('aria-label', t('Close'));
  close.textContent = '×';
  close.addEventListener('click', () => toast.remove());
  toast.append(close);

  container.append(toast);
  const ms = timeout ?? DEFAULT_TIMEOUT[type] ?? 4000;
  if (ms > 0) setTimeout(() => toast.remove(), ms);
  return toast;
}

/** Show an ApiError (or any Error) as error toast. */
export function showError(err) {
  showToast(err?.message ?? String(err), { type: 'error', detail: err?.detail ?? null });
}

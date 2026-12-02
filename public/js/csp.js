// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Per-response CSP nonce for <style> elements (e.g. CodeMirror themes).
// Usage: EditorView.cspNonce.of(cspNonce())

let cached = null;

export function cspNonce() {
  if (cached === null) cached = document.querySelector('meta[name="csp-nonce"]')?.content ?? '';
  return cached;
}

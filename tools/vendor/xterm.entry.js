// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Single ESM bundle of xterm.js and its fit addon for the psql terminal.
export { Terminal } from '@xterm/xterm';
export { FitAddon } from '@xterm/addon-fit';

/**
 * Nonce for the <style> elements xterm.js creates (theme, cell size,
 * scrollbar): the page's CSP only admits <style> with the response nonce.
 * build.mjs routes every createElement("style") of xterm.js through
 * __xtermStyle (defined in the bundle banner), which applies this nonce.
 */
export function setStyleNonce(nonce) {
  globalThis.__gagnastjoriXtermNonce = nonce;
}

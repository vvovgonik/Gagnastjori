// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// psql terminal tab (WebSocket /api/connections/:id/db/:dbname/terminal;
// Controller::Terminal): psql runs on the server on a pseudo terminal,
// xterm.js shows it. Binary frames carry the terminal bytes, text frames
// JSON control messages (start, resize, ping / started, exit, error).
// xterm.js is loaded on first use.

import { getCsrfToken } from './auth.js';
import { cspNonce } from './csp.js';
import { h } from './dom.js';
import { t } from './i18n.js';
import { getTabs, registerAction } from './workspace.js';

const PING_INTERVAL_MS = 30000;
const SCROLLBACK = 5000;

let xtermLoading = null;

function loadXterm() {
  if (!xtermLoading) {
    xtermLoading = import('../vendor/xterm/xterm.js').then((xterm) => {
      xterm.setStyleNonce(cspNonce());
      return xterm;
    });
  }
  return xtermLoading;
}

/** Open a new psql terminal tab for a database. */
export function openTerminal({ connId, dbname }) {
  return getTabs().open({
    title: t('psql – {dbname}', { dbname }),
    render: (panel, tab) => {
      tab.data.view = new TerminalView(panel, connId, dbname);
    },
    onActivate: (tab) => tab.data.view?.activate(),
    onClose: (tab) => tab.data.view?.destroy(),
  });
}

/** WebSocket URL of the terminal endpoint (same host, ws: or wss:). */
export function terminalUrl(connId, dbname, base = window.location.href) {
  const url = new URL(`/api/connections/${encodeURIComponent(connId)}/db/${encodeURIComponent(dbname)}/terminal`, base);
  url.protocol = url.protocol === 'https:' ? 'wss:' : 'ws:';
  return url.href;
}

/** Text for the end of a terminal session ({type: "exit"} message of the server). */
export function exitText(info) {
  switch (info.reason) {
    case 'idle':
      return t('psql was ended after a long time without input.');
    case 'logout':
      return t('psql was ended: signed out.');
    case 'server_changed':
      return t('psql was ended: the server profile or your permissions were changed.');
    case 'closed':
      return t('psql was ended.');
    default:
      return info.signal ?
        t('psql was ended by signal {signal}.', { signal: info.signal }) :
        t('psql has ended (exit code {code}).', { code: info.code ?? '?' });
  }
}

/** Colours of the terminal from the page theme (CSS variables resolved by a probe element). */
function themeColors(element) {
  const probe = h('span', { class: 'terminal-theme-probe' });
  element.append(probe);
  const style = getComputedStyle(probe);
  const colors = {
    background: style.backgroundColor,
    foreground: style.color,
    cursor: style.color,
    cursorAccent: style.backgroundColor,
    selectionBackground: style.outlineColor,
  };
  probe.remove();
  return colors;
}

class TerminalView {
  constructor(panel, connId, dbname) {
    this.connId = connId;
    this.dbname = dbname;
    this.ws = null;
    this.term = null;
    this.destroyed = false;
    this.encoder = new TextEncoder();

    panel.classList.add('terminal-tab');
    this.status = h('span', { class: 'grid-info', role: 'status' });
    this.restartButton = h('button', {
      class: 'btn',
      type: 'button',
      text: t('Restart psql'),
      hidden: true,
      on: { click: () => this.connect() },
    });
    this.screen = h('div', { class: 'terminal-screen' });
    panel.append(
      h(
        'div',
        { class: 'grid-toolbar' },
        this.restartButton,
        this.status,
        h('span', { class: 'terminal-hint', text: t('psql runs on the Gagnastjóri server. Closing the tab ends it.') }),
      ),
      this.screen,
    );

    this._setStatus(t('Loading terminal …'));
    loadXterm()
      .then((xterm) => {
        if (this.destroyed) return;
        this._createTerminal(xterm);
        this.connect();
      })
      .catch((err) => this._setStatus(t('The terminal could not be loaded: {message}', { message: err.message })));
  }

  _createTerminal({ Terminal, FitAddon }) {
    const fontFamily = getComputedStyle(document.documentElement).getPropertyValue('--font-mono').trim() || 'monospace';
    this.term = new Terminal({
      cursorBlink: true,
      fontFamily,
      fontSize: 13,
      scrollback: SCROLLBACK,
      theme: themeColors(this.screen),
    });
    this.fitAddon = new FitAddon();
    this.term.loadAddon(this.fitAddon);
    this.term.open(this.screen);
    this.term.onData((data) => this._sendBytes(this.encoder.encode(data)));
    // Binary input (mouse reports): every character is one byte
    this.term.onBinary((data) => this._sendBytes(Uint8Array.from(data, (c) => c.charCodeAt(0) & 0xff)));
    this.term.onResize(({ cols, rows }) => this._control({ type: 'resize', cols, rows }));
    this._fit();

    this.resizeObserver = new ResizeObserver(() => this._fit());
    this.resizeObserver.observe(this.screen);
    const retheme = () => {
      if (this.term) this.term.options.theme = themeColors(this.screen);
    };
    this.themeObserver = new MutationObserver(retheme);
    this.themeObserver.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
    this.colorScheme = window.matchMedia('(prefers-color-scheme: dark)');
    this.colorScheme.addEventListener('change', retheme);
    this.retheme = retheme;
  }

  /** Start psql (again) over a new WebSocket. */
  connect() {
    if (this.destroyed || !this.term) return;
    this._closeSocket();
    this.restartButton.hidden = true;
    this.finished = false;
    this.started = false;
    this._setStatus(t('Connecting …'));

    const ws = new WebSocket(terminalUrl(this.connId, this.dbname));
    ws.binaryType = 'arraybuffer';
    this.ws = ws;
    ws.addEventListener('open', () => {
      this._fit();
      this._control({ type: 'start', cols: this.term.cols, rows: this.term.rows, csrf_token: getCsrfToken() });
      this.pinger = setInterval(() => this._control({ type: 'ping' }), PING_INTERVAL_MS);
    });
    ws.addEventListener('message', (event) => {
      if (typeof event.data === 'string') this._onControl(event.data);
      else this.term.write(new Uint8Array(event.data));
    });
    ws.addEventListener('close', () => {
      if (this.ws !== ws) return;
      this._closeSocket();
      if (!this.finished) {
        this._finish(this.started ? t('The connection to the terminal was lost.') : t('The terminal could not be opened. Are you still signed in?'));
      }
    });
  }

  activate() {
    this._fit();
    this.term?.focus();
  }

  destroy() {
    this.destroyed = true;
    this._closeSocket();
    this.resizeObserver?.disconnect();
    this.themeObserver?.disconnect();
    this.colorScheme?.removeEventListener('change', this.retheme);
    this.term?.dispose();
    this.term = null;
  }

  _onControl(text) {
    let message;
    try {
      message = JSON.parse(text);
    } catch {
      return;
    }
    if (message.type === 'started') {
      this.started = true;
      this._setStatus(t('psql – database {dbname}', { dbname: this.dbname }));
      this.term.focus();
    } else if (message.type === 'exit') {
      this._finish(exitText(message));
      this._closeSocket();
    } else if (message.type === 'error') {
      this._finish(message.detail ? `${message.error}: ${message.detail}` : message.error);
      this._closeSocket();
    }
  }

  _finish(text) {
    this.finished = true;
    this._setStatus(text);
    this.restartButton.hidden = false;
    // Dim note in the terminal itself, so the scrollback shows where psql ended
    this.term?.write(`\r\n\x1b[2m[${text.replace(/[\x00-\x1f\x7f]/g, ' ')}]\x1b[0m\r\n`);
  }

  _setStatus(text) {
    this.status.textContent = text;
  }

  _fit() {
    if (!this.term || !this.fitAddon || this.screen.clientWidth === 0 || this.screen.clientHeight === 0) return;
    this.fitAddon.fit();
  }

  _sendBytes(bytes) {
    if (this.started && this.ws?.readyState === WebSocket.OPEN) this.ws.send(bytes);
  }

  _control(message) {
    if (this.ws?.readyState === WebSocket.OPEN) this.ws.send(JSON.stringify(message));
  }

  _closeSocket() {
    clearInterval(this.pinger);
    this.pinger = null;
    const ws = this.ws;
    this.ws = null;
    if (ws && ws.readyState <= WebSocket.OPEN) ws.close(1000);
  }
}

registerAction('terminal', openTerminal);

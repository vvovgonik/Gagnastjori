// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Modal dialogs based on <dialog>.

import { h } from './dom.js';
import { t } from './i18n.js';

/**
 * @param {{title: string, body: Node|Node[], buttons?: Array<{label: string, variant?: string,
 *          type?: string, action?: (close: Function) => void}>, className?: string,
 *          onClose?: () => void, form?: boolean}} options
 *   form: wrap body+buttons in a <form>; the button with type "submit" runs on Enter.
 * @returns {{dialog: HTMLDialogElement, close: Function, footer: HTMLElement}}
 */
export function openDialog({ title, body, buttons = [], className = '', onClose, form = false }) {
  const footer = h('footer', { class: 'dialog-footer' });
  const dialog = h('dialog', { class: `dialog ${className}`.trim(), 'aria-label': title });
  const close = () => dialog.close();

  for (const button of buttons) {
    footer.append(
      h('button', {
        class: `btn ${button.variant ? `btn-${button.variant}` : ''}`.trim(),
        type: button.type ?? 'button',
        text: button.label,
        on: button.type === 'submit' ? {} : { click: () => (button.action ? button.action(close) : close()) },
      }),
    );
  }

  const header = h(
    'header',
    { class: 'dialog-header' },
    h('h2', { text: title }),
    h('button', { class: 'dialog-close', type: 'button', 'aria-label': t('Close'), text: '×', on: { click: close } }),
  );
  const content = h('div', { class: 'dialog-body' }, body);

  if (form) {
    const submit = buttons.find((b) => b.type === 'submit');
    const formEl = h(
      'form',
      {
        novalidate: true,
        on: {
          submit: (event) => {
            event.preventDefault();
            submit?.action?.(close);
          },
        },
      },
      content,
      footer,
    );
    dialog.append(header, formEl);
  } else {
    dialog.append(header, content, footer);
  }

  dialog.addEventListener('close', () => {
    onClose?.();
    dialog.remove();
  });
  makeDraggable(dialog, header);
  document.body.append(dialog);
  dialog.showModal();
  return { dialog, close, footer };
}

const KEY_STEP = 20;
const KEEP_VISIBLE = 100; // pixels of the dialog that stay inside the window

/**
 * Move a dialog by dragging its header (pointer), Alt+arrow keys inside the
 * dialog, double click on the header puts it back in the middle.
 */
export function makeDraggable(dialog, handle) {
  let offset = { x: 0, y: 0 };
  const moveTo = (x, y) => {
    // Keep the header reachable: a part of the dialog stays inside the window
    const rect = dialog.getBoundingClientRect();
    const baseLeft = rect.left - offset.x;
    const baseTop = rect.top - offset.y;
    const left = Math.min(Math.max(baseLeft + x, KEEP_VISIBLE - rect.width), window.innerWidth - KEEP_VISIBLE);
    const top = Math.min(Math.max(baseTop + y, 0), window.innerHeight - KEEP_VISIBLE);
    offset = { x: Math.round(left - baseLeft), y: Math.round(top - baseTop) };
    dialog.style.translate = offset.x || offset.y ? `${offset.x}px ${offset.y}px` : '';
  };

  handle.classList.add('dialog-drag-handle');
  handle.addEventListener('pointerdown', (event) => {
    if (event.button !== 0 || event.target.closest('button, input, select, textarea, a')) return;
    event.preventDefault();
    const start = { x: event.clientX - offset.x, y: event.clientY - offset.y };
    handle.setPointerCapture(event.pointerId);
    dialog.classList.add('dragging');
    const move = (moved) => moveTo(moved.clientX - start.x, moved.clientY - start.y);
    const stop = () => {
      dialog.classList.remove('dragging');
      handle.removeEventListener('pointermove', move);
      handle.removeEventListener('pointerup', stop);
      handle.removeEventListener('pointercancel', stop);
    };
    handle.addEventListener('pointermove', move);
    handle.addEventListener('pointerup', stop);
    handle.addEventListener('pointercancel', stop);
  });
  handle.addEventListener('dblclick', (event) => {
    if (!event.target.closest('button')) moveTo(0, 0);
  });
  dialog.addEventListener('keydown', (event) => {
    const step = { ArrowLeft: [-1, 0], ArrowRight: [1, 0], ArrowUp: [0, -1], ArrowDown: [0, 1] }[event.key];
    if (!event.altKey || !step) return;
    event.preventDefault();
    moveTo(offset.x + step[0] * KEY_STEP, offset.y + step[1] * KEY_STEP);
  });
}

/**
 * Ask for confirmation.
 * @returns {Promise<boolean>}
 */
export function confirmDialog({ title, message, confirmLabel = 'OK', danger = false }) {
  return new Promise((resolve) => {
    let result = false;
    openDialog({
      title,
      body: h('p', { text: message }),
      className: 'dialog-confirm',
      buttons: [
        { label: t('Cancel') },
        {
          label: confirmLabel,
          variant: danger ? 'danger' : 'primary',
          action: (close) => {
            result = true;
            close();
          },
        },
      ],
      onClose: () => resolve(result),
    });
  });
}

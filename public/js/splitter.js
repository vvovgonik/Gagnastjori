// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Draggable (and keyboard-operable) vertical splitter between two panes.

/**
 * @param {HTMLElement} splitter  element with role="separator"
 * @param {HTMLElement} pane      the pane whose width is changed (start side: left, or right in RTL)
 * @param {{min?: number, max?: number, storageKey?: string}} [options]
 */
export function initSplitter(splitter, pane, { min = 180, max = 700, storageKey = 'gagnastjori.treeWidth' } = {}) {
  const clamp = (width) => Math.round(Math.min(Math.max(width, min), Math.min(max, window.innerWidth - 200)));

  const apply = (width, persist = true) => {
    const value = clamp(width);
    pane.style.width = `${value}px`;
    splitter.setAttribute('aria-valuenow', String(value));
    if (persist) {
      try {
        localStorage.setItem(storageKey, String(value));
      } catch {
        // storage unavailable (private mode) - ignore
      }
    }
  };

  splitter.setAttribute('aria-valuemin', String(min));
  splitter.setAttribute('aria-valuemax', String(max));

  let stored = null;
  try {
    stored = Number(localStorage.getItem(storageKey));
  } catch {
    stored = null;
  }
  apply(stored > 0 ? stored : pane.getBoundingClientRect().width || 280, false);

  const isRtl = () => getComputedStyle(splitter).direction === 'rtl';

  splitter.addEventListener('pointerdown', (event) => {
    if (event.button !== 0) return;
    event.preventDefault();
    splitter.setPointerCapture(event.pointerId);
    const startX = event.clientX;
    const startWidth = pane.getBoundingClientRect().width;
    const sign = isRtl() ? -1 : 1;
    document.body.classList.add('is-resizing');

    const onMove = (moveEvent) => apply(startWidth + sign * (moveEvent.clientX - startX), false);
    const onUp = (upEvent) => {
      splitter.releasePointerCapture(upEvent.pointerId);
      splitter.removeEventListener('pointermove', onMove);
      splitter.removeEventListener('pointerup', onUp);
      splitter.removeEventListener('pointercancel', onUp);
      document.body.classList.remove('is-resizing');
      apply(pane.getBoundingClientRect().width);
    };
    splitter.addEventListener('pointermove', onMove);
    splitter.addEventListener('pointerup', onUp);
    splitter.addEventListener('pointercancel', onUp);
  });

  splitter.addEventListener('keydown', (event) => {
    const step = event.shiftKey ? 50 : 10;
    const width = pane.getBoundingClientRect().width;
    // Arrows move the splitter: in RTL the pane grows to the left
    const grow = isRtl() ? 'ArrowLeft' : 'ArrowRight';
    const shrink = isRtl() ? 'ArrowRight' : 'ArrowLeft';
    if (event.key === shrink) apply(width - step);
    else if (event.key === grow) apply(width + step);
    else if (event.key === 'Home') apply(min);
    else if (event.key === 'End') apply(max);
    else return;
    event.preventDefault();
  });

  splitter.addEventListener('dblclick', () => apply(280));
}

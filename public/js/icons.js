// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Line icons as inline SVG (no icon font, nothing loaded): drawn with
// currentColor on a 24 × 24 grid, so they follow the text colour of the
// theme. Usable in HTML (buttons) and inside SVG drawings (with x/y).

const SVG_NS = 'http://www.w3.org/2000/svg';

const EYE = ['path', { d: 'M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7S2 12 2 12z' }];

const SHAPES = {
  eye: [EYE, ['circle', { cx: 12, cy: 12, r: 3 }]],
  'eye-off': [EYE, ['circle', { cx: 12, cy: 12, r: 3 }], ['path', { d: 'M3 3l18 18' }]],
  pencil: [['path', { d: 'M16.5 3.5l4 4L8 20H4v-4L16.5 3.5z' }], ['path', { d: 'M14 6l4 4' }]],
  copy: [
    ['rect', { x: 9, y: 9, width: 12, height: 12, rx: 2 }],
    ['path', { d: 'M5 15H4.5A1.5 1.5 0 0 1 3 13.5v-9A1.5 1.5 0 0 1 4.5 3h9A1.5 1.5 0 0 1 15 4.5V5' }],
  ],
  trash: [['path', { d: 'M3 6h18M8 6V4h8v2M5.5 6l1 14h11l1-14M10 10.5v6M14 10.5v6' }]],
  // speech bubble with three dots: the AI assistant
  assistant: [
    ['path', { d: 'M4 5.5A1.5 1.5 0 0 1 5.5 4h13A1.5 1.5 0 0 1 20 5.5v9a1.5 1.5 0 0 1-1.5 1.5H10l-4.5 4V16h0A1.5 1.5 0 0 1 4 14.5z' }],
    ['path', { d: 'M8.5 10h.01M12 10h.01M15.5 10h.01' }],
  ],
  script: [['path', { d: 'M14 3H6.5A1.5 1.5 0 0 0 5 4.5v15A1.5 1.5 0 0 0 6.5 21h11a1.5 1.5 0 0 0 1.5-1.5V8z' }], ['path', { d: 'M14 3v5h5M10 12l-2 2.5 2 2.5M14 12l2 2.5-2 2.5' }]],
};

/** Names of the available icons. */
export const ICONS = Object.freeze(Object.keys(SHAPES));

/**
 * <svg> of an icon (aria-hidden: the button around it carries the label).
 * @param {string} name  one of ICONS
 * @param {{size?: number, x?: number, y?: number, className?: string}} [options]
 */
export function icon(name, { size = 16, x = null, y = null, className = 'icon' } = {}) {
  const shapes = SHAPES[name];
  if (!shapes) throw new Error(`Unknown icon ${name}`);
  const root = document.createElementNS(SVG_NS, 'svg');
  const attrs = {
    class: className,
    width: size,
    height: size,
    viewBox: '0 0 24 24',
    fill: 'none',
    stroke: 'currentColor',
    'stroke-width': 2,
    'stroke-linecap': 'round',
    'stroke-linejoin': 'round',
    'aria-hidden': 'true',
    focusable: 'false',
    x,
    y,
  };
  for (const [key, value] of Object.entries(attrs)) {
    if (value !== null) root.setAttribute(key, String(value));
  }
  for (const [tag, shapeAttrs] of shapes) {
    const shape = document.createElementNS(SVG_NS, tag);
    for (const [key, value] of Object.entries(shapeAttrs)) shape.setAttribute(key, String(value));
    root.append(shape);
  }
  return root;
}

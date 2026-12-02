// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Answers of the AI assistant as a small, safe subset of Markdown: parsed
// into blocks and inline parts here (no DOM, so it can be tested in Node),
// rendered with textContent only by ai.js. Anything not understood stays
// plain text; HTML in the answer is never interpreted.

const FENCE = /^```\s*([A-Za-z0-9_+-]*)\s*$/u;
const HEADING = /^(#{1,4})\s+(.+)$/u;
const BULLET = /^\s*[-*]\s+(.+)$/u;
const NUMBERED = /^\s*\d{1,3}[.)]\s+(.+)$/u;

/**
 * @param {string} text
 * @returns {Array<{type: 'code', lang: string, text: string} | {type: 'heading', level: number, parts: Array}
 *   | {type: 'list', ordered: boolean, items: Array<Array>} | {type: 'paragraph', parts: Array}>}
 */
export function parseAnswer(text) {
  const blocks = [];
  const lines = String(text ?? '').replace(/\r\n?/gu, '\n').split('\n');
  let paragraph = [];
  let list = null;
  const flushParagraph = () => {
    if (paragraph.length) blocks.push({ type: 'paragraph', parts: parseInline(paragraph.join(' ')) });
    paragraph = [];
  };
  const flushList = () => {
    if (list) blocks.push(list);
    list = null;
  };

  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index];
    const fence = FENCE.exec(line);
    if (fence) {
      flushParagraph();
      flushList();
      const code = [];
      for (index += 1; index < lines.length && !/^```\s*$/u.test(lines[index]); index += 1) code.push(lines[index]);
      blocks.push({ type: 'code', lang: fence[1].toLowerCase(), text: code.join('\n') });
      continue;
    }
    if (!line.trim()) {
      flushParagraph();
      flushList();
      continue;
    }
    const heading = HEADING.exec(line);
    if (heading) {
      flushParagraph();
      flushList();
      blocks.push({ type: 'heading', level: heading[1].length, parts: parseInline(heading[2]) });
      continue;
    }
    const bullet = BULLET.exec(line);
    const numbered = bullet ? null : NUMBERED.exec(line);
    if (bullet || numbered) {
      flushParagraph();
      const ordered = Boolean(numbered);
      if (list && list.ordered !== ordered) flushList();
      if (!list) list = { type: 'list', ordered, items: [] };
      list.items.push(parseInline((bullet ?? numbered)[1]));
      continue;
    }
    if (list && /^\s{2,}\S/u.test(line)) {
      // continuation of the last list item
      const items = list.items;
      items[items.length - 1] = [...items[items.length - 1], { type: 'text', text: ' ' }, ...parseInline(line.trim())];
      continue;
    }
    flushList();
    paragraph.push(line.trim());
  }
  flushParagraph();
  flushList();
  return blocks;
}

/**
 * Inline parts: `code`, **strong**, *em* / _em_, everything else text.
 * @returns {Array<{type: 'text'|'code'|'strong'|'em', text: string}>}
 */
export function parseInline(text) {
  const parts = [];
  const pattern = /`([^`]+)`|\*\*([^*]+)\*\*|(?<![\w*])\*([^*\s][^*]*)\*(?![\w*])|(?<![\w])_([^_\s][^_]*)_(?![\w])/gu;
  let last = 0;
  for (const match of text.matchAll(pattern)) {
    if (match.index > last) parts.push({ type: 'text', text: text.slice(last, match.index) });
    if (match[1] !== undefined) parts.push({ type: 'code', text: match[1] });
    else if (match[2] !== undefined) parts.push({ type: 'strong', text: match[2] });
    else parts.push({ type: 'em', text: match[3] ?? match[4] });
    last = match.index + match[0].length;
  }
  if (last < text.length) parts.push({ type: 'text', text: text.slice(last) });
  return parts;
}

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Word diff of two SQL texts (original statement and the corrected one of the
// AI assistant): tokens are words, single other characters and runs of
// whitespace; longest common subsequence. No DOM, tested with Node.

/** Above this many tokens per side the texts are shown as removed/added whole. */
export const MAX_DIFF_TOKENS = 3000;

const TOKEN = /\s+|[\p{L}\p{N}_$]+|[^\s\p{L}\p{N}_$]/gu;

export function tokens(text) {
  return String(text ?? '').match(TOKEN) ?? [];
}

/**
 * @param {string} before
 * @param {string} after
 * @returns {Array<{type: 'same'|'del'|'add', text: string}>}  adjacent parts of a type merged
 */
export function diffWords(before, after) {
  const a = tokens(before);
  const b = tokens(after);
  const parts = [];
  const push = (type, text) => {
    if (!text) return;
    const last = parts.at(-1);
    if (last?.type === type) last.text += text;
    else parts.push({ type, text });
  };
  if (a.length > MAX_DIFF_TOKENS || b.length > MAX_DIFF_TOKENS) {
    push('del', a.join(''));
    push('add', b.join(''));
    return parts;
  }
  // lengths of the longest common subsequences of the suffixes
  const width = b.length + 1;
  const lcs = new Uint32Array((a.length + 1) * width);
  for (let i = a.length - 1; i >= 0; i -= 1) {
    for (let j = b.length - 1; j >= 0; j -= 1) {
      lcs[i * width + j] = a[i] === b[j] ? lcs[(i + 1) * width + j + 1] + 1 : Math.max(lcs[(i + 1) * width + j], lcs[i * width + j + 1]);
    }
  }
  let i = 0;
  let j = 0;
  while (i < a.length && j < b.length) {
    if (a[i] === b[j]) {
      push('same', a[i]);
      i += 1;
      j += 1;
    } else if (lcs[(i + 1) * width + j] >= lcs[i * width + j + 1]) {
      push('del', a[i]);
      i += 1;
    } else {
      push('add', b[j]);
      j += 1;
    }
  }
  push('del', a.slice(i).join(''));
  push('add', b.slice(j).join(''));
  return tidy(parts);
}

/**
 * Join changes separated only by whitespace into one removed and one added
 * part (", b" instead of "," " " "b "), whitespace common to both sides stays
 * unchanged.
 */
function tidy(parts) {
  const result = [];
  const push = (type, text) => {
    if (!text) return;
    const last = result.at(-1);
    if (last?.type === type) last.text += text;
    else result.push({ type, text });
  };
  let i = 0;
  while (i < parts.length) {
    if (parts[i].type === 'same') {
      push('same', parts[i].text);
      i += 1;
      continue;
    }
    // a group of changes and whitespace-only unchanged parts between them
    let end = i;
    let last = i;
    while (end < parts.length && (parts[end].type !== 'same' || (!parts[end].text.trim() && parts[end + 1] && parts[end + 1].type !== 'same'))) {
      if (parts[end].type !== 'same') last = end;
      end += 1;
    }
    let removed = '';
    let added = '';
    for (const part of parts.slice(i, last + 1)) {
      if (part.type !== 'add') removed += part.text;
      if (part.type !== 'del') added += part.text;
    }
    const lead = commonWhitespace(removed, added, (text) => text.match(/^\s*/u)[0], (a, b) => a.startsWith(b));
    const trail = commonWhitespace(removed.slice(lead.length), added.slice(lead.length), (text) => text.match(/\s*$/u)[0], (a, b) => a.endsWith(b));
    push('same', lead);
    push('del', removed.slice(lead.length, removed.length - trail.length));
    push('add', added.slice(lead.length, added.length - trail.length));
    push('same', trail);
    i = last + 1;
  }
  return result;
}

function commonWhitespace(a, b, take, has) {
  const x = take(a);
  const y = take(b);
  const shorter = x.length <= y.length ? x : y;
  return has(x, shorter) && has(y, shorter) ? shorter : '';
}

/** Whether the diff changes anything but whitespace. */
export function hasChanges(parts) {
  return parts.some((part) => part.type !== 'same' && part.text.trim());
}

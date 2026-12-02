// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Single ESM bundle of the CodeMirror 6 parts Gagnastjori uses.
export { EditorState, EditorSelection, Compartment, Prec, StateField, StateEffect } from '@codemirror/state';
export {
  EditorView, keymap, lineNumbers, highlightActiveLine, highlightActiveLineGutter,
  drawSelection, placeholder, Decoration,
} from '@codemirror/view';
export {
  defaultKeymap, history, historyKeymap, indentWithTab,
} from '@codemirror/commands';
export {
  syntaxHighlighting, defaultHighlightStyle, bracketMatching, indentOnInput,
} from '@codemirror/language';
export {
  autocompletion, completionKeymap, closeBrackets, closeBracketsKeymap, closeCompletion,
} from '@codemirror/autocomplete';
export { searchKeymap, highlightSelectionMatches } from '@codemirror/search';
// Stable tok-* classes; their colours come from app.css (light and dark theme)
export { classHighlighter } from '@lezer/highlight';
export { sql, PostgreSQL } from '@codemirror/lang-sql';

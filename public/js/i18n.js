// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// User interface translations: gettext catalogs (po/*.po) served as JSON by
// GET /i18n/:language.json. English texts are the message ids; the server
// chooses the language and sets <html data-language dir>.
//
// The catalog is loaded with top-level await, so every module importing this
// one can translate texts at import time.
//
//   t('Save')                                  → "Speichern"
//   t('Delete {name}?', { name })              → placeholders in braces
//   tn('{n} row', '{n} rows', count)           → plural forms; {n} is formatted
//   tc('verb', 'Open')                         → with message context
//
// Extraction: tools/i18n-update (xgettext keywords t, tn:1,2, tc:1c,2).

import { createTranslator } from './translator.js';

const root = document.documentElement;

/** Language code as used by the catalogs, e.g. "de" or "pt_BR". */
export const language = root.dataset.language || 'en';

/** BCP 47 tag for Intl formatting, e.g. "de" or "pt-BR". */
export const locale = language.replace('_', '-');

/** Text direction of the language: "ltr" or "rtl". */
export const direction = root.dir === 'rtl' ? 'rtl' : 'ltr';

let catalog = { messages: {}, pluralForms: null };

// Top-level await (ES2022) is unknown to JSHint 2.13
// jshint ignore:start
if (language !== 'en') {
  try {
    const res = await fetch(`/i18n/${encodeURIComponent(language)}.json`, {
      headers: { Accept: 'application/json' },
      credentials: 'same-origin',
    });
    if (res.ok) {
      const json = await res.json();
      catalog = { messages: json.messages ?? {}, pluralForms: json.plural_forms };
    }
  } catch {
    // Untranslated (English) texts are better than no user interface
  }
}
// jshint ignore:end

/**
 * t(msgid, vars): translate; {name} placeholders are replaced from vars.
 * tc(context, msgid, vars): with message context.
 * tn(singular, plural, count, vars): plural forms; {n} is the formatted count.
 */
export const { t, tc, tn } = createTranslator({ ...catalog, locale });

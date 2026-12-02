// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Message lookup for one catalog (see i18n.js, which loads the catalog of
// the UI language). Kept free of DOM and network access so it can be tested.

import { compilePluralForms } from './plural.js';

const CONTEXT_SEPARATOR = '\u0004';

/** English rule, used without a catalog or with an invalid Plural-Forms header. */
const englishPlural = (n) => (n === 1 ? 0 : 1);

function interpolate(text, vars) {
  if (!vars) return text;
  return text.replace(/\{(\w+)\}/gu, (match, key) => (Object.hasOwn(vars, key) ? String(vars[key]) : match));
}

/**
 * @param {{messages?: Record<string, string | string[]>, pluralForms?: string | null, locale?: string}} [catalog]
 *   messages: msgid (or "context\u0004msgid") → translation, or plural forms
 * @returns {{t: Function, tc: Function, tn: Function}}
 */
export function createTranslator({ messages = {}, pluralForms = null, locale = 'en' } = {}) {
  const pluralIndex = compilePluralForms(pluralForms) ?? englishPlural;
  const numberFormat = new Intl.NumberFormat(locale);

  /** Translate a text; {name} placeholders are replaced from vars. */
  function t(msgid, vars) {
    const text = messages[msgid];
    return interpolate(typeof text === 'string' ? text : msgid, vars);
  }

  /** Translate with message context (for texts that are ambiguous in English). */
  function tc(context, msgid, vars) {
    const text = messages[`${context}${CONTEXT_SEPARATOR}${msgid}`];
    return interpolate(typeof text === 'string' ? text : msgid, vars);
  }

  /** Translate a text with plural forms; {n} is the count formatted for the locale. */
  function tn(singular, plural, count, vars) {
    const forms = messages[singular];
    let text;
    if (Array.isArray(forms) && forms.length) {
      text = forms[pluralIndex(count)] ?? forms[forms.length - 1];
    } else {
      text = count === 1 ? singular : plural;
    }
    return interpolate(text, { n: numberFormat.format(count), ...vars });
  }

  return { t, tc, tn };
}

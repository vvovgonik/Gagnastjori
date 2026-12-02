// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Number and size formatting in the UI language.

import { locale } from './i18n.js';

const BYTE_UNITS = ['B', 'kB', 'MB', 'GB', 'TB', 'PB'];

export function formatBytes(bytes) {
  if (bytes === null || bytes === undefined) return '';
  let value = Number(bytes);
  let unit = 0;
  while (value >= 1024 && unit < BYTE_UNITS.length - 1) {
    value /= 1024;
    unit += 1;
  }
  const digits = unit === 0 || value >= 100 ? 0 : value >= 10 ? 1 : 2;
  return `${value.toLocaleString(locale, { maximumFractionDigits: digits })} ${BYTE_UNITS[unit]}`;
}

/** Compact count: 950, 1.2K, 3.4M (in the UI language). */
export function formatCount(count) {
  if (count === null || count === undefined) return '';
  return new Intl.NumberFormat(locale, { notation: 'compact', maximumFractionDigits: 1 }).format(count);
}

export function formatNumber(number) {
  if (number === null || number === undefined) return '';
  return new Intl.NumberFormat(locale).format(number);
}

/** Fixed number of decimals in the UI locale (e.g. 99,62). */
export function formatDecimal(number, digits = 1) {
  if (number === null || number === undefined) return '';
  return new Intl.NumberFormat(locale, { minimumFractionDigits: digits, maximumFractionDigits: digits }).format(number);
}

/**
 * Date and time of a stored timestamp ("2026-12-01T10:30:00.000Z" or
 * "2026-12-01 10:30:00" in UTC) in the UI language; '–' for none.
 */
export function formatDateTime(value) {
  if (!value) return '–';
  const iso = value.includes('T') ? value : `${value.replace(' ', 'T')}Z`;
  const date = new Date(iso);
  return Number.isNaN(date.getTime()) ? value : date.toLocaleString(locale);
}

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// gettext Plural-Forms: "nplurals=3; plural=(n==1 ? 0 : n==2 ? 1 : 2);" is a
// C expression over n. It is parsed here (recursive descent, no eval: the
// CSP forbids it anyway). Supported: integers, n, parentheses, unary ! and -,
// * / % + - < > <= >= == != && || and ?: with C precedence.

/**
 * Compile the plural expression of a Plural-Forms header.
 * @param {string | null | undefined} header
 * @returns {((n: number) => number) | null} index of the plural form, or null if invalid
 */
export function compilePluralForms(header) {
  const source = /plural\s*=\s*([^;]+)/u.exec(header ?? '')?.[1];
  if (!source) return null;
  try {
    const tokens = source.match(/\d+|n|\|\||&&|[=!<>]=|[-+*/%!<>?:()]/gu) ?? [];
    if (tokens.join('') !== source.replace(/\s+/gu, '')) return null;
    const ast = new PluralParser(tokens).parse();
    return (n) => Math.trunc(Number(evaluate(ast, n)));
  } catch {
    return null;
  }
}

class PluralParser {
  constructor(tokens) {
    this.tokens = tokens;
    this.pos = 0;
  }

  parse() {
    const node = this.ternary();
    if (this.pos !== this.tokens.length) throw new Error('trailing tokens');
    return node;
  }

  peek() {
    return this.tokens[this.pos];
  }

  next() {
    return this.tokens[this.pos++];
  }

  expect(token) {
    if (this.next() !== token) throw new Error(`expected ${token}`);
  }

  ternary() {
    const test = this.binary(0);
    if (this.peek() !== '?') return test;
    this.next();
    const then = this.ternary();
    this.expect(':');
    return { op: '?', args: [test, then, this.ternary()] };
  }

  binary(level) {
    const levels = [['||'], ['&&'], ['==', '!='], ['<', '>', '<=', '>='], ['+', '-'], ['*', '/', '%']];
    if (level === levels.length) return this.unary();
    let left = this.binary(level + 1);
    while (levels[level].includes(this.peek())) {
      const op = this.next();
      left = { op, args: [left, this.binary(level + 1)] };
    }
    return left;
  }

  unary() {
    if (this.peek() === '!' || this.peek() === '-') return { op: `u${this.next()}`, args: [this.unary()] };
    const token = this.next();
    if (token === '(') {
      const node = this.ternary();
      this.expect(')');
      return node;
    }
    if (token === 'n') return { op: 'n' };
    if (/^\d+$/u.test(token ?? '')) return { op: 'num', value: Number(token) };
    throw new Error(`unexpected ${token}`);
  }
}

function evaluate(node, n) {
  const [a, b, c] = node.args ?? [];
  const v = (x) => Number(evaluate(x, n));
  switch (node.op) {
    case 'n':
      return n;
    case 'num':
      return node.value;
    case '?':
      return v(a) ? v(b) : v(c);
    case '||':
      return v(a) || v(b) ? 1 : 0;
    case '&&':
      return v(a) && v(b) ? 1 : 0;
    case '==':
      return v(a) === v(b) ? 1 : 0;
    case '!=':
      return v(a) !== v(b) ? 1 : 0;
    case '<':
      return v(a) < v(b) ? 1 : 0;
    case '>':
      return v(a) > v(b) ? 1 : 0;
    case '<=':
      return v(a) <= v(b) ? 1 : 0;
    case '>=':
      return v(a) >= v(b) ? 1 : 0;
    case '+':
      return v(a) + v(b);
    case '-':
      return v(a) - v(b);
    case '*':
      return v(a) * v(b);
    case '/':
      return Math.trunc(v(a) / v(b));
    case '%':
      return v(a) % v(b);
    case 'u!':
      return v(a) ? 0 : 1;
    case 'u-':
      return -v(a);
    default:
      throw new Error(`unknown operator ${node.op}`);
  }
}

// SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
// SPDX-License-Identifier: AGPL-3.0-or-later

// Build vendored ESM bundles into public/vendor/.
import { build } from 'esbuild';
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const out = join(here, '..', '..', 'public', 'vendor');
const pkgDir = (pkg) => join(here, 'node_modules', pkg);
const version = (pkg) => JSON.parse(readFileSync(join(pkgDir(pkg), 'package.json'))).version;

mkdirSync(join(out, 'tabulator'), { recursive: true });

await build({
  entryPoints: [join(here, 'codemirror.entry.js')],
  bundle: true,
  format: 'esm',
  minify: true,
  target: 'es2020',
  legalComments: 'eof',
  banner: { js: `/*! CodeMirror 6 (@codemirror/view ${version('@codemirror/view')}) | MIT License | https://codemirror.net */` },
  outfile: join(out, 'codemirror.js'),
});

// xterm.js creates <style> elements without a nonce, which the page's CSP
// blocks: route them through __xtermStyle (banner), which sets the nonce
// given to setStyleNonce() (xterm.entry.js).
const xtermStyleNonce = {
  name: 'xterm-style-nonce',
  setup(b) {
    b.onLoad({ filter: /@xterm[\\/]xterm[\\/]lib[\\/]xterm\.mjs$/ }, (args) => {
      const source = readFileSync(args.path, 'utf8');
      const patched = source.replace(/([\w$.]+)\.createElement\("style"\)/g, '__xtermStyle($1)');
      const count = (source.match(/\.createElement\("style"\)/g) ?? []).length;
      if (count === 0) throw new Error('xterm.js: no createElement("style") found - check the CSP patch');
      return { contents: patched, loader: 'js' };
    });
  },
};

await build({
  entryPoints: [join(here, 'xterm.entry.js')],
  bundle: true,
  format: 'esm',
  minify: true,
  target: 'es2020',
  legalComments: 'eof',
  plugins: [xtermStyleNonce],
  banner: {
    js: `/*! xterm.js ${version('@xterm/xterm')} + addon-fit ${version('@xterm/addon-fit')} | MIT License | https://xtermjs.org */\n` +
      'const __xtermStyle=(d)=>{const s=d.createElement("style");const n=globalThis.__gagnastjoriXtermNonce;if(n)s.nonce=n;return s;};',
  },
  outfile: join(out, 'xterm', 'xterm.js'),
});
mkdirSync(join(out, 'xterm'), { recursive: true });
copyFileSync(join(pkgDir('@xterm/xterm'), 'css/xterm.css'), join(out, 'xterm/xterm.css'));
copyFileSync(join(pkgDir('@xterm/xterm'), 'LICENSE'), join(out, 'xterm/LICENSE'));

const tabulator = pkgDir('tabulator-tables');
copyFileSync(join(tabulator, 'dist/js/tabulator_esm.min.js'), join(out, 'tabulator/tabulator_esm.min.js'));
copyFileSync(join(tabulator, 'dist/css/tabulator.min.css'), join(out, 'tabulator/tabulator.min.css'));
copyFileSync(join(tabulator, 'LICENSE'), join(out, 'tabulator/LICENSE'));
copyFileSync(join(pkgDir('@codemirror/view'), 'LICENSE'), join(out, 'codemirror.LICENSE'));

const versions = Object.fromEntries(
  ['@codemirror/state', '@codemirror/view', '@codemirror/lang-sql', 'tabulator-tables', '@xterm/xterm', '@xterm/addon-fit'].map(
    (p) => [p, version(p)],
  ),
);
writeFileSync(join(out, 'VERSIONS.json'), `${JSON.stringify(versions, null, 2)}\n`);
console.log('vendor build complete', versions);

---
title: "Vendored frontend bundles change on every esbuild bump, even with no library change"
author: Dirk
date: 2026-12-23
branch: vendor-update-esbuild-codemirror
cost: { minutes: 6, tokens: 24390 }
id: l-4847efd1
scope: repo
status: active
src: agent
touches:
  - public/vendor/VERSIONS.json
  - public/vendor/codemirror.js
  - public/vendor/xterm/xterm.js
  - tools/vendor/package-lock.json
  - tools/vendor/package.json
  - tools/vendor/build.mjs
---

## Decided
- Vendored frontend libraries are bumped in tools/vendor and rebuilt with npm run build into public/vendor. The committed bundles are the artifacts; Node is only needed to update them.
- esbuild is a build-only dev dependency and is not shipped. Its advisory was a dev-server issue, but npm audit still flags it, so bumps keep npm audit clean.

## Tried and ruled out
- Updating only the lockfile for esbuild and skipping the rebuild: public/vendor would then be built by an old compiler while the lockfile says otherwise.

## Watch out
- An esbuild bump rewrites public/vendor/codemirror.js and public/vendor/xterm/xterm.js even when no library version changed. Review those diffs as generated output.
- The xterm bundle needs its CSP nonce patch. The build throws if the patch pattern is missing, so a clean build is the check. Frontend tests do not cover the editor or the psql terminal in a browser, so check those by hand.
- npm install blocks esbuild's postinstall script (allowScripts). The build still works because esbuild uses its platform binary package.
- In the code: tools/vendor/build.mjs (xtermStyleNonce plugin), tools/vendor/package.json, public/vendor/VERSIONS.json.

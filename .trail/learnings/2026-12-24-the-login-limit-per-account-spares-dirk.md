---
title: The login limit per account spares browsers that have logged in before
author: Dirk
date: 2026-12-24
branch: fix/hardening
cost: { minutes: 10, tokens: 114308 }
id: l-79f03e1c
scope: repo
status: active
src: agent
touches:
  - lib/Gagnastjori/Controller/Auth.pm
  - lib/Gagnastjori/Service/Password.pm
  - lib/Gagnastjori/Model/LoginFailures.pm
---

## Decided
- Failed logins are also limited per account from any address. Alone, that would let anybody lock an administrator out, so a signed cookie marks browsers that have logged in to the account; only the limits per address apply to them.
- The attempt is counted before the password is checked and taken back afterwards: the check runs in a subprocess, and parallel requests would otherwise all pass the limit.
- At most two password checks run at a time, as each needs 64 MB. More wait, then the answer is 503.
- New server profiles default to an encrypted connection in the API, the dialog and the command line. The column default in the database stays `prefer`: SQLite would need the table rebuilt, and every way to create a profile names the mode.
- In the code: `login` in `lib/Gagnastjori/Controller/Auth.pm`, `check_p` in `lib/Gagnastjori/Service/Password.pm`, `lib/Gagnastjori/Model/LoginFailures.pm`.

## Watch out
- Online tests that create a profile must name `ssl_mode` `prefer`, as a local PostgreSQL often has no TLS.
- The hash for unknown user names must be created in the parent process. In the subprocess it would be created every time, and the longer answer would tell which users exist.

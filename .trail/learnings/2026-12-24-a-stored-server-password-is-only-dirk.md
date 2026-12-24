---
title: "A stored server password is only used for the host, port and SSL mode it was entered for"
author: Dirk
date: 2026-12-24
branch: fix/stored-password-changed-host
cost: { minutes: 1, tokens: 2344 }
id: l-37cd8af4
scope: repo
status: active
src: agent
touches:
  - lib/Gagnastjori/Controller/Connection.pm
  - public/js/connections.js
  - lib/Gagnastjori/Service/ConnMgr.pm
---

## Decided
- Changing host, port or SSL mode of a server profile needs every stored password of the profile again, not only that of the default login: groups connect with the other logins, so those would go to the new host, too.
- The update is refused as a whole, naming each login. Nothing is removed silently, as groups would lose their access without anyone noticing.
- The command line keeps the passwords: whoever runs it can read the master key anyway.
- In the code: `update`, `test` and `_other_passwords` in `lib/Gagnastjori/Controller/Connection.pm`, the dialog in `public/js/connections.js`.

## Watch out
- Database and user name may change without the password. That is only safe because `dsn_for` in `lib/Gagnastjori/Service/ConnMgr.pm` quotes every value. A new connection parameter that decides where the password goes belongs in `@TARGET_FIELDS`.

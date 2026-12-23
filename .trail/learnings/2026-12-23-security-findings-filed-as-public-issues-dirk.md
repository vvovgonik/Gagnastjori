---
title: "Security findings filed as public issues, not private advisories, because the repo is public"
author: Dirk
date: 2026-12-23
branch: master
cost: { minutes: 14, tokens: 726887 }
id: l-c05a2b16
scope: repo
status: active
src: agent
touches:
  - lib/Gagnastjori/Service/ConnMgr.pm
  - lib/Gagnastjori/Controller/DDL.pm
  - lib/Gagnastjori/Service/SQLScript.pm
---

## Decided
- The 13 security review findings were filed as public GitHub issues (#1-#13), one per finding, at the user's explicit choice.
- The High items (#1-#3) are candidates from source reading and not reproduced at runtime.

## Tried and ruled out
- Private security advisory (draft, admin-only): offered as the recommended option, not chosen by the user.
- Public issues only for Low/Medium, High held back in a private advisory: offered, not chosen.
- Holding all issues until fixes exist: offered, not chosen.

## Watch out
- The repo vvovgonik/Gagnastjori is PUBLIC. Issues #1-#3 disclose unfixed candidate vulnerabilities to everyone.
- Any further security work here should consider a private advisory first (repo admins only) and fixes before publicizing details.
- In the code: lib/Gagnastjori/Service/ConnMgr.pm (dsn_for), lib/Gagnastjori/Controller/DDL.pm (_objects), lib/Gagnastjori/Service/SQLScript.pm.

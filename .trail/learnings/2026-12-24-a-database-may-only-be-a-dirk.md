---
title: A database may only be a template for users who may see and read everything in it
author: Dirk
date: 2026-12-24
branch: fix/database-template-rights
cost: { minutes: 9, tokens: 62659 }
id: l-93e425d7
scope: repo
status: active
src: agent
touches:
  - README.md
  - docs/berechtigungskonzept.md
  - lib/Gagnastjori.pm
  - lib/Gagnastjori/Controller/DDL.pm
  - lib/Gagnastjori/Controller/Monitor.pm
  - lib/Gagnastjori/Controller/Tree.pm
  - lib/Gagnastjori/Service/DDL.pm
  - lib/Gagnastjori/Service/DDL/Column.pm
  - lib/Gagnastjori/Service/DDL/Constraint.pm
  - lib/Gagnastjori/Service/DDL/Database.pm
---

## Decided
- The template of a new database needs tree.browse and data.read on the whole database, and a deny rule for any schema or object inside refuses it: the copy contains everything, and rules that name the original database do not apply to the copy.
- A narrower allow rule inside a denied part does not help. The check is deliberately strict, as it does not know which objects exist.
- template0 and template1 are free to use, even with a deny rule: PostgreSQL copies template1 anyway when no template is given.
- In the code: allowed_throughout in Service/Authz.pm, references in Service/DDL/Database.pm, _check_template in Controller/DDL.pm.

## Tried and ruled out
- Only visible and data.read on the database (considered, not built): a schema hidden by a deny rule would be readable in the copy.

---
title: "Views calling functions that run SQL text need query.run, found by C symbol in the stored query, not by dependencies"
author: Dirk
date: 2026-12-24
branch: fix/view-code-functions
cost: { minutes: 5, tokens: 69729 }
id: l-a2e70e61
scope: repo
status: active
src: agent
touches:
  - README.md
  - docs/berechtigungskonzept.md
  - lib/Gagnastjori/Controller/DDL.pm
  - t/59-object-permissions.t
  - t/94-ddl-table-online.t
  - tools/vendor/package.json
  - lib/Gagnastjori/Service/ConnMgr.pm
  - lib/Gagnastjori/Service/DDL/Util.pm
  - lib/Gagnastjori/Service/SQLScript.pm
  - t/92-ddl-util.t
---

## Decided
- A view that calls a function running SQL given as text (query_to_xml, ts_stat, crosstab, dblink ...) needs query.run. The functions are looked up in the stored query and matched by C symbol.
- In the code: @RUNS_TEXT and $SQL_SOURCES in Service/DDL/View.pm, t/59-view-sources-online.t.

## Tried and ruled out
- Including pg_catalog in the dependency query: PostgreSQL records no dependency on built-in functions, so pg_depend has no row for query_to_xml.
- Matching by name, schema or the PARALLEL flag: ALTER FUNCTION changes all three, and in the app that needs only ddl.alter.
- An allowlist of harmless functions: about 3000 built-in ones, and ordinary views would need query.run.

## Watch out
- The list is of known functions. A new PostgreSQL version or extension with such a function needs an entry.
- Only views are checked. Column defaults and type changes (USING) accept the same functions, and a materialized view runs its query before the check.

---
title: A foreign key needs read access to the rows of its target; an existing index needs rights on its table too
author: Dirk
date: 2026-12-24
branch: fix/ddl-referenced-objects
cost: { minutes: 18, tokens: 212891 }
id: l-d824a677
scope: repo
status: active
src: agent
touches:
  - README.md
  - docs/berechtigungskonzept.md
  - lib/Gagnastjori/Controller/DDL.pm
  - t/59-object-permissions.t
  - lib/Gagnastjori.pm
  - lib/Gagnastjori/Service/Terminal.pm
  - lib/Gagnastjori/Service/Terminal/Process.pm
  - po/de.po
  - po/gagnastjori.pot
  - public/js/terminal.js
---

## Decided
- The table a new foreign key refers to must be visible and its rows readable (data.read). A foreign key tells whether a value exists in that table, so the rule is the one for views. A reference to the own table is exempt.
- An existing index needs the capability on its own name and on its table. The table comes from the catalog, never from the request.
- The index of a hidden table gets exactly the answer of an index that does not exist (404), otherwise the difference would show that it is there. Dropping an unknown index is therefore 404 now, no longer PostgreSQL's error.
- Defaults of new columns and domains are written in parentheses, so PostgreSQL refuses anything after the expression.
- In the code: references, catalog_references and owning_table_p of the DDL kinds, _check_references and _check_related_p in Controller/DDL.pm.

## Tried and ruled out
- Taking the rights of an index only from its table (considered, not built): rules that deny an index by its name would silently stop working.
- Leaving out foreign keys to hidden tables when a table is copied (considered, not built): the copy would differ from the source without a word.

## Watch out
- Text that users write in front of or between other clauses needs parentheses; the check of expressions does not notice clauses such as REFERENCES.
- Mojo::Promise->resolve without a value calls the next callback without arguments, which breaks signatures with one parameter: resolve(undef).

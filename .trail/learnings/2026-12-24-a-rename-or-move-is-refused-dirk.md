---
title: A rename or move is refused if the user would gain any permission by it
author: Dirk
date: 2026-12-24
branch: fix/rename-around-rules
cost: { minutes: 6, tokens: 132246 }
id: l-488910c6
scope: repo
status: active
src: agent
---

## Decided
- Rules go by names, so a new name or schema must not give the user a permission they lack at the old one, on the object or on anything in it. All capabilities count, not only reading. Losing permissions is fine.
- What is inside a database or schema is not looked up: the two places are compared for every name the rules can tell apart (names they mention, one per prefix, any other name). A deny rule for an object that does not exist therefore blocks the rename too.
- The answer has its own field, gained_permission: the user interface words "permission" as one the account lacks, which would mislead here.
- In the code: gained and _places_inside in Service/Authz.pm, _gain_error in Controller/DDL.pm; the present schema of an extension comes from the catalog (moved_from_p in Service/DDL/Extension.pm).

## Tried and ruled out
- Refusing whenever a deny rule exists inside, as for a database template (considered, not built): it would also block renames after which the same rules still hold, and misses allow rules for the new name.

## Watch out
- Catalog queries need $1, not ?: a pooled connection takes only dollar placeholders once a DDL statement ran on it, so ? works in one test and fails in the next.
- Indexes and sequences that move along when their table changes its schema are not compared by their own names.

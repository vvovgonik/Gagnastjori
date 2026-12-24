---
title: "Expressions calling functions that run SQL text need query.run, checked by called name before the first statement"
author: Dirk
date: 2026-12-24
branch: fix/expression-code-functions
cost: { minutes: 8, tokens: 162634 }
id: l-4d4ab602
scope: repo
status: active
src: agent
---

## Decided
- Defaults, CHECK, USING, index and trigger WHEN expressions follow the same rule as views: calling a function that runs SQL given as text needs query.run.
- The names called are collected where every expression is validated, and the database is asked whether a function with such a name has one of the listed C symbols, in any schema. In doubt it is refused (ts_rewrite with three arguments, for example).
- The check runs before the first statement: ADD COLUMN evaluates the default at once, and an error message is enough to leak a value.
- In the code: check_expression and calls_in_expressions in Service/DDL/Util.pm, Service/DDL/RunsText.pm, _check_called_p in Controller/DDL.pm.

## Tried and ruled out
- A temporary view with the expression, to reuse the check for views (considered, not built): it needs the TEMP privilege, and a new table, VALUE in a domain and NEW/OLD in a trigger have nothing to select from.

## Watch out
- A name written as U&"..." is refused as a function name, also with UESCAPE, because the check does not decode it.
- An unquoted name can start with any non-ASCII character, not only letters.
- A function renamed by a parallel request between the check and the statement would be missed.
- Functions in hidden schemas are not refused in expressions, only in views.

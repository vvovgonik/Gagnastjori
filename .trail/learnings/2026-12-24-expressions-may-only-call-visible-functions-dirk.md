---
title: Expressions may only call visible functions; unqualified names count through the search path before every statement
author: Dirk
date: 2026-12-24
branch: fix/expression-hidden-functions
cost: { minutes: 20, tokens: 58462 }
id: l-0044c824
scope: repo
status: active
src: agent
---

## Decided
- A function an expression calls by name must be visible, as in a view, also for users with query.run. Built-in schemas are left out, as in views.
- A name without schema means every function of that name in the current search_path, because which one PostgreSQL picks depends on the arguments. Exception: functions of an extension that overload a built-in one (citext adds replace and others), otherwise plain built-in calls would be refused wherever such an extension sits in a schema the user cannot see.
- Operators, casts and the notation row.function are not looked at. Views do not check the functions of operators either.
- In the code: called_functions_p in Service/DDL/RunsText.pm, _called_function in Service/DDL/Util.pm, _check_called_p in Controller/DDL.pm.

## Tried and ruled out
- Checking once before the first statement: an expression can call set_config and change the search_path for the next statement of the same request (reproduced), and the changed path stayed for the next request.

## Watch out
- An extension function without a built-in namesake (uuid_generate_v4 in public) is refused in a default if the user cannot see its schema.

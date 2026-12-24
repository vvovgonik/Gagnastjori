---
title: "Materialized views are created empty, checked, and only then filled"
author: Dirk
date: 2026-12-24
branch: fix/matview-check-before-data
cost: { minutes: 15, tokens: 59598 }
id: l-46404def
scope: repo
status: active
src: agent
touches:
  - ".github/workflows/pr-agent.yml"
---

## Decided
- A materialized view is always created WITH NO DATA. What its query reads is checked right after that statement, and REFRESH fills it afterwards in the same transaction. Before, the query ran first, and an error message could show values of hidden tables.
- The check sits directly behind the statement that defines each view, for plain views and for several views in one request too. If the number of defining statements and views differs, the request is refused.
- In the code: defines_view and defined_views in Service/DDL/View.pm, _build_and_run in Controller/DDL.pm.

## Tried and ruled out
- REFRESH as the last statement: after OWNER TO the query runs with the rights of the new owner, who may not be allowed to read the tables (reproduced on PostgreSQL 18).

## Watch out
- A new statement that runs the query of a view, or renames the view, must come after the check: it looks the view up under its old name.

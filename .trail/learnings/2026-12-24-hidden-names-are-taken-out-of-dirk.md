---
title: "Hidden names are taken out of PostgreSQL's DDL errors by looking for the names, not the wording"
author: Dirk
date: 2026-12-24
branch: fix/hidden-names-in-ddl-errors
cost: { minutes: 22, tokens: 141454 }
id: l-2c9f3357
scope: repo
status: active
src: agent
---

## Decided
- After a failed DDL statement, names from the catalog that occur in the message, detail or hint are looked up, and the ones the user may not see decide: lines of the detail are left out and counted, the message is replaced by a general one, the hint is dropped. The query history stores the same text.
- A bare name that both a hidden and a visible object have counts as hidden, unless the statement itself names it. The safe side: the text does not tell which one is meant.
- If the names cannot be looked up, nothing of the text is shown.
- A sequence may only be assigned to a visible table; reading its rows is not needed.
- In the code: hide_names_p in Service/DDL/Visible.pm, _hide_names_p in Controller/DDL.pm, references in Service/DDL/Sequence.pm.

## Tried and ruled out
- Replacing the detail for certain SQLSTATEs only (considered, not built): hidden tables are also named in the message itself (check constraint of a domain, column that a child table has) and in the hint (TRUNCATE).
- Taking identifiers out of the text by pattern (considered, not built): PostgreSQL quotes them differently per language and per message, and names can contain spaces.

## Watch out
- The lookup has to run after ROLLBACK: in a failed transaction every query is refused.
- Constraints of domains and extended statistics are named without their domain or table.
- Errors outside DDL are not filtered: deleting a row that a hidden table refers to names that table.

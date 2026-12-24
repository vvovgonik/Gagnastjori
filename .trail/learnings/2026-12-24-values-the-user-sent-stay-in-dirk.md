---
title: "Values the user sent stay in error texts, and only sessions the monitor lists can be signalled"
author: Dirk
date: 2026-12-24
branch: fix/hidden-names-in-errors-and-signals
cost: { minutes: 13, tokens: 96054 }
id: l-e8c8fc0e
scope: repo
status: active
src: agent
---

## Decided
- Errors of the data grid and of maintenance hide names like those of DDL. What the request itself contains (SQL, values) stays: PostgreSQL repeats values, and leaving out a value because a hidden object has that name would tell which names exist.
- If the message names a hidden object, the detail goes too: it can hold values of that table (duplicate key while reindexing).
- Cancel and terminate answer 404 for a session the monitor does not list to the user. The monitor rights are per server, so the filter of the list decides.
- In the code: visible_error_p in Plugin/Errors.pm, hide_names_p in Service/DDL/Visible.pm, _visible_backend_p in Controller/Monitor.pm.

## Watch out
- A user who sends the name of a hidden table as a value and gets a foreign key error sees that name confirmed. Accepted: it needs the exact name, the alternative tells more.
- The VERBOSE notices of maintenance on a whole database are not filtered.

---
title: Server notices that name a hidden object are left out as a whole and counted
author: Dirk
date: 2026-12-24
branch: fix/hidden-names-in-notices
cost: { minutes: 12, tokens: 81380 }
id: l-4ac8a19c
scope: repo
status: active
src: agent
touches:
  - README.md
  - docs/berechtigungskonzept.md
  - lib/Gagnastjori/Controller/DDL.pm
  - lib/Gagnastjori/Controller/Maintenance.pm
  - lib/Gagnastjori/Controller/Monitor.pm
  - lib/Gagnastjori/Controller/TableData.pm
  - lib/Gagnastjori/Plugin/Errors.pm
  - lib/Gagnastjori/Service/DDL/Visible.pm
  - t/59-ddl-errors-online.t
  - t/59-hidden-names-online.t
---

## Decided
- A VERBOSE notice belongs to one table, index or TOAST table, so it is dropped as a whole: its figures describe the hidden table. TOAST tables count as their owner.
- Names of plain characters are looked up by word in a hash. A pattern per hidden name blocked the server for seconds with a whole database.
- In the code: hidden_notices_p and _name_finder in Service/DDL/Visible.pm, visible_notices_p in Plugin/Errors.pm.

## Watch out
- Names are looked up after the run: a hidden table dropped or renamed while maintenance runs is not recognised.
- Online tests run at the same time on one server. A test that searches an answer for hidden names must use its own database name, not a common prefix.

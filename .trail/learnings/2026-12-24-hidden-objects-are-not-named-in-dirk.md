---
title: "Hidden objects are not named in lists of dependencies, but counted"
author: Dirk
date: 2026-12-24
branch: fix/hidden-object-names
cost: { minutes: 24, tokens: 349407 }
id: l-1d0da198
scope: repo
status: active
src: agent
---

## Decided
- Dependency lists leave out the names of objects the user may not see but tell how many there are: DROP ... CASCADE drops them all the same, so a silent gap would mislead. Choices of dialogs simply leave them out.
- What belongs to a table (index, trigger, default, constraint, policy, statistics) is shown or hidden with that table. Something without a schema (a cast) is only named to administrators.
- The definition of a constraint or trigger that refers to a hidden object is left out as a whole.
- SQL written by users (view queries, defaults, running queries) is shown as it is.
- The wraparound level of the monitor counts only visible databases, as the other statistics do.
- In the code: Service/DDL/Visible.pm, helper visible_places in Gagnastjori.pm, _visible_rows in Controller/Monitor.pm; every properties_p and options_p gets $visible as required argument, so a new kind cannot forget it silently.

## Tried and ruled out
- Cutting the hidden name out of a definition text (considered, not built): names and conditions can contain any text, so a pattern could cut at the wrong place.
- pg_identify_object for the place of a dependent object (considered, not built): its names are quoted and missing for functions.

## Watch out
- Limits (LIMIT 50) must come after the filter, otherwise hidden rows push out visible ones.
- PostgreSQL's own error for a DROP without CASCADE still lists all dependent objects in its detail, in the server's language.
- In tests, ok +(grep ...), 'name' passes with an empty result (list context): use scalar(grep ...).

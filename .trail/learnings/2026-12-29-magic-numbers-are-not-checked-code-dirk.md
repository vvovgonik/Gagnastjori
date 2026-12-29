---
title: Magic numbers are not checked; code must be tidy
author: Dirk
date: 2026-12-29
branch: chore/perltidy
cost: { minutes: 18, tokens: 69348 }
id: l-265ad0a4
scope: repo
status: active
src: agent
touches:
  - ".perlcriticrc"
  - lib/Gagnastjori.pm
  - lib/Gagnastjori/Controller/DDL.pm
  - lib/Gagnastjori/Controller/Maintenance.pm
  - lib/Gagnastjori/Service/DDL/Visible.pm
  - lib/Gagnastjori/Service/ERD.pm
  - lib/Gagnastjori/Service/Terminal.pm
  - t/50-auth.t
  - t/55-permissions.t
  - t/59-hidden-names-online.t
---

## Decided
Perl::Critic does not check for magic numbers. Dirk decided this after seeing the count: about 2170 places, roughly 1710 of them in tests, and about two thirds are HTTP status codes. Tidy code is checked instead.

## Tried and ruled out
- Allowing the HTTP status codes, switching the policy off for tests and turning the remaining roughly 250 numbers in the application code into constants (proposed, not chosen).

## Watch out
- The magic number policy reports at most 10 places per file by default, so its first count (878) was far too low. The value `no_limit` had no effect here; a large number did.
- One perltidy run is not always enough: three files changed again on a second run. Repeat until nothing changes.
- perltidy can move brackets so that Perl::Critic then asks for a trailing comma it did not ask for before. Run Perl::Critic again after formatting.
- The tidy check depends on the installed perltidy version; another version may format differently.

In the code: `.perlcriticrc` (`RequireTidyCode`, `ProhibitMagicNumbers`, `maximum_violations_per_document = 9999`), `.perltidyrc`, `xt/perlcritic.t`, `xt/perlcritic-tests.t`; perltidy v20260826.

---
title: "Tests compare JSON booleans with Mojo::JSON true and false, never with 1 and 0"
author: Dirk
date: 2026-12-29
branch: development
cost: { minutes: 8, tokens: 134109 }
id: l-d8d59958
scope: repo
status: active
src: agent
---

## Decided
Tests compare booleans from JSON answers with `Mojo::JSON->true` / `Mojo::JSON->false`. Mojolicious uses Cpanel::JSON::XS only when it is installed. Without it the decoded boolean has no string overloading, so `is_deeply` and `json_is` treat it as different from 1 or 0, with the confusing message `$got = 0`, `$expected = '0'`. The application itself is not affected.

The Arch package also lists perl-cpanel-json-xs in `checkdepends`, because it builds and tests the released tag, which still has the old comparisons.

## Tried and ruled out
Plain `true` / `false` in the tests: `use v5.40` imports the ones of builtin, which are core booleans and not the objects the decoder returns.

## Watch out
Run the suite with `MOJO_NO_JSON_XS=1` too; it reproduces a machine without Cpanel::JSON::XS. The online tests (`t/*-online.t`) still compare booleans with 1 and 0 and were not converted, as they need a PostgreSQL server to check.

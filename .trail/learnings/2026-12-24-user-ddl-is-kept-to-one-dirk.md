---
title: "User DDL is kept to one statement by our own PostgreSQL lexer, because DBD::Pg cannot send DDL as a single statement"
author: Dirk
date: 2026-12-24
branch: fix/sql-statement-lexer
cost: { minutes: 10, tokens: 91917 }
id: l-c85f1476
scope: repo
status: active
src: agent
---

## Decided
- DDL text from users (expressions, view queries) is kept to one statement by our own lexer, not by the protocol. The lexer follows PostgreSQL's scan.l token by token; new checks on user SQL should use it instead of regexes.
- Every connection is set so that the server reads the text the way the lexer did: standard_conforming_strings is switched on, and DBD::Pg's backslash removal is switched off. DDL repeats this before each statement, because a statement before it can change the setting.
- In the code: sql_lexer in Service/SQLScript.pm, check_expression and check_query in Service/DDL/Util.pm, read_sql_as_checked in Service/ConnMgr.pm, t/94-ddl-statements-online.t.

## Tried and ruled out
- Sending DDL through the extended protocol, which accepts only one statement: DBD::Pg (3.21) uses PQexec / PQsendQuery for everything that is not DML and for every statement without placeholders. No attribute changes that.
- Requiring query.run for expressions that call functions: it would take defaults such as now() from users who only have DDL rights.

## Watch out
- DBD::Pg has its own, simpler parser. It removes the backslash of \?, \: and \$ where it sees no quotes, so correct SQL could reach the server changed (e'..' with a lower case e is enough to confuse it). A handle from prepare_cached keeps the rewritten text.
- Strings continue on the next line with the escape rules of the first part, a carriage return ends a line comment, and every non-ASCII character belongs to names and dollar tags.
- To check a change to the lexer, compare it with PostgreSQL: prepare random SELECT text with pg_prepare_now and look for "cannot insert multiple commands" where split_statements sees one statement.

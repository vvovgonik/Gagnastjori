---
title: Login sessions are listed in the database; a cookie without its row is worthless
author: Dirk
date: 2026-12-24
branch: fix/session-revocation
cost: { minutes: 8, tokens: 118947 }
id: l-90537302
scope: repo
status: active
src: agent
---

## Decided
- Every login gets a row in login_sessions, and a request needs that row besides the cookie. Logout deletes it. A new password, disabling and deleting a user delete all rows of the user, in the web and on the command line alike, because both use the same database.
- A missing row means signed out, so an error in the cleanup can only sign somebody out.
- An administrator who changes their own password keeps the current session.
- In the code: Model/LoginSessions.pm, change_password and set_disabled in Model/Users.pm, require_login in Controller/Auth.pm, sweep_sessions in Service/Terminal.pm.

## Tried and ruled out
- A list of revoked sessions plus a version per user (considered, not built): Mojolicious renews the cookie on every request, also on public pages, so a copied cookie would become valid again once its entry is cleaned up.

## Watch out
- set_password_hash is only for a new hash of the same password (login) and keeps the sessions. A new password needs change_password.
- Changes made by another process reach open terminals with the sweeper (10 seconds), pooled connections with the next request or their idle timeout.
- Changed groups or the administrator role on the command line still do not close terminals (#11).

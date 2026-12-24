---
title: Running terminals are checked again every 10 seconds instead of being told about changes
author: Dirk
date: 2026-12-24
branch: fix/terminal-rights-cli
cost: { minutes: 5, tokens: 31225 }
id: l-993da9a8
scope: repo
status: active
src: agent
touches:
  - lib/Gagnastjori.pm
---

## Decided
- The web process asks the database every 10 seconds whether each running terminal could still be started the same way: login session open, terminal.use on the server, same connection. If not, it ends the terminal. This covers every command line change, also ones added later, without each command having to announce it. It closes the gap for groups and the administrator role that the learning about login sessions still names (#11).
- The same check runs when the terminal starts. The permission is checked at the WebSocket handshake, but the client chooses when to send the start message, so rights could be lost in between.
- In the code: sweep_access and open_terminal in Service/Terminal.pm, permitted in _setup_terminals (lib/Gagnastjori.pm).

## Tried and ruled out
- A version number per user or a signal from the command line (considered, not built): every command would have to raise it, and rules of groups, assignments and credentials concern many users at once.

## Watch out
- A database error during the check does not end terminals; they are checked again with the next sweep.
- Queries already running in the query tool are not stopped by command line changes; only their next request is refused.
- Mojolicious commands hold their app weakly: in tests keep the second app in a variable.

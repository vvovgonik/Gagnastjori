# Gagnastjóri

Gagnastjóri – web-based PostgreSQL administration (inspired by pgAdmin4),
built with Perl and Mojolicious.

Copyright © 2026 vvovgonik Softwareentwicklung. Free software under the
GNU Affero General Public License, version 3 or later – see
[License](#license).

## Requirements

- Perl 5.40+
- PostgreSQL 14+ (target servers)
- CPAN dependencies from `cpanfile`:

```sh
cpanm --installdeps .                 # runtime + tests
cpanm --installdeps --with-develop .  # + Perl::Critic for author tests
```

- GNU gettext (`xgettext`, `msgmerge`, …) only for updating translations
- Only for the [psql terminal](#terminal-psql): `psql` on the application
  server, `IO::Pty` (in `cpanfile`) and, recommended,
  [bubblewrap](https://github.com/containers/bubblewrap) (`bwrap`)

## Configuration

Settings live in `gagnastjori.yml` (override the path with `MOJO_CONFIG`,
or add mode-specific files like `gagnastjori.production.yml`).
Secrets are never stored in the config file:

| Variable | Required | Purpose |
|---|---|---|
| `GAGNASTJORI_MASTER_KEY` | yes | Random value (≥ 32 chars) used to encrypt stored database credentials. The app refuses to start without it. |
| `GAGNASTJORI_SECRETS` | no | Comma-separated session cookie secrets, newest first. Derived from the master key if unset. |
| `GAGNASTJORI_ANTHROPIC_API_KEY` | no | Claude API key of the installation, used by the AI assistant for users without their own key. |

Generate a master key with:

```sh
export GAGNASTJORI_MASTER_KEY="$(openssl rand -base64 48)"
```

**Keep this key safe** – losing it makes stored server passwords unrecoverable.

## Application database

User accounts, server profiles (passwords AES-GCM encrypted), query
history and the saved layouts of entity-relationship diagrams are stored in SQLite at `app_db` (default `data/gagnastjori.db`,
relative to the application home). The file is created with mode `0600`
and migrations from `migrations/gagnastjori.sql` run automatically on startup.
Use `app_db: ':temp:'` for a throwaway database.

## Users & login

Create the first account on the command line (passwords: Argon2id, min. 12 characters).
As long as there is no enabled administrator, a new user becomes one:

```sh
bin/gagnastjori user add admin                         # prompts for the password
echo 'long password' | bin/gagnastjori user add alice --group Analyst --password-stdin
bin/gagnastjori user list | passwd NAME | delete NAME
```

API authentication uses an encrypted, signed session cookie (`SameSite=Strict`,
`HttpOnly`; `Secure` for requests over HTTPS with the default
`secure_cookies: auto` – behind a reverse proxy that needs its support and
`X-Forwarded-Proto`; `1` always, `0` never). HTTPS responses carry
`Strict-Transport-Security` (`hsts: 0` switches it off). `POST /api/login` and
`GET /api/me` return a `csrf_token`; every state-changing API request must send
it as `X-CSRF-Token` header. The cookie is only valid as long as its session is
listed in the application database (`login_sessions`): logout ends the session,
a new password, disabling and deleting a user end all sessions of that user
(also from the command line; an administrator who changes their own password
keeps the current one), and `session_expiration` seconds without use end it
too. After an update from a version without this list everybody has to log in
again.

After 5 failed logins per user and client address, 30 from one client address
for any user names, or 50 for one user name from any addresses, further
attempts are rejected for 15 minutes (`429` with `Retry-After`). An IPv6
client counts by its /64 network. The limit per user name does not apply to
browsers that have logged in as this user in the last 90 days (signed cookie
`gagnastjori_known`, only sent to the login), so an attack from elsewhere does
not lock users out of their own browsers. The failures are kept in
the application database, so all worker processes share them. Passwords are
checked in subprocesses, two at a time; with 50 more waiting the answer is
`503`. Behind a
reverse proxy enable its support (hypnotoad `proxy: 1`, otherwise
`MOJO_REVERSE_PROXY=1`): without it every client has the proxy's address and
failed logins of one user lock that user out for everyone – the application
logs a warning when requests carry `X-Forwarded-For` while it is off.

## Permissions

Administrators may do everything; every other user gets rights only through
the **groups** they belong to (concept: `docs/berechtigungskonzept.md`).
A group allows or denies **capabilities**:

| Capability | Allows |
|---|---|
| `app.admin` | manage server profiles, their logins and assignments (users and groups: CLI for now) |
| `tree.browse` | object tree, properties, ERD |
| `data.read`, `data.write` | read / insert, change, delete rows in the grid and in query results |
| `query.run`, `query.history` | query tool / own query history |
| `ddl.create`, `ddl.alter`, `ddl.drop`, `ddl.action` | create / change / drop objects, further operations (TRUNCATE, setval, REINDEX of an index, …) |
| `role.manage` | create, change, drop roles and their memberships |
| `maintenance.view`, `maintenance.run` | maintenance status / VACUUM, ANALYZE, REINDEX, rewrite |
| `monitor.view`, `monitor.cancel`, `monitor.terminate`, `monitor.repair` | server monitor / cancel queries / terminate connections / drop replication slots, roll back prepared transactions |
| `serverlog.view`, `serverlog.rotate` | read / rotate the server log |
| `terminal.use` | psql terminal |
| `ai.use`, `ai.sample_rows` | AI assistant / send sample rows to the AI provider |

A rule applies globally, to one server profile, one database of it, one
schema or one object – table, view, sequence, index, function or type
(`--server`, `--db`, `--schema`, `--object`; a `*` at the end of a name
matches a prefix, e.g. `tmp_*`). DDL rights can also be limited to an
object kind (`--kind index`: e.g. `ddl.drop` only for indexes). Between the
rules of all groups of a user, the most specific rule wins and deny wins
over allow at the same level; without a rule a capability is denied.

Databases, schemas and objects without `tree.browse` are **hidden**: the
object tree, ERD, AI context, maintenance lists and the choices of the DDL
dialogs leave them out, the monitor shows neither sessions nor statistics of
hidden databases nor maintenance of hidden tables, and requests on them
answer `404` (`Database not found`, `Schema not found`,
`Object not found`) – even with the capability of the request. Objects in
the request body count as well: DDL targets (columns, constraints and
triggers by their table, a created index by its table), every table of a
maintenance run (one forbidden table fails the request; a whole schema runs
on the tables the user may maintain), the new place of a renamed or moved
object, and the relations the query of a created or changed view or
materialized view reads directly: each must be visible (`404`) and its rows
readable (`data.read`, `403`), else the view is rolled back – a view on a
visible view is fine, whatever that one reads. Functions the query calls
(outside `pg_catalog` and `information_schema`) must be visible as well; their
bodies are not inspected, which is why writing one needs `query.run`, and so
does a view calling a function that runs SQL given as text (`query_to_xml`,
`ts_stat`, `crosstab`, `dblink`, …) or an expression doing so (default,
`CHECK`, `USING`, index, trigger `WHEN`). Functions an expression calls by name
must be visible too. The table a new foreign key refers to must be visible
and its rows readable (`data.read`), because the key tells which values it
holds; that also applies to the foreign keys of a copied table. The function
of a new trigger must be visible. The template of a new database must be
visible and `tree.browse` and `data.read` allowed on all of it, without a deny
rule for a schema or object inside, because the copy contains everything
(`template0` and `template1` are free to use). A new name or schema must not
give the user a permission they lack now (`403` with `gained_permission`), on the object or on anything
in a renamed database or schema or a moved extension, because rules go by names.
An existing index needs the capability on
its table as well as on its own name, and the index of a hidden table does not
exist (`404`). Properties name no hidden object either: dependency lists only
count them (`hidden: {"<list>": n}`), because `CASCADE` drops them all the
same, and a constraint or trigger that refers to one has no `definition`
(`hidden: {"definition": 1}`). An error of PostgreSQL in a DDL statement,
in the data grid or in maintenance leaves
out lines of its `detail` that name a hidden object (`hidden: {"detail": n}`),
and a general message replaces a text whose message does (`hidden: {"error": 1}`);
the query history stores the same. The table a sequence is assigned to must be visible.
SQL written by users (view queries, defaults, running queries) is shown as it is. Some capabilities cannot be
narrowed that far: `terminal.use`, `monitor.*`, `serverlog.*` and `role.manage` apply per
server, `app.admin` and `query.history` only globally; their routes below
`/db/:dbname` (psql terminal, rolling back prepared transactions, query
history) use the database only to connect and work on hidden ones too. psql
can connect to any database the PostgreSQL role may connect to (`\c`):
restrict databases for terminal users with `REVOKE CONNECT` in PostgreSQL.
Switched-off features (`terminal.enabled`, `ai.enabled`, `server_log.enabled`)
stay off for everyone, administrators included.

> **Security:** These permissions only narrow down what the PostgreSQL role
> of a server profile may do. With `query.run` or `terminal.use` a user can
> run any SQL the role allows – restrict such users with the role's grants
> in PostgreSQL (column grants, views and row-level security included).
> Users with DDL rights only write expressions and view queries, not
> statements: these are checked with PostgreSQL's lexical rules
> (`sql_lexer` in `Service::SQLScript`) and refused (`422`) unless they are
> one expression or one query. The functions they call run with the role's
> rights, so revoke `EXECUTE` in PostgreSQL where that matters.

**Columns and rows** are restricted only in PostgreSQL, with the login of
the group (see *Server profiles API*):

```sql
GRANT SELECT (id, name), UPDATE (name) ON sales.customer TO gs_readonly;  -- columns
CREATE VIEW sales.customer_public AS SELECT id, name FROM sales.customer; -- or a view
ALTER TABLE sales.customer ENABLE ROW LEVEL SECURITY;                     -- rows
CREATE POLICY own_region ON sales.customer TO gs_readonly USING (region = 'north');
```

The table data grid reads only the columns the role may read
(`has_column_privilege`), tells how many it left out, and edits only
columns with `UPDATE` (new rows: `INSERT`); rows are editable when the role
may read the primary key. Missing privileges of the role (SQLSTATE `42501`,
also violated policies) answer `403` with `"error": "Permission denied"` and
PostgreSQL's message in `detail`.

Predefined groups (ordinary groups, change them as needed):

| Group | Capabilities |
|---|---|
| Viewer | `tree.browse`, `maintenance.view`, `monitor.view` |
| Analyst | `tree.browse`, `data.read`, `query.run`, `query.history`, `ai.use` |
| Developer | Analyst + `data.write`, `ddl.*`, `maintenance.view`, `monitor.view`, `monitor.cancel` |
| DBA | everything except `app.admin` |

```sh
bin/gagnastjori group list | add NAME [--description TEXT] | delete NAME | show NAME
bin/gagnastjori group grant Support tree.browse monitor.view   # allow
bin/gagnastjori group deny Developer terminal.use              # forbid
bin/gagnastjori group revoke Support monitor.view              # remove the rule
bin/gagnastjori group grant Analyst data.read --server Prod --db shop
bin/gagnastjori group deny Analyst tree.browse --server Prod --db hr   # hide hr
bin/gagnastjori group grant Developer ddl.drop --server Prod --db shop --schema sales --object 'tmp_*'
bin/gagnastjori group deny Developer ddl.drop --kind table          # but no tables anywhere
bin/gagnastjori group join Support alice bob | leave Support bob
bin/gagnastjori user groups alice Analyst Viewer               # replace the groups of a user
bin/gagnastjori user admin alice on|off
bin/gagnastjori user disable alice | enable alice
bin/gagnastjori user can alice terminal.use                    # yes / no
bin/gagnastjori user can alice data.read --server Prod --db shop
```

New users without `--group` join `permissions.default_group` (configuration;
none by default). The last enabled administrator can neither lose that role
nor be disabled or deleted. Disabled users cannot log in (`403`), their
running sessions end. On the update to this version
all existing users become administrators, so nothing changes until you
assign groups.

A request without the capability is answered with `403`
(`{"error": "Permission denied", "permission": "maintenance.run", ...}`).
`GET /api/me` returns `version`, `is_admin` and `permissions` (the capabilities the
user has anywhere), which the user interface uses to hide what cannot be
used; per profile it loads `GET /api/connections/:id/permissions` (see
below).

### Administration in the browser

Administrators open **Administration** in the top bar:

- **Users** – create (password, administrator, groups), change password,
  administrator role, disable/enable, groups, delete. The last enabled
  administrator keeps the role; nobody deletes their own account.
- **Groups** – create, rename, delete, and the **permission editor**: one
  row per rule (permission, allow/deny, server, database, schema, object,
  object kind). Fields a permission cannot be narrowed to are disabled;
  database, schema and object names are suggested from the server's catalog
  (free text and `*` at the end allowed).
- **Servers** – profiles, their PostgreSQL logins and the group
  assignments (login, priority). A warning names users who are in several
  assigned groups with the same priority (the group with the lower id wins).
- **Audit log** – denied requests, privileged actions (psql terminal
  started, backend terminated, replication slot dropped, prepared
  transaction rolled back, `DROP`/`TRUNCATE`, maintenance runs) and
  administrative changes; filter by kind, user, period and text.

Changes of groups, rights, the administrator role or the disabled flag end
the database connections and psql terminals of the users concerned.

| Method | Path (all `app.admin`) | |
|---|---|---|
| `GET`/`POST` | `/api/admin/users` | list (with groups) / create `{username, password, is_admin?, group_ids?}` |
| `PUT`/`DELETE` | `/api/admin/users/:id` | change `{password?, is_admin?, disabled?}` / delete |
| `PUT` | `/api/admin/users/:id/groups` | replace the groups: `[group ids]` |
| `GET`/`POST` | `/api/admin/groups` | list (with member count) / create `{name, description?}` |
| `PUT`/`DELETE` | `/api/admin/groups/:id` | change / delete (with its rules and server assignments) |
| `GET`/`PUT` | `/api/admin/groups/:id/permissions` | rules, members, capabilities with their narrowest scope, object kinds / replace the rules `[{capability, effect, server_id?, dbname?, schema?, object?, kind?}]` (errors per rule in `fields` by index) |
| `GET` | `/api/admin/audit` | `?category=denied\|privileged\|admin&user_id=&action=&capability=&from=&to=&search=&limit=&offset=` → `{entries, has_more}`, newest first |

Everything is recorded in the `audit_log` table, also the changes made with
the `user`, `group` and `server` commands; SQL texts and passwords never.

## Target server connections

Server profiles belong to the installation: administrators create them and
assign them to groups. A profile has one or more **credentials**
(PostgreSQL logins, passwords AES-GCM encrypted); each assignment names the
credential the group's members connect with, so analysts can use a read-only
role and DBAs an owner role of the same server. For members of several
groups the assignment with the highest priority wins (then the lower group
id). Administrators can use every profile, with the default credential
unless one of their groups is assigned another one. Users never see logins
or passwords.

```sh
bin/gagnastjori server add Prod --host db.example.org --login gs_dba --ssl-mode require   # prompts for the password
bin/gagnastjori server credential add Prod readonly --login gs_readonly
bin/gagnastjori server assign Prod Analyst --credential readonly
bin/gagnastjori server assign Prod DBA --priority 10       # default credential
bin/gagnastjori server list | show Prod | edit Prod --port 6432 | delete Prod
bin/gagnastjori server credential passwd|default|delete Prod readonly
bin/gagnastjori server unassign Prod Analyst
```

> **Security:** Restrict what a group may do with the grants of its
> PostgreSQL role, e.g. a NOLOGIN role per group holding the grants and a
> LOGIN role for Gagnastjori in it. Useful predefined roles: `pg_monitor`
> (server monitor), `pg_maintain` (PostgreSQL 17: VACUUM, ANALYZE, REINDEX
> without ownership), `pg_read_server_files` (server log). Column grants,
> views and row-level security restrict columns and rows.

On the update to this version the former personal profiles become ordinary
profiles (a duplicate name gets its owner appended, e.g. `Prod (alice)`), their
login the credential `default`. As all users were administrators before, they
keep using them; assign the profiles to groups before taking that role away.

Connections to managed PostgreSQL servers are pooled per login session,
server profile, credential and database (`Gagnastjori::Service::ConnMgr`) and appear as
`application_name = 'Gagnastjori'` in `pg_stat_activity`. The credential is
looked up on every request, so changed assignments apply at once. Pools are
closed on logout, when a profile, its credentials or assignments change in
the user interface or API, and after `idle_timeout`. Changes made with the
`server`, `user` and `group` commands apply to the next request; a query that
is already running finishes. Running psql terminals are checked every 10
seconds and end if the user lost `terminal.use` or the profile, or if its
host, port, SSL mode, login or password changed.

For safety, profiles never inherit credentials from the app process:
`~/.pgpass`, `PGPASSWORD` & co. are ignored and Unix socket hosts are rejected
unless `connections.allow_pgpass` / `connections.allow_unix_sockets` are set.

## Running

```sh
morbo bin/gagnastjori                         # development server, http://localhost:3000
bin/gagnastjori prefork -m production         # production
bin/gagnastjori get /api/health               # quick check: {"status":"ok"}
```

Use one of Mojolicious' own servers (`morbo`, `daemon`, `prefork`,
`hypnotoad`). Running as a PSGI app (`plackup`, Starman, ...) is **not
supported**: PSGI servers take the response as soon as a route returns, so all
non-blocking routes (connection test, object tree, query tool, table data,
monitoring) answer an empty `404`. The app logs a warning at startup when
`PLACK_ENV` is set. For production see [Deployment](#deployment-hypnotoad-systemd-nginx).

## Deployment (hypnotoad, systemd, nginx)

A typical production setup: hypnotoad listens on localhost, nginx
terminates TLS in front of it, systemd starts it at boot. The paths below
assume the application in `/opt/gagnastjori`, run by the system user
`gagnastjori`; adjust them as needed. On Arch Linux the
[AUR package](#arch-linux-aur) sets up hypnotoad and systemd for you.

**One worker.** The database connections of a login session and the
registry of running queries live in the memory of a worker process
(`Service::ConnMgr`). With several workers, requests of the same session
land in different processes: each opens its own connections and
*Cancel query* may reach a worker that does not run the query ("No running
query"). One worker serves many users, since all queries run non-blocking –
only establishing a new connection blocks briefly (`connections.connect_timeout`).

### hypnotoad

In `gagnastjori.yml`:

```yaml
# the session cookie only travels over HTTPS (also on a plain HTTP request)
secure_cookies: 1
hypnotoad:
  listen:
    - http://127.0.0.1:8080
  workers: 1
  # trust X-Forwarded-For and X-Forwarded-Proto from nginx
  proxy: 1
  pid_file: /run/gagnastjori/hypnotoad.pid
```

Mojolicious reads the file with a YAML subset (`CPAN::Meta::YAML`): write
lists in block form (`- item` per line, not `[a, b]`, which becomes a plain
string) and comments on their own lines (`key: value  # note: text` stops
the application from starting).

```sh
hypnotoad bin/gagnastjori          # start; run again for a zero-downtime update
hypnotoad -s bin/gagnastjori       # stop
hypnotoad -f bin/gagnastjori       # stay in the foreground (debugging)
```

hypnotoad runs in `production` mode. `bin/gagnastjori prefork -m production
-w 1 -l http://127.0.0.1:8080` is an alternative without background
operation and hot deployment.

### systemd

`/etc/gagnastjori/env` (owner `root`, mode `0600`) holds the secrets:

```sh
GAGNASTJORI_MASTER_KEY=...         # openssl rand -base64 48 – keep it, it decrypts the stored passwords
# GAGNASTJORI_SECRETS=new,old      # optional: rotate session cookie secrets
```

`/etc/systemd/system/gagnastjori.service`:

```ini
[Unit]
Description=Gagnastjori PostgreSQL administration
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=gagnastjori
Group=gagnastjori
WorkingDirectory=/opt/gagnastjori
EnvironmentFile=/etc/gagnastjori/env
Environment=MOJO_CONFIG=/opt/gagnastjori/gagnastjori.yml
RuntimeDirectory=gagnastjori
PIDFile=/run/gagnastjori/hypnotoad.pid
ExecStart=/usr/bin/hypnotoad /opt/gagnastjori/bin/gagnastjori
ExecReload=/usr/bin/hypnotoad /opt/gagnastjori/bin/gagnastjori
KillMode=process
Restart=on-failure

# Hardening: only the application database may be written
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=/opt/gagnastjori/data

[Install]
WantedBy=multi-user.target
```

```sh
systemctl daemon-reload
systemctl enable --now gagnastjori
systemctl reload gagnastjori       # after an update: hot deployment
journalctl -u gagnastjori          # the log goes to stderr, i.e. the journal
```

The path of `hypnotoad` depends on how Mojolicious was installed – check
with `command -v hypnotoad` (e.g. `/usr/bin/vendor_perl/hypnotoad` on Arch
Linux, `/usr/local/bin/hypnotoad` with `cpanm`). `KillMode=process` lets
hypnotoad's manager stop its workers itself
(`systemctl stop` sends it `SIGTERM`), and `systemctl reload` replaces them
without dropping requests. Keep `RuntimeDirectory` and `pid_file` in sync.
With `allow_pgpass: 1` the application user needs its home directory –
drop `ProtectHome` then. For the [psql terminal](#terminal-psql), keep
`PrivateTmp=yes` (systemd deletes passfiles a killed worker leaves behind
when the service stops) and `terminal.history_dir` below `ReadWritePaths`; `NoNewPrivileges` does not
hinder bubblewrap as long as it uses unprivileged user namespaces (not the
setuid variant).

Application users are created with the same configuration, database and
master key as the service, e.g.:

```sh
systemd-run --pty --uid=gagnastjori --gid=gagnastjori \
  -p EnvironmentFile=/etc/gagnastjori/env \
  -p Environment=MOJO_CONFIG=/opt/gagnastjori/gagnastjori.yml \
  -p WorkingDirectory=/opt/gagnastjori \
  /opt/gagnastjori/bin/gagnastjori user add admin
```

### nginx

`/etc/nginx/sites-available/gagnastjori`:

```nginx
# Connection header for WebSocket upgrades (psql terminal)
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    listen 80;
    listen [::]:80;
    server_name gagnastjori.example.org;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name gagnastjori.example.org;

    ssl_certificate     /etc/letsencrypt/live/gagnastjori.example.org/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/gagnastjori.example.org/privkey.pem;

    # Scripts for the query tool may be up to 1,000,000 characters
    client_max_body_size 8m;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        # WebSockets of the psql terminal
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        # Long-running queries: at least the statement timeout of the query tool
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }
}
```

The application sets its own security headers (Content-Security-Policy,
X-Frame-Options, …); nginx does not need to add them. Serve it on its own
host name rather than below a path: the frontend uses absolute URLs
(`/api/…`, `/js/…`). `proxy: 1` in the hypnotoad section makes the
application take the client address and scheme from the `X-Forwarded-*`
headers (otherwise every request seems to come from nginx); only enable it
when hypnotoad is reachable through the proxy alone, as with `listen` on
`127.0.0.1`.

### Arch Linux (AUR)

The AUR package `gagnastjori` installs the application with the setup
described above. Some Perl dependencies (`perl-mojolicious`, `perl-mojo-pg`,
`perl-mojo-sqlite`, `perl-crypt-argon2`) come from the AUR as well, which an
AUR helper installs automatically:

```sh
yay -S gagnastjori                    # or paru, ...
```

The PKGBUILD lives in `packaging/archlinux/gagnastjori/`. To build without a
helper, build and install the AUR dependencies first, then run `makepkg -si`
in that directory.

| Path | Purpose |
|---|---|
| `/usr/share/gagnastjori` | application (`bin`, `lib`, `public`, `templates`, `migrations`, `po`) |
| `/etc/gagnastjori/gagnastjori.yml` | configuration (kept on updates); `hypnotoad` section on, listening on `http://127.0.0.1:8080` |
| `/etc/gagnastjori/env` | secrets (root, `0600`); `GAGNASTJORI_MASTER_KEY` is generated on the first installation |
| `/var/lib/gagnastjori` | application database, home of the system user `gagnastjori` |
| `/usr/lib/systemd/system/gagnastjori.service` | hypnotoad as daemon, hardened as in [systemd](#systemd) |
| `/usr/bin/gagnastjori` | command line; as root it uses the service's configuration, master key and database and runs as `gagnastjori` |

**Back up `/etc/gagnastjori/env`** – without the master key the stored
server passwords cannot be decrypted. Removing the package keeps it and
`/var/lib/gagnastjori`.

```sh
sudo gagnastjori user add admin              # first account (administrator)
sudo systemctl enable --now gagnastjori
sudo systemctl reload gagnastjori            # after a package update: hot deployment
journalctl -u gagnastjori
```

Put nginx (see [above](#nginx)) in front and set `secure_cookies: 1` in
`/etc/gagnastjori/gagnastjori.yml`. For the [psql terminal](#terminal-psql)
install `postgresql-libs` (psql) and `bubblewrap`, then set
`terminal.enabled: 1` (`history_dir` below `/var/lib/gagnastjori`). The unit
leaves out the hardening options that mask parts of `/proc`
(`ProtectKernelTunables`, `ProtectKernelLogs`, `ProtectProc`): bubblewrap
mounts a fresh `/proc`, which the kernel refuses below a masked one.

## Server profiles API

| Method | Path | |
|---|---|---|
Every user lists and reads the profiles they may use (`id`, `name`, `host`,
`port`, `maintenance_db`, `ssl_mode` – no logins, no passwords); other
profiles answer `404`:

| Method | Path | |
|---|---|---|
| `GET` | `/api/connections` | profiles assigned to the user's groups (administrators: all) |
| `GET` | `/api/connections/:id` | one of them |
| `GET` | `/api/connections/:id/permissions` | effective capabilities: `server` (on the server itself) and `databases` (`{name: [...]}`, within each visible database), capped by the configuration |

Administrators (`app.admin`) manage the profiles; responses contain the
login of the default credential (`username`, `has_password`), all
`credentials` (`id`, `name`, `username`, `has_password`, `is_default`) and
the `access` list (`group_id`, `group`, `credential_id`, `credential`,
`priority`). Passwords are never returned.

| Method | Path | |
|---|---|---|
| `GET`/`POST` | `/api/admin/servers` | list / create (`name`, `host`, `port`, `maintenance_db`, `ssl_mode`, `username`, `password`; the login becomes the credential `default`) |
| `GET`/`PUT`/`DELETE` | `/api/admin/servers/:id` | read / update (`username`, `password` change the default credential; absent `password` keeps it, `null` removes it; `credential_passwords`: `{id: password}` changes those of the others) / delete |
| `POST` | `/api/admin/servers/test` | `SELECT version()` with the given parameters; with `id` the stored profile, with `credential_id` (default: the default credential) its stored login is the base, without the stored password if `host`, `port` or `ssl_mode` differ |
| `POST` | `/api/admin/servers/:id/credentials` | add a login (`name`, `username`, `password`, `is_default`) |
| `PUT`/`DELETE` | `/api/admin/servers/:id/credentials/:cred_id` | change (`is_default: true` makes it the default) / delete with its assignments |
| `PUT` | `/api/admin/servers/:id/access` | replace the assignments: `[{"group_id", "credential_id", "priority"}]` |

New profiles use `ssl_mode` `require` unless another one is given: the
connection is encrypted or fails. For a server without TLS choose `prefer` or
`disable`; `verify-full` also checks the certificate. Existing profiles keep
their mode.

A stored password is only sent to the server it was entered for: an update
that changes `host`, `port` or `ssl_mode` needs every stored password of the
profile again (`password`, `credential_passwords`; `null` removes one), else
it answers `422` and changes nothing. `gagnastjori server edit` keeps the
passwords, as whoever runs it can read the master key anyway.

Validation errors answer `422` with per-field messages in `fields`. Every
change closes the profile's connections and terminals of all users and is
recorded in the audit log.

## Object tree API

Lazy-loading endpoints, each returning `[{id, label, type, has_children, metadata}]`
(catalog queries for PostgreSQL 14+, run non-blocking on the session's pool):

| Path below `/api/connections/:id` | Children |
|---|---|
| `/databases` | databases (`pg_database`, no templates; only those visible to the user) |
| `/tree/roles` | roles (`pg_roles` without the predefined `pg_*` roles): type `login_role` or `group_role` (no `LOGIN`), superuser, memberships, connection limit, password expiry, whether it is the role of this connection |
| `/db/:dbname/schemas` | schemas (`information_schema.schemata`, without `pg_toast` / temp schemas) |
| `/db/:dbname/extensions` | installed extensions (`pg_extension`, version, schema, default version) |
| `/db/:dbname/schemas/:schema/functions` | functions, procedures, aggregates and window functions (`pg_proc`, identity arguments, result, language; members of extensions left out) |
| `/db/:dbname/schemas/:schema/types` | enum, composite and range types (type `type`) and domains (type `domain`) from `pg_type`, with enum values, attribute count, subtype / base type; array types, table row types, multiranges and members of extensions left out |
| `/db/:dbname/schemas/:schema/relations` | tables, partitioned tables, views, materialized views, sequences (with `reltuples`, `pg_total_relation_size`) |
| `/db/:dbname/tables/:schema/:table/columns` | columns (`information_schema.columns` + `format_type`, PK flag) |
| `/db/:dbname/tables/:schema/:table/indexes` | indexes (`pg_indexes`) |
| `/db/:dbname/tables/:schema/:table/constraints` | constraints (`pg_constraint`) |
| `/db/:dbname/tables/:schema/:table/triggers` | triggers (`pg_trigger` without internal ones, `pg_get_triggerdef`, state) |
| `/db/:dbname/tables/:schema/:table/partitions` | partitions of a partitioned table |

Names are URL-encoded path segments; names containing `/` are not supported.

## Query tool API

`POST /api/connections/:id/db/:dbname/query` with `{"sql": "..."}` runs a script
(statements split client-independently, respecting comments, quotes, `$$` and
`BEGIN ATOMIC`) non-blocking on the session's connection and returns the result
of the last statement:

```json
{ "columns": [{"name": "id", "type": "int4"}], "rows": [[1]], "row_count": 1,
  "truncated": false, "command": "SELECT 1", "rows_affected": null,
  "statement_count": 1, "duration_ms": 2.1, "notices": [], "edit": null }
```

- Row-returning queries (`SELECT`, `WITH`, `VALUES`, `TABLE`) are read through a
  cursor and limited to `row_limit` (default 1000) rows → `truncated: true`.
- Errors answer `422` with `error`, `detail`, `hint`, `sqlstate`, `position`
  (1-based character in the submitted script) and `statement` (for scripts).
- Connections are shared by a session's requests: a transaction the script
  leaves open is rolled back (see `notices`). Use `BEGIN; …; COMMIT;` in one run.
- Optional `query.statement_timeout_ms` in the config.
- `GET /api/connections/:id/db/:dbname/history` lists the user's executed scripts.
- Optional `ai_prompt` (text, at most 10 000 characters): the question to the
  AI assistant the SQL was generated from; stored with the history entry and
  returned as `ai_prompt` by the history (the query tool sends it when the
  executed SQL still contains the generated SQL it inserted).
- Passwords are masked before a script is stored in the history and in
  error answers (`redact_passwords` in `Service::SQLScript`, using the same
  tokenizer): every literal after `PASSWORD` (also `PASSWORD =`, `E'…'`,
  `U&'…'`, `$$…$$`, comments in between) becomes `'***'`, as do `password=…`
  in connection strings and `user:password@` in URIs inside literals.
  `CREATE/ALTER ROLE|USER|GROUP` with a plain password adds a notice (the
  server log may still see it – the role dialog sends a SCRAM hash), and
  such a statement with `PASSWORD '***'` (copied from the history) is
  refused with `422` `Masked password`. Result rows are not masked.
- `edit` is `{schema, table, pk_columns, columns}` when the result rows come
  unchanged from one table with a primary key: every result column is a plain
  column of that table under its own name and all primary key columns are
  included. Decided from `EXPLAIN (VERBOSE, FORMAT JSON)` of the last statement
  (no joins, aggregates, subplans, set operations or locking clauses). The query
  tool then edits and deletes rows through the table data API.

## Table data API

`GET /api/connections/:id/db/:dbname/tables/:schema/:table/data?limit=100&offset=0&sort_col=name&sort_dir=asc&count=estimate`

- `limit` 1–1000 (default 100), `offset` ≥ 0 – bound parameters
- `sort_col` must match an existing column exactly (else `400`), `sort_dir` `asc`/`desc`;
  identifiers are quoted with `quote_identifier`; the primary key orders pages
  (and breaks ties) so pages never overlap
- `total` is estimated from `reltuples` (summed over partitions) unless
  `count=exact`; `null` if unknown (views, never analyzed)
- the response lists `columns` (type, NOT NULL, PK, `has_default` incl. identity,
  `can_insert` / `can_update` of the role), `pk_columns`, `editable` (table
  with primary key the role may read) and `hidden_columns` (columns left out:
  the role may not read them)

`POST` on the same path with `{"values": {"name": "new"}}` inserts one row:

- same conditions as `PATCH`; only existing, non-generated columns
- columns left out get their default; `{"values": {}}` inserts `DEFAULT VALUES`
- answers `201` with the stored row (`{"row": [...]}`: defaults, identity and
  generated columns filled in); constraint violations answer `422` with SQLSTATE

`PATCH` on the same path with `{"pk": {"id": 5}, "changes": {"name": "new"}}` updates
exactly one row:

- only tables (incl. partitioned) with a primary key; the complete key is required
- only existing, non-generated columns; identifiers quoted, values bound
  (`UPDATE … SET "col" = $1 WHERE "pk" = $2 RETURNING …`), PostgreSQL infers types
- runs in a transaction; anything but exactly one affected row is rolled back
  (`409` if the row is gone); constraint violations answer `422` with SQLSTATE
- returns the stored row (`{"row": [...]}`), e.g. with recomputed generated columns

`DELETE` on the same path with `{"pks": [{"id": 5}, {"id": 7}]}` deletes rows:

- same conditions as `PATCH`; complete keys, at most 1000 rows per request
- one transaction; if not every row exists, nothing is deleted (`409`);
  foreign key violations answer `422` with SQLSTATE `23503`
- returns `{"deleted": N}`

## DDL API (create, change, drop objects)

`/api/connections/:id/db/:dbname/ddl/:kind` for objects in a database (`schema`, `table`,
`column`, `constraint`, `index`, `view`, `matview`, `sequence`, `extension`, `function`, `trigger`,
`type`, `domain`)
and `/api/connections/:id/ddl/:kind` for objects of the server (`database`, `role`; run on
the maintenance database – databases statement by statement, `CREATE/DROP DATABASE`
cannot run in a transaction).

- `POST` `{"values": {...}}` creates, `PATCH` `{"target": {...}, "changes": {...}}`
  changes, `DELETE` `{"target": {...}, "cascade": false}` drops; with
  `"preview": true` only the statements are returned (`{"sql": [...], "executed": false}`)
- `POST` `{"values": [{...}, ...]}` creates up to 100 objects of a kind that
  runs in a transaction, all in one (all or none; e.g. the suggested foreign
  keys of the ERD); field errors are named `<index>.<field>`
- `GET ...?name=...` returns properties for the dialogs (schemas: owner,
  comment, contained objects by kind); `GET .../options` choices for the
  dialogs (databases: templates, encodings, locales, tablespaces; query
  parameters are passed on, e.g. sequences `?schema=` for `OWNED BY` columns)
- statements are built by `Gagnastjori::Service::DDL::<Kind>`: identifiers via
  `quote_identifier`, literals (comments) via `quote` (DDL takes no bind
  parameters), options from whitelists; system schemas (`pg_*`,
  `information_schema`) are refused
- several statements run in one transaction (if the kind allows it); errors
  answer with SQLSTATE, `detail`, `hint` and the statements (`sql`), invalid
  input `422` with `fields`
- executed DDL is logged and stored in the query history
- `GET /api/connections/:id/roles` (or `.../db/:dbname/roles`) lists roles (owner choices)
- a failing statement is named in `statement` (1-based)
- further operations: `POST .../ddl/:kind/action/:operation` with
  `{"target": {...}, "options": {...}}` (tables: `truncate`, `copy`, constraints:
  `validate`, indexes: `reindex`, materialized views: `refresh`, sequences:
  `restart`, `setval`, roles: `grant`, `revoke`, `add_member`,
  `remove_member`, `reassign_owned`)

Schemas:
`{"values": {"name": "sales", "owner": "app", "comment": "…"}}`,
changes `name` (rename), `owner`, `comment` (`null` removes it).

Databases: `values` `name`, `owner`, `template`, `encoding` (whitelist),
`locale_provider` (`libc`/`icu`, PG 15+), `lc_collate`, `lc_ctype`, `icu_locale`,
`tablespace`, `connection_limit`, `comment`; changes `name`, `owner`,
`connection_limit` (`null` = unlimited), `allow_connections`, `is_template`,
`tablespace`, `comment`; drop with `"force": true` for `WITH (FORCE)`.
Renaming, moving and dropping first close the user's own pooled connections
to the database; the maintenance database itself cannot be renamed, moved or
dropped.

Tables (target `{"schema", "name"}`): `values` `schema`, `name`, `owner`,
`comment`, `unlogged`, `tablespace`, `partition` (`{"method": "range|list|hash",
"columns": [...]}`) and `columns` (`name`, `type`, `length`, `not_null`, `default`,
`identity` `always|by_default`, `primary_key`, `comment`); types are free text and
resolved with `to_regtype`/`format_type` before anything is built, defaults are
single expressions (no `;`, comments or commas outside of quotes and brackets); changes `name`, `schema` (move), `owner`,
`comment`; drop with `cascade`, several tables in one `DROP TABLE` with target
`{"tables": [{"schema", "name"}, ...]}` (foreign keys between them need no
CASCADE); `truncate` with `restart_identity`, `cascade`; `copy` with `schema`
(default: the source's), `name`, `foreign_keys`, `data` creates
`CREATE TABLE … (LIKE … INCLUDING ALL)` (defaults, identity and generated
columns, constraints, indexes, comments) plus the partition key and table
comment, own sequences for `serial` columns, optionally the foreign keys (a
self reference points to the copy) and the rows (`INSERT … OVERRIDING SYSTEM
VALUE` without generated columns, sequences set after them) – in one
transaction. Besides `ddl.action` on the source a copy needs `ddl.create` for
the new table and, with `data`, `data.read` on the source. Properties list
dependent views and referencing foreign keys.

Autovacuum per table: changes `autovacuum` `{"name" | "toast.name": value |
null}` build `ALTER TABLE … SET (…)` and `RESET (…)` (`null` or `""` resets)
for the storage parameters `autovacuum_enabled`,
`autovacuum_vacuum_threshold`/`_scale_factor`, `autovacuum_vacuum_max_threshold`
(PostgreSQL 18+), `autovacuum_vacuum_insert_threshold`/`_scale_factor`,
`autovacuum_analyze_threshold`/`_scale_factor` (no TOAST variant),
`autovacuum_vacuum_cost_delay`/`_cost_limit`,
`autovacuum_(multixact_)freeze_min_age`/`_max_age`/`_table_age`
(`Service::DDL::Autovacuum`). Names come from that whitelist (filtered by
server version), values are checked against the range of the storage
parameter narrowed by `pg_settings.min_val`/`max_val`. `…/ddl/table/options`
lists them (`autovacuum`: `name`, `type`, `min`, `max`, `toast`, `setting`,
`global`, `unit`, `source`), the properties carry the stored ones
(`autovacuum`, `has_toast`). The table dialog shows them in the section
**Autovacuum** with the global value as placeholder (not for partitioned
tables, which take no storage parameters).

Columns (target `{"schema", "table", "name"}`): add with `type`, `length`,
`not_null`, `default`, `identity`, `comment`; changes `type` (+ `using`
expression), `not_null`, `default` (`null` drops it), `comment`, `name`,
`statistics` (`SET STATISTICS`, -1 = `default_statistics_target`, 0 = none,
up to 10000), `n_distinct`/`n_distinct_inherited` (`SET (…)`, a count or
−1..0 as share of the rows; `null` resets); the properties carry them. The
column dialog notes that they apply from the next ANALYZE and opens
ANALYZE for the column (**Analyze now …**).
Constraints (same target): `type` `primary_key|unique|foreign_key|check` with
`columns` or `expression`, `ref_schema`/`ref_table`/`ref_columns`,
`on_delete`/`on_update` (`no_action`, `restrict`, `cascade`, `set_null`,
`set_default`), `deferrable`, `initially_deferred`, `not_valid`; rename,
comment, `validate`, drop. Indexes (target `{"schema", "name"}`): `table`,
`keys` (`{"column"}` or `{"expression"}` with `order`, `nulls`), `unique`,
`method`, `include`, `where`, `tablespace`, `concurrently`; rename, tablespace,
comment, `reindex`, drop (`concurrently` or `cascade`). Statements with
`CONCURRENTLY` run without a transaction. The properties carry `is_valid`
and `is_leftover` (an invalid `…_ccnew`/`…_ccold` index left by a failed
`REINDEX … CONCURRENTLY`); the tree marks such indexes and offers to rebuild
an invalid index (`REINDEX INDEX CONCURRENTLY`) or to delete it or the
leftover.

Views and materialized views (target `{"schema", "name"}`): `definition` is one
query (`SELECT`/`WITH`/`VALUES`/`TABLE`, checked with the script splitter);
the relations it reads must be visible and readable for the user (see
[Permissions](#permissions)), checked in the same transaction. Views:
options `security_barrier`, `security_invoker` (PG 15+), `check_option`
(`local`/`cascaded`); a new definition uses `CREATE OR REPLACE VIEW` and keeps
the current options. Materialized views: `tablespace`, `with_data`; they are
created `WITH NO DATA`, checked and then filled with `REFRESH`, so the query
does not run on relations the user may not read; a new
definition drops and recreates the view in one transaction and restores owner,
comment, tablespace and indexes (not privileges); `refresh` with
`concurrently` or `with_data: false`. Both: rename, move, owner, comment, drop.

Sequences (target `{"schema", "name"}`): `data_type` (`smallint`/`integer`/`bigint`),
`increment`, `minvalue`, `maxvalue`, `start`, `cache`, `cycle`, `owned_by`
(`{"table", "column"}` in the schema of the sequence, `null` = `OWNED BY NONE`),
`owner`, `comment`; numbers are 64-bit and travel as strings. Changes use one
`ALTER SEQUENCE` (`minvalue`/`maxvalue` `null` = limit of the type), plus
`name`, `schema`, `owner`, `comment`. `restart` with optional `value`
(`RESTART [WITH]`), `setval` with `value` and `is_called` (default `true`).
Properties include `last_value` and whether it is an identity sequence (owned
by its column: dropping it fails, drop the identity instead).

Functions and procedures (target `{"schema", "name", "arguments"}`, arguments as
returned by `pg_get_function_identity_arguments` – overloads share a name):
create and replace from `definition`, exactly one `CREATE [OR REPLACE]
FUNCTION|PROCEDURE` statement (dollar quoting and `BEGIN ATOMIC` bodies are
understood). The body is arbitrary SQL
that runs with the rights of the role, so creating or replacing a routine
(`definition`) also needs `query.run` on the database; other changes do not. The target is looked up in `pg_proc` with bind parameters;
statements use the signature read from the catalog. Changes `definition`,
`name`, `schema`, `owner`, `comment`; functions also `volatility`, `strict`,
`security_definer`, `leakproof`, `parallel`, `cost`, procedures
`security_definer`; aggregates only name, schema, owner and comment. Properties
include `pg_get_functiondef`, result, language, overloads, extension and the
objects using it (views, triggers, defaults); drop with `cascade`.

Triggers (target `{"schema", "table", "name"}`, tables and views): `values`
`timing` (`before`/`after`/`instead_of`), `events` (`insert`, `update`,
`delete`, `truncate`), `update_columns` (`UPDATE OF`), `level` (`row`/`statement`),
`when` (expression), `function` (`{"schema", "name"}`, checked to return
`trigger` without arguments), `arguments` (strings, written as literals),
`comment`; INSTEAD OF only per row and without WHEN, TRUNCATE only per
statement. Changes `name`, `comment`; actions `enable` (`mode` `origin`,
`replica`, `always`) and `disable` (tables only); drop. Properties include
`pg_get_triggerdef`, timing, events, columns and state.

Types (target `{"schema", "name"}`, looked up in `pg_type` – other kinds,
array and table row types answer `404`): `values` `kind` `enum` (`values`:
labels in sort order), `composite` (`attributes`: `{"name", "type",
"length"}`) or `range` (`subtype`), `owner`, `comment`; attribute types and
subtypes are resolved with `to_regtype` like column types. Changes `name`,
`schema`, `owner`, `comment`. Actions for enums `add_value` (`value`,
`before` or `after`) and `rename_value` (`value`, `new_value`), for
composites `add_attribute` (`name`, `type`, `length`), `drop_attribute`
(`name`) and `rename_attribute` (`name`, `new_name`), each with `cascade`
for typed tables. Domains (same target): `values` `type`, `length`,
`default`, `not_null`, `constraints` (`[{"name", "check"}]`, `VALUE` in the
expression), `owner`, `comment`; changes `default` (`null` drops it),
`not_null`, `name`, `schema`, `owner`, `comment`; actions `add_constraint`
(`name`, `check`, `not_valid`), `validate_constraint`, `rename_constraint`
(`new_name`), `drop_constraint` (`cascade`). Properties of both include the
values, attributes, range details or base type and CHECK constraints, the
columns using the type or its array type and other dependent objects
(functions, views, domains); drop with `cascade` drops those columns too.

Roles (server level, target `{"name"}`): `values` `name`, `password`, the
attributes `login`, `superuser`, `createdb`, `createrole`, `inherit`,
`replication`, `bypassrls` (booleans), `connection_limit`, `valid_until`
(`YYYY-MM-DD[ HH:MM[:SS]][zone]` or `infinity`), `member_of` (names or
`{"name", "admin_option"}`), `comment`; changes the same (`password: null`
removes it, `connection_limit`/`valid_until: null` lift the limits) plus
`name`. Actions `grant` (`role`, `admin_option`) and `revoke` (`role`,
`admin_option_only`) for the groups of the role, `add_member` (`member`,
`admin_option`) and `remove_member` (`member`) for its members,
`reassign_owned` (`new_owner`); drop with `drop_owned` runs `DROP OWNED BY`
first. `REASSIGN OWNED`/`DROP OWNED` only affect the maintenance database
and shared objects. Properties list memberships, members, open connections
and per database the owned objects and privileges (`pg_shdepend`). The role
of this connection cannot be dropped or renamed and keeps `SUPERUSER` and
`LOGIN`.

Passwords are never stored or shown in plain text: ASCII passwords reach
PostgreSQL only as SCRAM-SHA-256 verifier computed by Gagnastjori (so not
even `log_statement` sees them), a verifier sent by the client is passed on
as is, other passwords are sent as literal (PostgreSQL applies SASLprep).
Every statement in answers, previews, error responses, the log and the
query history shows `PASSWORD '***'` (the same masking as for the query
tool, see above).

Extensions (target `{"name"}`): `values` `name`, `schema`, `version`, `cascade`
(install required extensions), `comment`; changes `version` (`ALTER EXTENSION
... UPDATE [TO]`, `null` = default version), `schema` (relocatable extensions
only), `comment` – extensions cannot be renamed. Properties list update
versions (`pg_extension_update_paths`), `requires`, `required_by` and the
objects outside the extension that depend on it (described in the server's
language); `options` the available extensions (versions, `trusted`,
`requires`) and whether the user is superuser or has `CREATE` on the
database. An extension belongs to the whole database: installing, changing and
removing one needs `ddl.create`, `ddl.alter` or `ddl.drop` on the database (or
wider; `--kind extension` is possible), a right on a schema or object is not
enough. A `schema` it is put into must be visible and allowed as well.

## Monitoring API

- `GET /api/connections/:id/stats` – `server` (version, connections / `max_connections`,
  start time), `activity` (`pg_stat_activity` without the monitor's own connection,
  incl. wait events, duration, `pg_blocking_pids`), `databases` (`pg_stat_database`
  with cache hit ratio), `totals` and `maintenance` (see below); sessions,
  statistics and maintenance of hidden databases are left out, and so are
  autovacuum workers and maintenance on hidden tables
- `POST /api/connections/:id/pids/:pid/cancel` – `pg_cancel_backend`, with
  `{"terminate": true}` `pg_terminate_backend`; missing privileges `403`,
  unknown pid `404`, as for a session the monitor does not list to the user
  (hidden database, autovacuum worker on a hidden table)
- `POST /api/connections/:id/db/:dbname/query/cancel` with `{"run_id": "..."}` cancels a
  running query tool request of the same session on this server (the request passes `run_id`)

### Running maintenance

The monitor lists every running VACUUM, ANALYZE, CREATE INDEX / REINDEX and
CLUSTER / VACUUM FULL – from PostgreSQL 19 on REPACK – of the server,
whether started in Gagnastjóri, by autovacuum or by another client
(`pg_stat_progress_vacuum`, `_analyze`, `_create_index`, `_cluster` or
`_repack`, joined with `pg_stat_activity`), with command, who started it
(manual, autovacuum, anti-wraparound – highlighted), database, table/index
(names only for the monitor's own database, else the query text), phase,
progress in % of blocks or rows, further counts (indexes, child tables,
lockers waited for …), `mode` and the cost delay where the server has them,
the duration and **Cancel** (`pg_cancel_backend`; an anti-wraparound vacuum
or autovacuum starts again). It refreshes with the monitor.

- `stats.maintenance` of `GET /api/connections/:id/stats` → `[{pid, kind:
  vacuum|analyze|create_index|cluster|repack, command, phase, datname,
  relation, index, done, total, unit: blocks|tuples, percent, details:
  [[label, done, total], ...], started_by: manual|autovacuum|
  autovacuum_wraparound, wraparound, mode?, delay_ms?, username,
  application, query, seconds}]` (`Service::Progress`; the view rows are
  read with `to_jsonb`, so columns a server version lacks are simply
  missing; `null` when the query fails). `started_by` comes from the view
  where PostgreSQL has it, else from the session (an autovacuum worker whose
  query ends with "(to prevent wraparound)").

### Transaction ID wraparound

The server monitor shows for every database (templates too) the age of
`datfrozenxid` and `datminmxid` as a bar against the wraparound point
(2^31 − 1) with markers for `autovacuum_(multixact_)freeze_max_age`, the
failsafe age and the warning limit, and a level (`Service::Wraparound`):
**normal**; **autovacuum forced** above the freeze max age; **failsafe**
above `vacuum_(multixact_)failsafe_age` (at least 105 % of the freeze max
age); **warning** with fewer than 40 million IDs left (PostgreSQL warns on
every new ID); **critical** with fewer than 3 million left (no new IDs). The
object tree marks databases from the warning level on (and their server).
Below, what holds back freezing: running anti-wraparound vacuums,
transactions with an XID or `xmin` (terminate), prepared transactions
(`ROLLBACK PREPARED`) and replication slots with `xmin`/`catalog_xmin`
(delete, with the warning that the replica has to be rebuilt) – each action
with SQL in the confirmation. Lists the user may not read (`42501`) are left
out; `pg_monitor` is enough for all of them. **Oldest tables …** lists the
20 tables of a database with the oldest unfrozen IDs (TOAST table included)
with VACUUM (FREEZE).

- `GET /api/connections/:id/settings/autovacuum` → `[{name, setting, unit,
  source, description, context}]`: the global autovacuum and statistics
  settings (`autovacuum`, `track_counts`, `autovacuum_naptime`,
  `autovacuum_max_workers`, thresholds, cost limits, freeze ages,
  `default_statistics_target` …), shown read-only in the monitor
- `GET /api/connections/:id/wraparound` → `{limit, settings, level,
  databases: [{datname, is_template, allow_connections, xid_age, mxid_age,
  xid: {age, level, remaining, share, thresholds}, mxid: {...}, level}],
  transactions, prepared, slots, vacuums}` (a list is `null` without the
  privilege to read it; at most 50 entries each, the oldest first; without
  hidden databases and tables, `level` is the worst of the listed databases)
- `GET /api/connections/:id/db/:dbname/maintenance/frozen` → `{settings,
  tables: [{schema, name, kind, xid_age, mxid_age, size_bytes, last_vacuum,
  last_autovacuum, xid, mxid, level}]}` (a lower `autovacuum_freeze_max_age`
  storage parameter of the table counts)
- `POST /api/connections/:id/db/:dbname/prepared/rollback` with `{gid,
  preview?}` – `ROLLBACK PREPARED 'gid'` in the database of the prepared
  transaction (the gid is quoted as literal; the statement takes no
  parameters), outside a transaction (`409` otherwise)
- `POST /api/connections/:id/replication-slots/drop` with `{slot, preview?}` –
  `pg_drop_replication_slot($1)`; active or unknown slots answer with the
  PostgreSQL error
- The database nodes of `GET /api/connections/:id/databases` carry
  `xid_age`, `mxid_age` and `wraparound_level`.

### Server log

**Server log** (context menu of a server) opens a tab with the log
settings (`logging_collector`, `log_destination`, `log_directory`,
`log_filename`, rotation, `log_min_*`, `log_statement`, `log_line_prefix` …)
and notes from the PostgreSQL chapter "Log File Maintenance" (no rotation
without `logging_collector`, old files are never deleted, syslog-only
destinations, statements logged in full), the files of the log directory
(`pg_ls_logdir()`) and the end of a file, read block by block with
`pg_read_binary_file` (**Load older**, **Follow** every 5 s). Entries are
grouped (DETAIL/HINT/STATEMENT lines belong to their message), filtered by
severity (also for German messages) and text; csvlog and jsonlog files are
shown with time, severity, user@database and PID. **Rotate log …** calls
`pg_rotate_logfile()` after a confirmation.

Logs can hold sensitive data (passwords of DDL statements, row values in
error messages): the tab says so, PostgreSQL only lets superusers and
`pg_monitor` list and `pg_read_server_files`/EXECUTE on `pg_read_binary_file`
read them, and `server_log: {enabled: 0}` in the configuration switches the
viewer off for everyone (`/api/me` → `server_log: false`, the routes answer
`404`). Log contents never go to the application log or the query history.

- `GET /api/connections/:id/log` → `{enabled, settings, hints, current_logfile,
  privileges: {list, read, rotate, superuser}}`
- `GET /api/connections/:id/log/files` → `{files: [{name, size, modified,
  format: text|csv|json}], missing?}` (no log directory: an empty list and
  `missing`; no privilege: `403` with a hint)
- `GET /api/connections/:id/log/files/:name?offset=&length=` → `{name, size,
  format, start, end, text}`: whole lines of a block of at most
  `server_log.max_read_bytes` (256 KiB; without `offset` the end of the
  file); only names `pg_ls_logdir()` lists, cut at line ends and UTF-8 safe
  (`Service::ServerLog`), cancelled after `server_log.read_timeout` seconds
  (10, `504`)
- `POST /api/connections/:id/log/rotate` → `{rotated}` (false without
  `logging_collector`)

## ERD API (entity-relationship diagrams)

- `GET /api/connections/:id/db/:dbname/erd?schema=…` – tables of the schema
  (partitioned tables, no partitions or views), or of all schemas except the
  system ones without `schema`, and with `&table=…` the table and its
  neighbours along foreign keys (both directions). Answers `tables`
  (`schema`, `name`, `kind`, `comment`, `external` for referenced tables of
  other schemas, `junction` for junction tables of n:m relationships – a
  primary key or UNIQUE constraint made up of the columns of exactly two
  foreign keys –, `columns` with `type`, `not_null`, `default`, `comment`,
  `primary_key`, `unique` (single-column UNIQUE constraint), `foreign_key`) and `foreign_keys` (`columns` and
  `target_columns` in key order, `on_update`, `on_delete`, `one_to_one` for
  keys over unique columns, `optional` when a key column may be NULL,
  `many_to_many` for the two keys of a junction table);
  at most 300 tables (`truncated`).
- `GET .../erd/script?schema=…[&table=…]` – DDL script of the same tables, or
  with `tables=[["schema", "name"], …]` (JSON) of these tables only (foreign
  keys to other tables as comments); `drop=1` starts with `DROP TABLE IF
  EXISTS … CASCADE`, `indexes=0` / `comments=0` leave them out
  (`{sql, tables, truncated}`): `CREATE SCHEMA IF NOT EXISTS`, `CREATE TABLE`
  with columns (`serial` for owned sequences, identity, generated columns,
  collation), primary key, UNIQUE, CHECK and EXCLUDE constraints and the
  partition key, then indexes and comments, the foreign keys last as
  `ALTER TABLE … ADD CONSTRAINT` (definitions from `pg_get_*` functions;
  running it recreates the schema).
- `GET|PUT|DELETE .../erd/layout` – table positions per user, server,
  database and `scope` (`database`, `schema:<name>`, `table:<JSON [schema, name]>`):
  `PUT {"scope", "details", "positions": [{"schema", "name", "x", "y", "details"}]}`
  (at most 1000; `details`: show the column details, per table stored only
  where it differs from the diagram), `DELETE ?scope=` returns to the
  automatic layout.

## Maintenance API (VACUUM, ANALYZE, REINDEX, status)

The context menus of tables, partitioned tables and materialized views, of
schemas and of databases in the object tree (and of the selected tables in
the ERD) offer **VACUUM …** and **ANALYZE …**: a dialog with the options of
the server version, the statement as preview, run, cancel, and the messages
of the server (the report of `VERBOSE`, warnings about skipped tables).
`VACUUM FULL` is offered with a warning (exclusive lock for the whole
rewrite, disk space about the table size; deprecated from PostgreSQL 19 on
in favour of `REPACK`); options it does not take are switched off.

- `GET /api/connections/:id/db/:dbname/maintenance/options` →
  `{server_version_num, vacuum: [...], analyze: [...]}`: the options of the
  server version (`name`, `type` `bool`/`choice`/`integer`/`size`,
  `default`, `choices`, `min`, `max`, `deprecated`). VACUUM: `full`,
  `freeze`, `verbose`, `analyze`, `skip_locked`, `index_cleanup`
  (auto/on/off), `truncate`, `process_toast`, `process_main` (16+),
  `parallel`, `buffer_usage_limit` (16+), `disable_page_skipping`; ANALYZE:
  `verbose`, `skip_locked`, `buffer_usage_limit` (16+).
- `POST .../maintenance/vacuum` or `.../maintenance/analyze` with
  `{tables?: [[schema, name], ...], schema?, columns?, options?, preview?,
  run_id?}` – some tables (at most 1000), the tables, partitioned tables
  and materialized views of a schema (no partitions; the parents include
  them), or nothing for the whole database; `columns` for one table with
  ANALYZE. One statement (`VACUUM (VERBOSE, ANALYZE) "s"."a", "s"."b"`),
  identifiers quoted, options from a whitelist, refused combinations with
  FULL answer `422` with `fields`. Answers `{sql, executed, tables,
  duration_ms, notices, notices_collected}`.
- Runs outside a transaction (PostgreSQL refuses VACUUM inside one; `409`
  when the connection has one open) with the server's `statement_timeout`;
  `POST .../query/cancel` with the `run_id` cancels it. Server messages are
  collected through DBD::Pg's warnings (`PrintWarn` only for this handle),
  one run per process at a time (`notices_collected: false` otherwise);
  errors answer with `notices` too. Notices that name an object the user may
  not see (its table, an index or the TOAST table) are left out and counted
  (`hidden: {"notices": n}`). The statement is logged and stored in the
  query history.

**Rebuild indexes …** (tables incl. their TOAST table, partitioned tables,
materialized views, schemas, databases) and **Rebuild system catalog indexes
…** (databases; only superusers, with a warning) run `REINDEX` through the
same dialog. `CONCURRENTLY` is proposed except for the system catalogs; the
dialog explains the locks (without it writes are blocked and each index is
locked `ACCESS EXCLUSIVE`; with it two passes over the table, one build per
table at a time, an invalid `…_ccnew` index after a failure).

- `.../maintenance/options` also lists `reindex` (`concurrently` with
  `initial: true`, `tablespace` of type `name` with the tablespaces as
  `choices` (without `pg_global`), `verbose`) and `is_superuser`.
- `POST .../maintenance/reindex` with `{tables?: [[schema, name]] (one),
  schema?, system?, options?, preview?, run_id?}` → `REINDEX (TABLESPACE
  "t", VERBOSE) TABLE CONCURRENTLY "s"."t"`, `SCHEMA "s"`, `DATABASE "db"`
  or (`system: true`) `SYSTEM "db"`; `CONCURRENTLY` and `TABLESPACE` are
  refused for `SYSTEM`. Runs outside a transaction like VACUUM (PostgreSQL
  needs that for `CONCURRENTLY`, schemas, databases and partitioned tables).
- `GET .../maintenance/indexes?schema=` → `{indexes: [{schema, table, name,
  method, definition, size_bytes, scans, is_valid, is_leftover, is_unique,
  is_primary, is_partitioned, has_constraint}], truncated}`: the indexes of a
  schema or (without `schema`) of all user schemas plus the invalid ones of
  `pg_toast`, invalid first, then by size, at most 1000. **Index overview …**
  (schemas, databases) shows them with scans (`pg_stat_all_indexes.idx_scan`,
  since the last statistics reset), marks invalid, leftover and unused
  indexes (no scans, no constraint or uniqueness to enforce) and offers
  rebuild and delete for the invalid ones, each with SQL preview.

**Rewrite table …** (tables, partitioned tables, materialized views) writes
a table anew to give the space of a heavily bloated table back or to order
its rows by an index: without order `VACUUM (FULL …)`, by an index
`CLUSTER … [USING index]` – from PostgreSQL 19 on `REPACK (…) table [USING
INDEX [index]]` (VACUUM FULL is deprecated there, CLUSTER its old spelling),
also `CONCURRENTLY` (tables with a primary key or replica identity; reads
and writes go on, exclusive lock only for the final swap, not MVCC-safe).
The dialog shows the size with indexes and TOAST, the extra disk space
(about that size), the lock (`ACCESS EXCLUSIVE` without CONCURRENTLY) and
that autovacuum never does this and plain VACUUM is usually enough; it runs
outside a transaction, can be cancelled and shows the size before and
after. Without an index name the table's clustering index is used: **Set as
clustering index …** / **Remove clustering index …** on an index
(`ALTER TABLE … CLUSTER ON` / `SET WITHOUT CLUSTER`, DDL actions
`cluster_on`/`without_cluster` with target `{schema, name, table}`); the
tree marks it (`CLUSTER`, `is_clustered`).

- `POST .../maintenance/rewrite` with `{tables: [[schema, name]] (one),
  options?: {order: none|index, index?, verbose?, analyze?, concurrently?
  (19+)}, preview?, run_id?}` (`Service::Maintenance::rewrite_sql`; CLUSTER
  cannot analyze before 19) → `{sql, executed, duration_ms, notices,
  size_before, size_after}`; the preview tells `size_bytes`.
  `.../maintenance/options` lists `rewrite`.

**Maintenance status** (context menu of databases and schemas) opens a tab
with the tables that need maintenance: size, live and dead rows (and their
share), rows changed since the last analyze and inserted since the last
vacuum, each against the threshold of the next autovacuum/autoanalyze
(marked when exceeded), last manual/automatic vacuum and analyze, their
counts, from PostgreSQL 18 their total times, and the age of
`relfrozenxid`. Hints mark tables with autovacuum switched off (table or
server), partitioned and foreign tables (never processed by autovacuum – run
ANALYZE yourself), tables never analyzed or vacuumed, many dead rows,
`track_counts = off` and tables older than `autovacuum_freeze_max_age`. The
grid can be filtered, sorted and limited to tables that need attention;
VACUUM … and ANALYZE … run for the selected tables. The statistics lag
behind by up to a second and are reset after a crash (`stats_reset`).

- `GET .../maintenance/status?schema=` → `{server_version_num, settings,
  stats_reset, columns, truncated, tables: [{schema, name, kind, size_bytes,
  reltuples, relpages, relallfrozen, reloptions, xid_age, mxid_age,
  n_live_tup, n_dead_tup, ..., autovacuum: {enabled, vacuum, insert,
  analyze, freeze_max_age}, due: {vacuum, insert, analyze, wraparound},
  hints}]}` for the tables, partitioned tables, materialized views and
  foreign tables of a schema or (without `schema`) of all user schemas, at
  most 2000. `columns` lists the counters of `pg_stat_all_tables` the server
  has (`total_*_time` from 18 on); `settings` the autovacuum settings of
  `pg_settings`.
- Thresholds (`Service::VacuumStatus`, as in PostgreSQL's
  `relation_needs_vacanalyze()`): vacuum = `autovacuum_vacuum_threshold +
  autovacuum_vacuum_scale_factor × reltuples`, from 18 at most
  `autovacuum_vacuum_max_threshold` (`-1`: no maximum); insert =
  `autovacuum_vacuum_insert_threshold + autovacuum_vacuum_insert_scale_factor
  × reltuples`, from 18 times the share of pages not all-frozen
  (`1 − relallfrozen / relpages`; base threshold `-1`: off); analyze =
  `autovacuum_analyze_threshold + autovacuum_analyze_scale_factor ×
  reltuples`. Storage parameters of the table replace the server settings
  (`autovacuum_freeze_max_age` only when lower), `reltuples = -1` counts as
  0; autovacuum acts when `n_dead_tup`, `n_ins_since_vacuum` or
  `n_mod_since_analyze` exceeds its threshold.

## Terminal (psql)

A tab with `psql` for a server profile and database – the real client with
meta-commands (`\d`, `\x`, `\timing`, …), tab completion and history. Open it from the context menu of a server (maintenance database) or
a database: **PSQL terminal**. Every menu click opens a new terminal; psql
ends when its tab is closed.

> **Security: the terminal is switched off by default.** psql runs shell
> commands (`\!`, `\o |command`, `\g |command`, `\copy … program`) and reads
> and writes files (`\i`, `\o file`, `\w`) on the **application server**, as
> its operating system user. The default sandbox (`sandbox: bwrap`) hides
> the application's files and replaces `/bin/sh` by `/dev/null`, so no shell
> command can run; the terminal does not start without bubblewrap.
> `sandbox: none` switches this off – every user with `terminal.use` can then
> read the application's configuration, database and the environment of
> other processes of that user (logged as a warning at startup). Grant
> `terminal.use` to trusted users only: psql can still run any SQL the
> PostgreSQL role allows.

To switch it on, set `enabled: 1` in the `terminal` section of
`gagnastjori.yml` (or of the file named by `MOJO_CONFIG`) and restart the
application – the configuration is read at startup only
(hypnotoad: `systemctl reload gagnastjori`). Only then does the context
menu show **PSQL terminal** (German UI: **PSQL-Terminal**) and does
`/api/me` answer `"terminal": true`; with `enabled: 0` the WebSocket route
does not exist. The minimal setting is `enabled: 1` (bubblewrap installed);
a complete example:

```yaml
terminal:
  enabled: 1
  # bwrap (bubblewrap, default) | none (no isolation, not recommended)
  sandbox: bwrap
  # program name (searched in PATH) or absolute path
  psql: psql
  bwrap: bwrap
  # seconds without input until psql is ended
  idle_timeout: 1800
  # running terminals per app user (and worker)
  max_sessions: 3
  # psql history per app user (one file each); none if unset
  history_dir: data/psql_history
  # psqlrc for every terminal; none if unset (~/.psqlrc is never read)
  psqlrc: psqlrc
  # locale of psql (messages, encoding)
  lang: C.UTF-8
```

How psql is started (`Service::Terminal`):

- On a pseudo terminal (`IO::Pty`), as its own session; the event loop
  forwards its output to the WebSocket (`/api/connections/:id/db/:dbname/terminal`)
  without blocking.
- With a fresh environment: connection parameters only as `PGHOST`,
  `PGPORT`, `PGUSER`, `PGDATABASE`, `PGSSLMODE`, `PGCONNECT_TIMEOUT`,
  `PGAPPNAME=Gagnastjori psql`. The decrypted password goes into a passfile
  (`PGPASSFILE`, mode `0600`) in a private temporary directory that is
  deleted when psql ends – never onto the command line. Nothing of the
  application's environment (master key, API keys) is passed on.
- The passfile is emptied as soon as psql has connected (its first output,
  at the latest `connect_timeout` + 2 s after the start), so the password of
  the credential cannot be read from psql (`\i`, `\copy … from`,
  `\lo_import`) – users with `terminal.use` do not learn it. psql does not
  keep the password for `\c`: for another database open a new terminal from
  its context menu.
- `HOME` is the temporary directory, `PSQLRC` is `/dev/null` (or
  `terminal.psqlrc`), `PSQL_HISTORY` is `/dev/null` (or
  `<history_dir>/user-<id>`).
- `sandbox: bwrap` (default) runs psql in bubblewrap: own namespaces
  (network shared), read-only `/usr` (and `/bin`, `/lib*`, recreated as
  links where they are links on the host) and the files of `/etc` that
  psql, libpq and name resolution need, a fresh `/tmp`; the passfile,
  history and psqlrc appear below `/run/gagnastjori`. The application
  directory, its database and configuration are not visible. The file
  `/bin/sh` resolves to is replaced by `/dev/null`: every shell escape of
  psql runs `/bin/sh`, so `\!`, `\o |…`, `\g |…`, `\copy … program` and `\e`
  fail, and there is no pager (`PSQL_PAGER` empty; the terminal tab
  scrolls). bubblewrap needs unprivileged user namespaces (on Ubuntu 24.04+
  an AppArmor profile for `bwrap`).
- `sandbox: none` starts psql directly with `PAGER=less` (`LESSSECURE=1`).

A terminal ends when its tab or the WebSocket closes, on logout, when its
server profile is changed or deleted, when the user is disabled, deleted,
gets a new password or loses the right to use it (after changes on the
command line within 10 seconds), and after `idle_timeout` seconds without
input. psql gets `SIGHUP` (its process group, so commands started from it
too), `SIGKILL` two seconds later.

**Leftover passfiles.** The temporary directory (`gagnastjori-psql-*` in
`$TMPDIR`, else `/tmp`; mode `0700`, readable by the application user only)
is removed when psql ends normally. If the worker process itself is killed
(`SIGKILL`, out-of-memory killer, crash), it cannot clean up: the directory
stays behind together with the passfile holding the decrypted password.
psql gets `SIGHUP` from the kernel when the worker's end of the pseudo
terminal closes, so no psql keeps running. Run the service with
`PrivateTmp=yes` (see [systemd](#systemd)): the temporary directories then
live in the service's own `/tmp`, which systemd deletes when the service
stops. Without systemd, remove stale directories at startup, e.g. with
`find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'gagnastjori-psql-*' -user gagnastjori -exec rm -rf {} +`
before starting hypnotoad.

The WebSocket handshake requires a login and an `Origin` header of the
application's host; the first message must carry the session's CSRF token.
Protocol: binary frames are terminal bytes in both directions, text frames
JSON control messages – `start {cols, rows, csrf_token}`, `resize {cols, rows}`
and `ping` (every 30 s, keeps proxies from closing the connection) from the
browser, `started`, `exit {code, signal, reason}` and
`error {status, error, detail}` from the server.

Behind nginx, forward the WebSocket upgrade (see [nginx](#nginx)). With
hypnotoad, a terminal stays in the worker that started it; a hot
deployment (`systemctl reload`) keeps the old worker until its last
terminal ends or `graceful_timeout` (default 120 s) expires.

## AI assistant (Claude)

The AI assistant writes, explains and optimizes SQL with Claude (or a local model).
Every user chooses the provider in the settings (speech bubble icon in the
top bar); nothing is sent before the user accepted the data notice, and
generated SQL is only shown, never executed automatically.

| Provider | How | Data goes to |
|---|---|---|
| `claude-api` | Claude Messages API, `POST https://api.anthropic.com/v1/messages` with `Mojo::UserAgent` (non-blocking). There is no official Perl SDK; the requests are plain JSON over HTTPS (`x-api-key`, `anthropic-version`). | Anthropic |
| `claude-code` | the Claude Code CLI on the server (`claude -p --output-format json`, tools, MCP servers, settings and session files switched off, empty temporary working directory, prompt via STDIN, non-blocking pipes); runs with the subscription of the server's operator, so only for installations with one user or trusted users | Anthropic |
| `ollama` | a local Ollama server (`POST /api/chat`, models from `/api/tags`) | your Ollama server |

API keys are stored per user, AES-GCM encrypted with the master key
(context `ai:<user id>`), and never sent back to the browser; without an own
key the installation's `GAGNASTJORI_ANTHROPIC_API_KEY` is used. Requests use
the model `claude-opus-5-5` (changeable per user, e.g. `claude-sonnet-5-5`,
`claude-haiku-5-5`) at effort `low`, with server-side fallbacks on a refusal
(`anthropic-beta: server-side-fallback-2026-07-01`, not for Haiku). The
system prompt and the schema context form the cached prompt prefix
(`cache_control`), the question follows.

The schema context lists tables and views with columns, types, primary keys,
NOT NULL, single-column UNIQUE, comments and the foreign keys (at most 80
tables and views; the current schema, chosen tables or all schemas) and the
PostgreSQL version. Sample rows (3 per table for up to 20 tables, values cut
to 40 characters) are only sent when the user switches them on, has
`ai.sample_rows` and may read the table (`data.read`). Columns whose names
contain password, secret, token, key, salt, hash, credential, private, mail,
phone, iban, account, card, salary, tax, ssn, birth, address, passport and
similar are left out; `ai.sensitive_columns` (list) adds more name parts.
Relation suggestions count orphan rows only in tables the user may read.

Configuration (`ai` section of `gagnastjori.yml`, all optional):

```yaml
ai:
  enabled: 1                 # 0 hides the assistant and removes its routes
  model: claude-opus-5-5     # default model of the Claude API
  models: [claude-opus-5-5, claude-sonnet-5-5, claude-haiku-5-5]
  effort: low                # low, medium, high, xhigh, max
  optimize_effort: medium    # effort of "Optimize" (per user changeable)
  plan_timeout: 30           # seconds for EXPLAIN of "Optimize" (at most query.statement_timeout_ms)
  max_tokens: 16000
  timeout: 180               # seconds per request
  fallbacks: 1               # server-side fallback model on a refusal
  claude_code: 0             # 1 offers the Claude Code CLI of the server
  claude_path: claude
  ollama_url: http://localhost:11434   # unset: no Ollama
  sensitive_columns: [customer_no]     # more column name parts never sampled
```

API (one request per user at a time, otherwise 429; the client may abort a
request, which also aborts it at the provider):

- `GET /api/ai/settings` – `provider`, `model`, `effort`, `optimize_effort`, `sample_rows`,
  `sample_rows_allowed` (`ai.sample_rows`),
  `consent`, `has_api_key`, `global_api_key`, defaults and the available
  `providers` with their models.
- `PUT /api/ai/settings` – `{provider, model, effort, optimize_effort,
  sample_rows, consent, api_key}` (each optional; `api_key: null` deletes the stored key).
- `POST /api/ai/test` – a minimal request with the settings (or `provider`,
  `model`, `api_key` given for the test).
- `POST /api/connections/:id/db/:dbname/ai/:task` with `task` `sql`
  (`{question, schema?, tables?, sql?, history?: [{question, sql}]}`),
  `explain` (`{sql, detail: short|full, cursor?, source?, name?}`), `fix` (`{sql, error: {message,
  detail, hint, sqlstate, position}, statement?}`), `optimize` (`{sql, cursor?, plan_mode?: none|explain|analyze}`) or
  `relations` (`{schema?, tables?, check_data?}`) → `{answer, sql, statements, modifying,
  provider, model, usage, truncated, context: {tables, views, truncated,
  matched}, statement?, duration_ms}`; 409 until the data notice is accepted.
  `explain` with `cursor` (character offset) explains only the statement at
  that position (split like a run, `statement_at` in `Service::SQLScript`) and
  answers `statement: {offset, length, number, count}`; `source` (`query`,
  `view`, `materialized_view`, `function`, `procedure`, `trigger`) and `name`
  tell the model what the SQL is. `fix` with `statement` (the 1-based number
  from the error answer of a run) sends only that statement of the script,
  with the position made relative to it, and answers `statement` like
  `explain`; `suggestion: false` (and no `sql`) for errors no change of the
  SQL fixes: SQLSTATE classes 08, 28, 53, 57, 58, XX and 42501, 3D000.
  `optimize` works on one statement (the SQL, which must then be a single
  statement, or the one at `cursor`): a query or INSERT, UPDATE, DELETE,
  MERGE (422 otherwise). With `plan_mode` `explain` (default) the backend
  first runs `EXPLAIN (FORMAT JSON, VERBOSE, COSTS)` – nothing is executed,
  in a `READ ONLY` transaction that is rolled back –, with `analyze` it adds
  `ANALYZE, BUFFERS` and so executes the statement (queries in a `READ ONLY`
  transaction, so a function that writes fails; data changes in a normal
  one; both rolled back), with `none` there is no plan; `SET LOCAL
  statement_timeout` is `plan_timeout`. Errors of the plan answer like a run
  (position relative to the statement). The context adds indexes
  (`pg_get_indexdef`, size, scans), estimated rows (`reltuples`), size, scan
  counters, last analyze and the column statistics (`null_frac`,
  `n_distinct`, `correlation`, no values) of the tables involved. Answer:
  `statement`, `kind` (`query`/`dml`), `plan_mode`, `plan` (the EXPLAIN
  JSON), `sql` (the improved statement or null) and `indexes`: the
  `CREATE INDEX` suggestions with `sql`, `reason` (the comment in front),
  `schema` (filled in from the context for unqualified tables), `table`,
  `name`, `unique`, `concurrently`, `method`, `keys`, `key_lines`,
  `include`, `where`, `tablespace` and `dialog` (false with `unsupported`
  for what the index dialog cannot express: operator classes, `COLLATE`,
  `WITH (...)`, `NULLS NOT DISTINCT`, `ONLY`). The request uses the effort
  `optimize_effort` (user setting, else `ai.optimize_effort`).
  `relations` answers `relations`: each `ALTER TABLE … ADD … FOREIGN KEY` of
  the answer (`Service::AI::Suggestion`) with `schema`, `table`, `columns`,
  `target_schema`, `target_table`, `target_columns`, `name`, `on_delete`,
  `on_update`, `reason` (the comment in front) and `valid`, checked by the
  backend (`Service::AI::Relations`): both tables exist (unqualified: in one
  schema), all columns exist, the target columns are the primary key (filled
  in when left out) or UNIQUE, compatible types (the same, or both numbers,
  strings or date/time), not yet present and not suggested twice; otherwise
  `problem` (`syntax`, `not_foreign_key`, `table_not_found`,
  `table_ambiguous`, `target_not_found`, `target_ambiguous`,
  `column_not_found`, `target_column_not_found`, `column_count`,
  `no_primary_key`, `target_not_unique`, `type_mismatch`, `exists`,
  `duplicate`) and `problem_detail`. With `check_data` (default) valid
  suggestions get `violations`: rows whose key has no target row (at most
  1000, `violations_more`), counted read-only within `ai.plan_timeout`, or
  `check_error`. For
  `explain`, `fix` and `optimize` the
  context describes only the tables and views named in the SQL (unless
  `schema`/`tables` are given) and lists the names of all others, so the
  answer can point out unknown tables; if the SQL names none, everything is
  described (`matched: false`). Provider errors keep
  their status where it helps (`429` with `Retry-After`, `503` overloaded,
  `504` timeout, `502` otherwise; `422` when the model declined, with
  `category`), with `provider_status` and the provider's message as `detail`.

The log gets one line per request (user, provider, model, task, duration,
status, tokens) – never prompts, answers or keys.

### Explain errors

When a run fails with an error of PostgreSQL, the error display of the query
tool offers **Explain error**: the assistant gets the failed statement (only
that one of the script), the message, detail, hint, SQLSTATE and position
and the schema context of the tables involved, and answers with the cause in
one to three sentences and a corrected statement, shown as a word diff
against the original. **Apply** replaces exactly the failed statement in the
editor (comments in front of it are kept; refused if the statement was
edited meanwhile), **Copy**, **Discard**; nothing is run again
automatically, and the error mark stays until the correction is applied.
Errors outside the SQL text (privileges, connection, authentication, server)
are explained without a corrected statement. DDL dialogs offer the same
explanation for a failed statement, without applying.

### Optimize queries

**Optimize** in the toolbar of the query tool (or the editor's context menu)
reviews the selection, otherwise the statement at the cursor, in the side
panel (mode *Optimize*): the backend reads its execution plan, the assistant
gets it together with the indexes and statistics of the tables involved and
answers with an assessment, an improved statement and index suggestions.

- Plan: *EXPLAIN* (default, estimates only – nothing is executed, also not
  for INSERT/UPDATE/DELETE), *EXPLAIN ANALYZE* (actual times and rows: the
  statement **is executed**, after a confirmation, in a transaction that is
  rolled back; it takes as long and locks the same rows as a real run, and
  sequences stay advanced) or none. The plan is shown below the answer.
- The improved statement appears as a word diff against the original;
  **Apply** replaces exactly that statement in the editor (refused if it was
  edited meanwhile), **Copy**. Nothing is run.
- Each index suggestion shows its reason and SQL; **Create index …** opens
  the index dialog of the table prefilled (name, keys, UNIQUE, method,
  INCLUDE, condition, CONCURRENTLY) with its SQL preview – created only
  there. Suggestions the dialog cannot express (operator classes, COLLATE,
  storage parameters, …) or on tables outside the statement can be copied.
- Statements that change data are marked. The effort is configurable
  separately (*Effort for optimizing* in the settings, default `medium`).

### Suggest foreign keys (ERD)

**Relations** in the toolbar of the ERD asks the assistant for missing
foreign keys of the selected tables (otherwise of the schema, the table's
diagram or the database), e.g. `orders.customer_id → customers.id` without
a constraint. The backend checks every suggestion against the database
before it is shown (tables and columns exist, the target is the primary key
or UNIQUE, compatible types, not present yet) and counts the existing rows
that would violate it.

- The valid suggestions are listed with checkboxes (source → target, the
  reason) and drawn as dashed lines in the diagram; the rejected ones are
  listed with the reason (“Rejected: incompatible types …”).
- **Create selected …** shows the statements (constraint DDL) and creates
  the chosen foreign keys after a confirmation in one transaction – all or
  none. Keys with violating rows are created `NOT VALID` (they hold for new
  rows; `VALIDATE CONSTRAINT` later), optionally all of them. Diagram and
  object tree are refreshed afterwards.

### Explain SQL

**Explain** in the toolbar of the query tool (or the editor's context menu)
explains the selection, otherwise the statement at the cursor, in the side
panel (mode *Explain SQL*, next to *Generate SQL*): short or step by step
(the choice is remembered), with quoted fragments of the SQL, and a note when
a table or column is not in the database. A small assistant icon offers the
same for entries of the query history, view and materialized view
definitions, function and procedure definitions and trigger definitions
(there in a dialog).

### SQL from a question (query tool)

The button **Assistant** in the toolbar of the query tool (or Ctrl+K, or
the editor's context menu – Shift + right click shows the browser's menu)
opens the side panel *Generate SQL*:

- Describe the query in words (Ctrl+Enter sends). The schema context is the
  table or view selected in the object tree, its schema or the whole
  database; provider and model come from the settings.
- The answer's SQL is shown read-only with syntax highlighting, the rest of
  the answer as explanation. **Insert** puts it at the cursor (in place of
  the selection), **Replace** replaces the editor content, **Copy**,
  **Discard** drops answer and conversation. Nothing is executed.
- Follow-ups (“only active customers”, “sort by revenue”) refine the query:
  the earlier questions and their SQL (the newest 5) are sent along. The
  conversation lives only in the tab.
- SQL that changes data or the structure (INSERT/UPDATE/DELETE, DDL, …) is
  marked and inserted only after a confirmation. An answer without SQL (e.g.
  “there is no table for invoices”) is shown as text.
- Optionally (switch in the panel, remembered in the browser) the questions
  are stored with the query in the history when the inserted SQL is run; the
  history marks such entries with *AI* and shows the question.

## Frontend

Plain ES modules in `public/js/` (no build step, no inline JavaScript):

| Module | Purpose |
|---|---|
| `app.js` | entry point: login/workspace views, logout, splitter, theme and language switchers |
| `api.js` | `fetch` wrapper: JSON, CSRF header, `ApiError {status, error, detail, position}`, 401 → login |
| `auth.js` | login/logout/me, CSRF token |
| `tabs.js` | `TabManager` for the workspace (open/activate/close, keyboard navigation) |
| `workspace.js` | shared access to the tab manager (`getTabs()`) |
| `tree.js` | lazy-loading `TreeView`; behaviour per node type via `registerNodeType(type, {children, menu, activate})` |
| `connections.js` | server profiles as tree roots, create/edit/test/delete dialogs |
| `objects.js` | object tree below servers: databases, roles, extensions, schemas, tables/views/materialized views/sequences, functions/procedures, types/domains, columns, indexes, constraints, partitions; schema create/properties/rename/delete |
| `format.js` | byte sizes and row counts |
| `grid.js` | table data tab: server-side pagination and sorting, page size, estimated/exact row count, open as SQL; editing via `rowedit.js` for tables with a primary key |
| `rowedit.js` | shared row editing for table data and query results: inline editing (double click, NULL via context menu), multi-selection (row header click, Shift extends, Ctrl adds), deleting selected rows (button, context menu, Del key), new rows as drafts at the top (insert/duplicate, unset columns show `DEFAULT`, save with Ctrl+S / Ctrl+Enter, discard with Esc; paging or re-running asks before drafts are lost) |
| `cells.js` | shared cell rendering (NULL, booleans, JSON) and identifier quoting |
| `maintenance.js`, `maintenance-request.js` | VACUUM/ANALYZE/REINDEX dialog: options of the server version (from `.../maintenance/options`), warnings for FULL and DISABLE_PAGE_SKIPPING, lock notes for REINDEX, superuser check for REINDEX SYSTEM, SQL preview, run with cancel, server messages; menu entries for the tree and the ERD; the request body (only what differs from the defaults) has no DOM access (tested with Node) |
| `maintenance-status.js`, `maintenance-status-data.js` | maintenance status tab of a database or schema (Tabulator): dead rows, autovacuum thresholds, last runs, hints, VACUUM/ANALYZE for the selected tables; the rows (last run, dead share, attention) have no DOM access (tested with Node) |
| `rewrite.js` | dialog to rewrite a table (VACUUM FULL / CLUSTER, REPACK from PostgreSQL 19 on): order, index, options by server version, size, disk space and lock notes, run with cancel, size before and after |
| `index-overview.js`, `index-status.js` | index overview of a schema or database (size, scans, validity) with rebuild/delete of invalid indexes and leftovers of a failed REINDEX CONCURRENTLY; the state of an index (invalid, leftover, unused) has no DOM access (tested with Node) |
| `erd.js`, `erd-layout.js` | entity-relationship diagram tab (database, schema or around a table): SVG with crow's foot notation, lines coloured by kind (1:1, 1:n, n:m over a junction table dashed; junction tables framed and marked `n:m`) with cardinality badges (`1`, `0..1`, `n`) at both ends, collapsible legend (state in localStorage, hovering an entry highlights its lines, part of the downloads), automatic layered layout, drag tables (positions saved), pan and zoom, highlight relationships, find tables, keyboard (Tab, arrows, Enter, +/−/0), download as SVG/PNG; design: create tables at a point, add/edit/rename/drop columns, constraints and tables, draw a foreign key by dragging a column's handle onto a column of another table (prefilled dialog, warns on differing types or a target without key), edit/drop foreign keys on their line – all through the DDL dialogs with SQL preview; suggested foreign keys of the AI assistant (checked list, dashed preview lines, created together in one transaction), system schemas and tables of other schemas read-only; toolbar and table headers: show/hide column details (types, defaults) for all tables or one (saved with the layout), edit, copy (structure, foreign keys, rows) and delete the selected tables (confirmation counts the tables and the affected links), multi-selection with Ctrl/⌘-click, Shift-drag frame, Ctrl+A, Del, F2; SQL script of the diagram or the selection (DROP first, without indexes/comments) in the query tool or as `.sql` download; the layout module has no DOM access (tested with Node) |
| `monitor.js` | server dashboard: sessions, database statistics, rates, cancel/terminate, adjustable auto-refresh |
| `table-autovacuum.js` | autovacuum section of the table dialog: keys incl. TOAST variants, changes against the stored storage parameters, placeholders with the global values (no DOM, tested with Node) |
| `log-viewer.js`, `log-parse.js` | server log tab: settings with notes, files, blocks of a file (older, follow), filter by severity/text, rotate; entries of stderr, csvlog and jsonlog without DOM (tested with Node) |
| `maintenance-progress.js` | running maintenance in the monitor: command, started by (anti-wraparound highlighted), object, phase, progress bar, counts, cancel |
| `wraparound.js`, `wraparound-data.js` | wraparound section of the monitor: ages per database as bars with levels, what holds back freezing (terminate, ROLLBACK PREPARED, delete slot), oldest tables with VACUUM (FREEZE); bar geometry and levels without DOM (tested with Node) |
| `editor.js` | query tool: CodeMirror 6 (PostgreSQL dialect), Ctrl+Enter / F5, run selection, result grid (Tabulator, editable for single-table results with primary key), error position marking, history (with the questions of generated SQL), AI assistant panel (Ctrl+K, context menu) |
| `views.js` | views and materialized views: create (also “Save as view …” in the query tool), properties with SQL editor, rename/move, refresh, delete |
| `extensions.js` | extensions: install (versions, schema, CASCADE, rights hint), properties (update, move, comment), remove |
| `functions.js` | functions and procedures: create from a template in the SQL editor, edit the definition, open it in the query tool, properties (volatility, STRICT, SECURITY DEFINER, …), rename/move, delete |
| `triggers.js` | triggers of tables and views: create (timing, events, UPDATE OF, WHEN, trigger function, arguments), properties, rename, enable/disable, delete |
| `types.js` | enum, composite and range types and domains: create (value and attribute lists, base type with default, NOT NULL and CHECK), properties, enum values (add before/after, rename), attributes (add, rename, remove), domain constraints (add NOT VALID, validate, rename, remove), rename/move, delete with the columns using it |
| `sequences.js` | sequences: create (OWNED BY column), properties, rename/move, set value, restart, delete |
| `structure.js` | columns, constraints and indexes of tables (folder and node menus below a table) |
| `tables.js` | create tables (column editor, primary key, partitioning), properties/rename/move, copy, empty, delete (one or several) |
| `databases.js` | create/properties/rename/delete databases (server and database tree menus) |
| `roles.js` | login and group roles: create (password, attributes, limits, memberships), properties, rename, password set/remove, group memberships and members, reassign owned objects, delete with the objects it owns per database (optionally DROP OWNED) |
| `ddl.js`, `forms.js` | dialogs to create/change/drop objects with SQL preview (copy, open in query tool); shared form helpers |
| `i18n.js` | loads the catalog of the UI language; exports `t`, `tn` (plural), `tc` (context), language, locale and text direction |
| `translator.js`, `plural.js` | message lookup for a catalog; Plural-Forms expression parser (no `eval`) |
| `dialog.js`, `contextmenu.js`, `dom.js` | modal dialogs (movable by the header, Alt+arrow keys, double click centers again), context menus, safe DOM builder (no `innerHTML`) |
| `splitter.js`, `toast.js`, `csp.js` | resizable tree pane, notifications, CSP style nonce |
| `icons.js` | line icons as inline SVG in `currentColor` (eye, pencil, copy, trash, script, assistant) |
| `ai-sql.js`, `ai-sql-panel.js` | query tool side panel of the AI assistant: “Generate SQL” (conversation state with follow-ups, schema scope from the tree selection, insert/replace in the editor, question for the history) and “Explain SQL” (selection or statement at the cursor); logic without DOM, tested with Node |
| `ai-fix.js`, `ai-diff.js` | “Explain error”: cause and corrected statement of a failed run as word diff (LCS over words, no DOM, tested with Node), apply in the query tool, dialog for DDL errors |
| `ai-optimize.js` | “Optimize”: plan mode (EXPLAIN / EXPLAIN ANALYZE with confirmation / none), assessment, improved statement as word diff with Apply/Copy, index suggestions opening the prefilled index dialog (`create-index` action of `structure.js`), the plan as JSON |
| `ai-explain.js` | “Explain SQL”: explanation view (detail level, cancel, answer), dialog and icon button used by the query history, views, functions and triggers |
| `ai.js`, `ai-format.js` | AI assistant: settings dialog (provider, model, effort, effort for optimizing, API key, sample rows, connection test), data notice, `askAssistant(context, task, payload)`, answers rendered from a safe Markdown subset (parser without DOM, tested with Node) |

The Content-Security-Policy allows scripts only from the app origin. Styles
are allowed from the origin plus `<style>` elements carrying a per-response
nonce (CodeMirror injects its theme that way: pass
`EditorView.cspNonce.of(cspNonce())`).

### Vendored libraries

CodeMirror 6 (with the PostgreSQL SQL dialect), Tabulator and xterm.js
(psql terminal) are committed as ESM builds in `public/vendor/` (versions in
`VERSIONS.json`), so running the app needs no Node.js. xterm.js creates
`<style>` elements without a nonce; the build routes them through a helper
that sets the page's CSP nonce (`setStyleNonce`). To update them:

```sh
cd tools/vendor
npm install          # adjust versions in package.json first
npm run build        # writes public/vendor/
```

## Themes

The top bar switches between *automatic* (follow the operating system),
*light* and *dark*; the choice is stored per user (`users.theme`, `NULL` =
automatic) and rendered into `<html data-theme="auto|light|dark">` and
`<meta name="color-scheme">`, so a page loads in the right colours without
flashing (no inline script, see the CSP).

- `GET /api/me` returns `theme` (`"light"`, `"dark"` or `null`);
  `PUT /api/me/theme` with `{"theme": "dark"}` or `{"theme": null}` changes
  it (other values `422`).
- `public/css/app.css` defines every colour once as `light-dark(light, dark)`;
  `color-scheme` on `:root` picks the pair (`light dark` for automatic, so a
  change of the system theme applies at once). New colours belong in the
  variables at the top of the file.
- The SQL editors use CodeMirror's `classHighlighter` (stable `tok-*`
  classes, coloured in `app.css`) and the theme variables for cursor,
  selection, active line and tooltips; Tabulator's range selection colours
  are overridden the same way.

## Languages (I18N)

The user interface is English; translations are gettext catalogs in `po/`
(`de.po` German, `he.po` Hebrew – empty so far, used for right-to-left layout).
English texts are the message ids, so missing translations show English.

- Language of a request: the user's choice (switcher in the top bar, stored
  in `users.locale`), else the best match for the browser's `Accept-Language`,
  else English. The layout sets `<html lang data-language dir>`; Hebrew,
  Arabic, Persian etc. switch to `dir="rtl"` (CSS uses logical properties).
- Templates: `<%= l 'Sign in' %>`. JavaScript (`public/js/i18n.js`, loaded
  with top-level await before other modules run):
  `t('Save')`, `t('Server “{name}” saved', { name })`,
  `tn('{n} row', '{n} rows', count)` (plural forms of the catalog,
  `{n}` formatted), `tc('context', 'Open')`.
- `GET /i18n/:language.json` serves a catalog (`messages`, `plural_forms`, `dir`).
- `GET /api/me` returns `locale` (stored choice or `null`), `language`
  (effective) and `languages`; `PUT /api/me/locale` with `{"locale": "de"}`
  or `{"locale": null}` (follow the browser) changes it.
- API error messages and PostgreSQL's own messages are not translated.

Workflow after changing texts:

```sh
tools/i18n-update            # extract po/gagnastjori.pot, merge into po/*.po
tools/i18n-update --init fr  # start a new language
```

Then translate the new entries in `po/<language>.po` (remove `#, fuzzy`
after checking). `t/45-i18n.t` fails while `de.po` misses a text.

## Tests

```sh
prove -l t/                                            # unit/API tests
TEST_ONLINE=postgresql://user@localhost/postgres prove -l t/   # + tests against a live PostgreSQL
prove -l xt/                                           # Perl::Critic + JavaScript (author tests)
node --test xt/js/                                     # JavaScript unit tests only (Node.js 20+)
```

`t/97-server-log-online.t` reads log files only from a server with
`logging_collector = on` (otherwise that part is skipped); a throwaway
instance will do, e.g. `pg_ctl -o "-p 55432 -c logging_collector=on -c
log_destination=stderr,csvlog,jsonlog" start` and
`TEST_ONLINE=postgresql://postgres@127.0.0.1:55432/postgres`.

Perl::Critic (`.perlcriticrc`) checks `lib/`, `bin/` and `tools/`
(`xt/perlcritic.t`); tests in `t/` and `xt/` use the same profile without
policies that do not fit test scripts – `RequireExplicitPackage`,
`RequireEndWithOne`, `NameLength` (`$t`, `$db`) and `ProhibitHashBarewords`
(`json => …`) – see `xt/perlcritic-tests.t`.

JavaScript unit tests (`xt/js/*.test.mjs`, Node's built-in test runner, no
dependencies) cover the DOM-free modules: `plural.js` (gettext Plural-Forms
parser, checked against reference rules for 1–6 plural forms),
`translator.js` (`t`, `tn`, `tc`), `erd-layout.js`, `ai-format.js`, `ai-sql.js`, `ai-diff.js`, `maintenance-request.js`, `index-status.js`,
`maintenance-status-data.js`, `wraparound-data.js`, `table-autovacuum.js` and
`log-parse.js`.

The AI tests need no provider: `t/62-ai.t` answers as Claude API and Ollama
from a local mock server and runs `t/bin/fake-claude` in place of the Claude
Code CLI; `t/94-ai-online.t` checks the schema context against PostgreSQL, and that "Optimize" plans without executing (an INSERT adds no rows) and rolls EXPLAIN ANALYZE back. `xt/javascript.t` runs them under `prove`
and skips them without Node.js.

## API errors

All API errors are JSON:

```json
{ "error": "syntax error at or near \"SELEC\"", "detail": null, "position": 1, "sqlstate": "42601" }
```

HTTP status by SQLSTATE class: connection/authentication problems → `400`,
missing privileges of the PostgreSQL role (`42501`) → `403` with
`"error": "Permission denied"` and the server's message in `detail`,
rejected statements (syntax, data, constraints, cancellation) → `422`,
everything else → `500` (details hidden in production mode).

## License

Copyright © 2026 vvovgonik Softwareentwicklung

This program is free software: you can redistribute it and/or modify it
under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or (at your
option) any later version.

This program is distributed in the hope that it will be useful, but
WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY
or FITNESS FOR A PARTICULAR PURPOSE. See the GNU Affero General Public
License for more details.

You should have received a copy of the GNU Affero General Public License
along with this program (`LICENSE`). If not, see
<https://www.gnu.org/licenses/>.

SPDX-License-Identifier: `AGPL-3.0-or-later`; every source file carries
this in an SPDX header (`SPDX-FileCopyrightText`, `SPDX-License-Identifier`).
The vendored libraries in `public/vendor/` keep their own licenses.

Because Gagnastjóri is used over a network, the AGPL asks anyone who runs
a modified version for other users to offer them the source code of that
version (section 13).

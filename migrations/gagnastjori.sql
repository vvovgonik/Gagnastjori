-- SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
-- SPDX-License-Identifier: AGPL-3.0-or-later

-- Gagnastjori application database (SQLite)
-- Timestamps are stored as ISO-8601 UTC strings with milliseconds.

-- 1 up
CREATE TABLE users (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  username      TEXT    NOT NULL UNIQUE COLLATE NOCASE,
  password_hash TEXT    NOT NULL,
  created_at    TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE TABLE servers (
  id                 INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id            INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  name               TEXT    NOT NULL,
  host               TEXT    NOT NULL,
  port               INTEGER NOT NULL DEFAULT 5432 CHECK (port BETWEEN 1 AND 65535),
  maintenance_db     TEXT    NOT NULL DEFAULT 'postgres',
  username           TEXT    NOT NULL,
  encrypted_password TEXT,
  ssl_mode           TEXT    NOT NULL DEFAULT 'prefer'
    CHECK (ssl_mode IN ('disable', 'allow', 'prefer', 'require', 'verify-ca', 'verify-full')),
  created_at         TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  updated_at         TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  UNIQUE (user_id, name)
);

CREATE TABLE query_history (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id     INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  server_id   INTEGER REFERENCES servers (id) ON DELETE SET NULL,
  dbname      TEXT    NOT NULL,
  sql         TEXT    NOT NULL,
  duration_ms REAL,
  row_count   INTEGER,
  error       TEXT,
  executed_at TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE INDEX query_history_user_executed_idx ON query_history (user_id, executed_at DESC);
CREATE INDEX query_history_server_idx        ON query_history (server_id);

-- 1 down
DROP TABLE IF EXISTS query_history;
DROP TABLE IF EXISTS servers;
DROP TABLE IF EXISTS users;

-- 2 up
-- Preferred UI language (gettext language code, e.g. "de"); NULL = browser default
ALTER TABLE users ADD COLUMN locale TEXT;

-- 2 down
ALTER TABLE users DROP COLUMN locale;

-- 3 up
-- Positions of the tables in an entity-relationship diagram; scope is
-- "schema:<name>", "database" or "table:<schema>.<name>" (JSON array of
-- {schema, name, x, y} in positions)
CREATE TABLE erd_layouts (
  user_id    INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  server_id  INTEGER NOT NULL REFERENCES servers (id) ON DELETE CASCADE,
  dbname     TEXT    NOT NULL,
  scope      TEXT    NOT NULL,
  positions  TEXT    NOT NULL,
  updated_at TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  PRIMARY KEY (user_id, server_id, dbname, scope)
);

-- 3 down
DROP TABLE IF EXISTS erd_layouts;

-- 4 up
-- Colour theme of the user interface; NULL = follow the operating system
ALTER TABLE users ADD COLUMN theme TEXT CHECK (theme IN ('light', 'dark'));

-- 4 down
ALTER TABLE users DROP COLUMN theme;

-- 5 up
-- Whether the diagram shows the column details (types, defaults) of its
-- tables; the positions may switch it off per table ("details": false)
ALTER TABLE erd_layouts ADD COLUMN details INTEGER NOT NULL DEFAULT 1 CHECK (details IN (0, 1));

-- 5 down
ALTER TABLE erd_layouts DROP COLUMN details;

-- 6 up
-- AI assistant (Claude & co.) per user: chosen provider and model, the API
-- key (AES-GCM, context "ai:<user_id>"), whether sample rows may be sent and
-- when the user accepted the data notice
CREATE TABLE ai_settings (
  user_id           INTEGER PRIMARY KEY REFERENCES users (id) ON DELETE CASCADE,
  provider          TEXT,
  model             TEXT,
  effort            TEXT CHECK (effort IN ('low', 'medium', 'high', 'xhigh', 'max')),
  api_key_encrypted TEXT,
  sample_rows       INTEGER NOT NULL DEFAULT 0 CHECK (sample_rows IN (0, 1)),
  consent_at        TEXT,
  updated_at        TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

-- 6 down
DROP TABLE IF EXISTS ai_settings;

-- 7 up
-- Question to the AI assistant the SQL of a history entry was generated from
-- (set when generated SQL is run from the query tool)
ALTER TABLE query_history ADD COLUMN ai_prompt TEXT;

-- 7 down
ALTER TABLE query_history DROP COLUMN ai_prompt;

-- 8 up
-- Effort of the AI assistant for "optimize" (more thorough than the other
-- tasks); NULL: the installation's ai.optimize_effort
ALTER TABLE ai_settings ADD COLUMN optimize_effort TEXT CHECK (optimize_effort IN ('low', 'medium', 'high', 'xhigh', 'max'));

-- 8 down
ALTER TABLE ai_settings DROP COLUMN optimize_effort;

-- 9 up
-- Permissions of the users (docs/berechtigungskonzept.md): administrators
-- bypass them, disabled users cannot log in. Rights belong to groups; a rule
-- allows or denies one capability globally or below a server, database,
-- schema or object (kind: object kind of DDL rights). Existing users become
-- administrators so that nothing changes for them.
ALTER TABLE users ADD COLUMN is_admin INTEGER NOT NULL DEFAULT 0 CHECK (is_admin IN (0, 1));
ALTER TABLE users ADD COLUMN disabled INTEGER NOT NULL DEFAULT 0 CHECK (disabled IN (0, 1));
UPDATE users SET is_admin = 1;

CREATE TABLE groups (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  name        TEXT    NOT NULL UNIQUE COLLATE NOCASE,
  description TEXT,
  created_at  TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE TABLE user_groups (
  user_id  INTEGER NOT NULL REFERENCES users (id)  ON DELETE CASCADE,
  group_id INTEGER NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
  PRIMARY KEY (user_id, group_id)
);

CREATE INDEX user_groups_group_idx ON user_groups (group_id);

CREATE TABLE permissions (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  group_id   INTEGER NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
  capability TEXT    NOT NULL,
  server_id  INTEGER REFERENCES servers (id) ON DELETE CASCADE,
  dbname     TEXT,
  schema     TEXT,
  object     TEXT,
  kind       TEXT,
  effect     TEXT    NOT NULL DEFAULT 'allow' CHECK (effect IN ('allow', 'deny')),
  CHECK (dbname IS NULL OR server_id IS NOT NULL),
  CHECK (schema IS NULL OR dbname IS NOT NULL),
  CHECK (object IS NULL OR schema IS NOT NULL)
);

CREATE INDEX permissions_group_idx ON permissions (group_id, capability);

-- Denied requests, privileged actions and changes of permissions
CREATE TABLE audit_log (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id    INTEGER REFERENCES users (id) ON DELETE SET NULL,
  action     TEXT    NOT NULL,
  capability TEXT,
  target     TEXT,
  at         TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE INDEX audit_log_at_idx ON audit_log (at DESC);

-- Predefined groups (ordinary groups, may be changed or deleted)
INSERT INTO groups (name, description) VALUES
  ('Viewer',    'Browse objects, watch the server and maintenance status'),
  ('Analyst',   'Read table data, run queries, AI assistant'),
  ('Developer', 'Change data and objects, query tool, cancel queries'),
  ('DBA',       'Everything: maintenance, roles, server log, psql terminal');

INSERT INTO permissions (group_id, capability)
SELECT g.id, c.capability
  FROM groups g
  JOIN (
              SELECT 'Viewer' AS grp, 'tree.browse' AS capability
    UNION ALL SELECT 'Viewer',    'maintenance.view'
    UNION ALL SELECT 'Viewer',    'monitor.view'
    UNION ALL SELECT 'Analyst',   'tree.browse'
    UNION ALL SELECT 'Analyst',   'data.read'
    UNION ALL SELECT 'Analyst',   'query.run'
    UNION ALL SELECT 'Analyst',   'query.history'
    UNION ALL SELECT 'Analyst',   'ai.use'
    UNION ALL SELECT 'Developer', 'tree.browse'
    UNION ALL SELECT 'Developer', 'data.read'
    UNION ALL SELECT 'Developer', 'data.write'
    UNION ALL SELECT 'Developer', 'query.run'
    UNION ALL SELECT 'Developer', 'query.history'
    UNION ALL SELECT 'Developer', 'ddl.create'
    UNION ALL SELECT 'Developer', 'ddl.alter'
    UNION ALL SELECT 'Developer', 'ddl.drop'
    UNION ALL SELECT 'Developer', 'ddl.action'
    UNION ALL SELECT 'Developer', 'maintenance.view'
    UNION ALL SELECT 'Developer', 'monitor.view'
    UNION ALL SELECT 'Developer', 'monitor.cancel'
    UNION ALL SELECT 'Developer', 'ai.use'
    UNION ALL SELECT 'DBA',       'tree.browse'
    UNION ALL SELECT 'DBA',       'data.read'
    UNION ALL SELECT 'DBA',       'data.write'
    UNION ALL SELECT 'DBA',       'query.run'
    UNION ALL SELECT 'DBA',       'query.history'
    UNION ALL SELECT 'DBA',       'ddl.create'
    UNION ALL SELECT 'DBA',       'ddl.alter'
    UNION ALL SELECT 'DBA',       'ddl.drop'
    UNION ALL SELECT 'DBA',       'ddl.action'
    UNION ALL SELECT 'DBA',       'role.manage'
    UNION ALL SELECT 'DBA',       'maintenance.view'
    UNION ALL SELECT 'DBA',       'maintenance.run'
    UNION ALL SELECT 'DBA',       'monitor.view'
    UNION ALL SELECT 'DBA',       'monitor.cancel'
    UNION ALL SELECT 'DBA',       'monitor.terminate'
    UNION ALL SELECT 'DBA',       'monitor.repair'
    UNION ALL SELECT 'DBA',       'serverlog.view'
    UNION ALL SELECT 'DBA',       'serverlog.rotate'
    UNION ALL SELECT 'DBA',       'terminal.use'
    UNION ALL SELECT 'DBA',       'ai.use'
    UNION ALL SELECT 'DBA',       'ai.sample_rows'
  ) c ON c.grp = g.name;

-- 9 down
DROP TABLE IF EXISTS audit_log;
DROP TABLE IF EXISTS permissions;
DROP TABLE IF EXISTS user_groups;
DROP TABLE IF EXISTS groups;
ALTER TABLE users DROP COLUMN disabled;
ALTER TABLE users DROP COLUMN is_admin;

-- 10 up
-- Server profiles belong to the installation (docs/berechtigungskonzept.md,
-- section 6): administrators manage them and assign them to groups, each
-- assignment with the PostgreSQL login (credential) the members use.
-- Names become unique; a duplicate gets its former owner appended.
-- The login of a profile becomes its default credential. Its password is
-- re-encrypted by the application on startup (legacy_user_id: old key context).
-- Tables referencing servers are rebuilt so that no foreign key action fires
-- while the old table is dropped.
CREATE TABLE servers_new (
  id             INTEGER PRIMARY KEY AUTOINCREMENT,
  name           TEXT    NOT NULL UNIQUE COLLATE NOCASE,
  host           TEXT    NOT NULL,
  port           INTEGER NOT NULL DEFAULT 5432 CHECK (port BETWEEN 1 AND 65535),
  maintenance_db TEXT    NOT NULL DEFAULT 'postgres',
  ssl_mode       TEXT    NOT NULL DEFAULT 'prefer'
    CHECK (ssl_mode IN ('disable', 'allow', 'prefer', 'require', 'verify-ca', 'verify-full')),
  created_by     INTEGER REFERENCES users (id) ON DELETE SET NULL,
  created_at     TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  updated_at     TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

INSERT INTO servers_new (id, name, host, port, maintenance_db, ssl_mode, created_by, created_at, updated_at)
SELECT s.id,
       CASE
         WHEN NOT EXISTS (SELECT 1 FROM servers o WHERE o.name = s.name COLLATE NOCASE AND o.id < s.id) THEN s.name
         WHEN NOT EXISTS (SELECT 1 FROM servers o WHERE o.name = s.name || ' (' || u.username || ')' COLLATE NOCASE)
           THEN s.name || ' (' || u.username || ')'
         ELSE s.name || ' (' || u.username || ', ' || s.id || ')'
       END,
       s.host, s.port, s.maintenance_db, s.ssl_mode, s.user_id, s.created_at, s.updated_at
  FROM servers s JOIN users u ON u.id = s.user_id;

CREATE TABLE server_credentials (
  id                 INTEGER PRIMARY KEY AUTOINCREMENT,
  server_id          INTEGER NOT NULL REFERENCES servers_new (id) ON DELETE CASCADE,
  name               TEXT    NOT NULL COLLATE NOCASE,
  username           TEXT    NOT NULL,
  encrypted_password TEXT,
  is_default         INTEGER NOT NULL DEFAULT 0 CHECK (is_default IN (0, 1)),
  legacy_user_id     INTEGER,
  created_at         TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  updated_at         TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  UNIQUE (server_id, name)
);

CREATE UNIQUE INDEX server_credentials_default_idx ON server_credentials (server_id) WHERE is_default = 1;

INSERT INTO server_credentials (server_id, name, username, encrypted_password, is_default, legacy_user_id)
SELECT id, 'default', username, encrypted_password, 1, CASE WHEN encrypted_password IS NOT NULL THEN user_id END
  FROM servers;

-- Which groups may use a profile, with which credential; the highest
-- priority wins for members of several groups
CREATE TABLE server_access (
  group_id      INTEGER NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
  server_id     INTEGER NOT NULL REFERENCES servers_new (id) ON DELETE CASCADE,
  credential_id INTEGER NOT NULL REFERENCES server_credentials (id) ON DELETE CASCADE,
  priority      INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (group_id, server_id)
);

CREATE INDEX server_access_server_idx ON server_access (server_id);

CREATE TABLE query_history_new (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id     INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  server_id   INTEGER REFERENCES servers_new (id) ON DELETE SET NULL,
  dbname      TEXT    NOT NULL,
  sql         TEXT    NOT NULL,
  duration_ms REAL,
  row_count   INTEGER,
  error       TEXT,
  executed_at TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  ai_prompt   TEXT
);

INSERT INTO query_history_new (id, user_id, server_id, dbname, sql, duration_ms, row_count, error, executed_at, ai_prompt)
SELECT id, user_id, server_id, dbname, sql, duration_ms, row_count, error, executed_at, ai_prompt FROM query_history;

CREATE TABLE erd_layouts_new (
  user_id    INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  server_id  INTEGER NOT NULL REFERENCES servers_new (id) ON DELETE CASCADE,
  dbname     TEXT    NOT NULL,
  scope      TEXT    NOT NULL,
  positions  TEXT    NOT NULL,
  updated_at TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  details    INTEGER NOT NULL DEFAULT 1 CHECK (details IN (0, 1)),
  PRIMARY KEY (user_id, server_id, dbname, scope)
);

INSERT INTO erd_layouts_new (user_id, server_id, dbname, scope, positions, updated_at, details)
SELECT user_id, server_id, dbname, scope, positions, updated_at, details FROM erd_layouts;

CREATE TABLE permissions_new (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  group_id   INTEGER NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
  capability TEXT    NOT NULL,
  server_id  INTEGER REFERENCES servers_new (id) ON DELETE CASCADE,
  dbname     TEXT,
  schema     TEXT,
  object     TEXT,
  kind       TEXT,
  effect     TEXT    NOT NULL DEFAULT 'allow' CHECK (effect IN ('allow', 'deny')),
  CHECK (dbname IS NULL OR server_id IS NOT NULL),
  CHECK (schema IS NULL OR dbname IS NOT NULL),
  CHECK (object IS NULL OR schema IS NOT NULL)
);

INSERT INTO permissions_new (id, group_id, capability, server_id, dbname, schema, object, kind, effect)
SELECT id, group_id, capability, server_id, dbname, schema, object, kind, effect FROM permissions;

DROP TABLE query_history;
DROP TABLE erd_layouts;
DROP TABLE permissions;
DROP TABLE servers;

-- Renaming updates the references of the new tables to "servers"
ALTER TABLE servers_new RENAME TO servers;
ALTER TABLE query_history_new RENAME TO query_history;
ALTER TABLE erd_layouts_new RENAME TO erd_layouts;
ALTER TABLE permissions_new RENAME TO permissions;

CREATE INDEX query_history_user_executed_idx ON query_history (user_id, executed_at DESC);
CREATE INDEX query_history_server_idx        ON query_history (server_id);
CREATE INDEX permissions_group_idx           ON permissions (group_id, capability);

-- 10 down
-- Profiles go back to their creator (or the first user); passwords are
-- not restored (they were re-encrypted for the credentials).
CREATE TABLE servers_old (
  id                 INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id            INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  name               TEXT    NOT NULL,
  host               TEXT    NOT NULL,
  port               INTEGER NOT NULL DEFAULT 5432 CHECK (port BETWEEN 1 AND 65535),
  maintenance_db     TEXT    NOT NULL DEFAULT 'postgres',
  username           TEXT    NOT NULL,
  encrypted_password TEXT,
  ssl_mode           TEXT    NOT NULL DEFAULT 'prefer'
    CHECK (ssl_mode IN ('disable', 'allow', 'prefer', 'require', 'verify-ca', 'verify-full')),
  created_at         TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  updated_at         TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  UNIQUE (user_id, name)
);

INSERT INTO servers_old (id, user_id, name, host, port, maintenance_db, username, ssl_mode, created_at, updated_at)
SELECT s.id, COALESCE(s.created_by, (SELECT min(id) FROM users)), s.name, s.host, s.port, s.maintenance_db,
       COALESCE((SELECT c.username FROM server_credentials c WHERE c.server_id = s.id ORDER BY c.is_default DESC, c.id LIMIT 1), ''),
       s.ssl_mode, s.created_at, s.updated_at
  FROM servers s
 WHERE COALESCE(s.created_by, (SELECT min(id) FROM users)) IS NOT NULL;

CREATE TABLE query_history_old AS SELECT * FROM query_history;
CREATE TABLE erd_layouts_old AS SELECT * FROM erd_layouts;
CREATE TABLE permissions_old AS SELECT * FROM permissions;

DROP TABLE server_access;
DROP TABLE server_credentials;
DROP TABLE query_history;
DROP TABLE erd_layouts;
DROP TABLE permissions;
DROP TABLE servers;
ALTER TABLE servers_old RENAME TO servers;

CREATE TABLE query_history (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id     INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  server_id   INTEGER REFERENCES servers (id) ON DELETE SET NULL,
  dbname      TEXT    NOT NULL,
  sql         TEXT    NOT NULL,
  duration_ms REAL,
  row_count   INTEGER,
  error       TEXT,
  executed_at TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  ai_prompt   TEXT
);
INSERT INTO query_history SELECT id, user_id, CASE WHEN server_id IN (SELECT id FROM servers) THEN server_id END,
  dbname, sql, duration_ms, row_count, error, executed_at, ai_prompt FROM query_history_old;

CREATE TABLE erd_layouts (
  user_id    INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  server_id  INTEGER NOT NULL REFERENCES servers (id) ON DELETE CASCADE,
  dbname     TEXT    NOT NULL,
  scope      TEXT    NOT NULL,
  positions  TEXT    NOT NULL,
  updated_at TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
  details    INTEGER NOT NULL DEFAULT 1 CHECK (details IN (0, 1)),
  PRIMARY KEY (user_id, server_id, dbname, scope)
);
INSERT INTO erd_layouts SELECT user_id, server_id, dbname, scope, positions, updated_at, details
  FROM erd_layouts_old WHERE server_id IN (SELECT id FROM servers);

CREATE TABLE permissions (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  group_id   INTEGER NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
  capability TEXT    NOT NULL,
  server_id  INTEGER REFERENCES servers (id) ON DELETE CASCADE,
  dbname     TEXT,
  schema     TEXT,
  object     TEXT,
  kind       TEXT,
  effect     TEXT    NOT NULL DEFAULT 'allow' CHECK (effect IN ('allow', 'deny')),
  CHECK (dbname IS NULL OR server_id IS NOT NULL),
  CHECK (schema IS NULL OR dbname IS NOT NULL),
  CHECK (object IS NULL OR schema IS NOT NULL)
);
INSERT INTO permissions SELECT id, group_id, capability, server_id, dbname, schema, object, kind, effect
  FROM permissions_old WHERE server_id IS NULL OR server_id IN (SELECT id FROM servers);

DROP TABLE query_history_old;
DROP TABLE erd_layouts_old;
DROP TABLE permissions_old;

CREATE INDEX query_history_user_executed_idx ON query_history (user_id, executed_at DESC);
CREATE INDEX query_history_server_idx        ON query_history (server_id);
CREATE INDEX permissions_group_idx           ON permissions (group_id, capability);

-- 11 up
-- Failed logins (brute-force protection), shared by all worker processes;
-- at: seconds since the epoch. Entries older than the throttle window are
-- deleted with every new failure.
CREATE TABLE login_failures (
  id       INTEGER PRIMARY KEY AUTOINCREMENT,
  username TEXT    NOT NULL COLLATE NOCASE,
  address  TEXT    NOT NULL,
  at       INTEGER NOT NULL
);

CREATE INDEX login_failures_user_idx    ON login_failures (username, address, at);
CREATE INDEX login_failures_address_idx ON login_failures (address, at);
CREATE INDEX login_failures_at_idx      ON login_failures (at);

-- 11 down
DROP TABLE IF EXISTS login_failures;

-- 12 up
-- Login sessions, shared by all worker processes and the command line. A
-- session cookie is only valid with its row: logout, a new password and
-- disabling the user delete it. created_at, seen_at: seconds since the epoch.
CREATE TABLE login_sessions (
  session_id TEXT    PRIMARY KEY,
  user_id    INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  created_at INTEGER NOT NULL,
  seen_at    INTEGER NOT NULL
);

CREATE INDEX login_sessions_user_idx ON login_sessions (user_id);
CREATE INDEX login_sessions_seen_idx ON login_sessions (seen_at);

-- 12 down
DROP TABLE IF EXISTS login_sessions;

# Berechtigungskonzept für UI-Benutzer

Status: Entwurf · Stand 2026-11-30 · bezieht sich auf Version 0.005

## 1. Ausgangslage

- Jeder angemeldete App-Benutzer darf heute **alles**, was die App kann. Die
  Grenze ist allein die PostgreSQL-Rolle, mit der das Serverprofil verbindet.
- Serverprofile gehören genau einem Benutzer (`servers.user_id`). Profile
  lassen sich nicht teilen, und es gibt keinen Administrator.
- Terminal, AI und Server-Log lassen sich nur **global** per Konfiguration
  abschalten (`terminal.enabled`, `ai.enabled`, `server_log.enabled`).

Ziel: Pro Benutzer bzw. Gruppe steuern, welche **Funktionen** (Terminal,
Maintenance, DDL, …) er nutzen darf und auf welche **Objekte** (Server,
Datenbanken, Schemas, Tabellen) er zugreifen darf.

## 2. Grundsatz: zwei Ebenen

| Ebene | Was sie regelt | Wie hart ist sie? |
|---|---|---|
| **A – App-Rechte** (dieses Konzept) | Funktionen, Sichtbarkeit, Routen der API | hart für jede **strukturierte** Funktion (Tabellendaten, DDL-Dialoge, Maintenance, Monitor) |
| **B – PostgreSQL-Rechte** | was die DB-Rolle des Profils darf (`GRANT`, `CONNECT`, RLS) | hart für **alles**, auch freies SQL |

> **Sicherheitshinweis:** Sobald ein Benutzer **freies SQL** ausführen darf
> (Query-Tool, psql-Terminal, Ausführen von AI-generiertem SQL), kann die App
> Objektrechte nicht zuverlässig durchsetzen. SQL lässt sich nicht sicher
> parsen (Mehrfach-Statements, `COMMIT; …`, Funktionen mit Seiteneffekten,
> `\c` im psql). In diesem Fall gilt allein Ebene B. Objektrechte
> („nur Schema `sales` lesen“) für solche Benutzer **müssen** über eine
> passende PostgreSQL-Rolle umgesetzt werden – siehe Abschnitt 6
> (Zugangsdaten je Gruppe).

Daraus folgt die Regel: **App-Rechte schränken ein, sie erweitern nie.** Was
die PG-Rolle nicht darf, kann keine App-Berechtigung freischalten.

## 3. Begriffe

- **Benutzer** – App-Konto (`users`). Neu: `is_admin`, `disabled`.
- **Gruppe** – benannte Rechte-Sammlung (RBAC). Benutzer sind Mitglied in
  0…n Gruppen. Rechte hängen nur an Gruppen, nie direkt am Benutzer (eine
  persönliche Gruppe pro Benutzer ist möglich, wenn nötig).
- **Serverprofil** – Host, Port, SSL-Modus, Maintenance-DB. Profile legt
  **nur der Admin** an und weist sie Gruppen zu; es gibt keine persönlichen
  Profile mehr.
- **Zugangsdaten (Credential)** – PG-Login eines Profils. Ein
  Profil kann mehrere haben (z. B. `gs_readonly`, `gs_dba`); die Gruppe
  bestimmt, welche benutzt werden.
- **Fähigkeit (Capability)** – benannte Funktion, z. B. `terminal.use`.
- **Geltungsbereich (Scope)** – wo eine Fähigkeit gilt:
  `global → server → database → schema → object`.

## 4. Fähigkeiten

Jede API-Route gehört zu genau einer Fähigkeit. Spalte *Scope* nennt die
feinste Ebene, auf der die Fähigkeit vergeben werden kann.

### 4.1 Funktionen

| Fähigkeit | Erlaubt | Routen / Aktionen | Scope |
|---|---|---|---|
| `app.admin` | Benutzer, Gruppen, Rechte, Serverprofile und Zugangsdaten verwalten, Verbindung testen | `/api/admin/*`, CLI | global |
| `tree.browse` | Objektbaum, Eigenschaften, Spalten, Indizes, Constraints, ERD ansehen | `Tree#*`, `DDL#properties`, `DDL#options`, `ERD#diagram`, `ERD#layout*` | object |
| `data.read` | Tabellendaten im Grid lesen | `GET …/data` | object |
| `data.write` | Zeilen einfügen, ändern, löschen | `POST/PATCH/DELETE …/data` | object |
| `query.run` | Query-Tool (freies SQL), Abbruch eigener Queries | `Query#run`, `Query#cancel` | database |
| `query.history` | eigene Query-Historie sehen | `Query#history` | global |
| `ddl.create` / `ddl.alter` / `ddl.drop` | Objekte anlegen / ändern / löschen. Funktionen und Prozeduren anlegen oder ersetzen (`definition`) braucht zusätzlich `query.run`: der Rumpf ist beliebiges SQL (plpgsql, `EXECUTE`), das keine Abhängigkeiten hinterlässt und mit den Rechten der Rolle läuft (#150) | `DDL#create/alter/drop`, `ERD#script` | object, zusätzlich je `kind` |
| `ddl.action` | Zusatzaktionen (z. B. `TRUNCATE`). Eine Tabelle kopieren braucht zusätzlich `ddl.create` für die neue Tabelle und, mit Zeilen, `data.read` auf der Quelle | `DDL#action` | object, je `kind` |
| `role.manage` | Rollen anlegen/ändern/löschen | `ddl/role` (Serverebene) | server |
| `maintenance.view` | Vacuum-/Index-Status, eingefrorene Tabellen | `Maintenance#status/frozen/indexes/options` | database |
| `maintenance.run` | `VACUUM`, `ANALYZE`, `REINDEX`, Rewrite | `Maintenance#run` | object |
| `monitor.view` | Aktivität, Statistiken, Wraparound, Autovacuum-Settings | `Monitor#stats/wraparound/autovacuum_settings` | server |
| `monitor.cancel` | `pg_cancel_backend` | `Monitor#cancel` (`terminate: false`) | server |
| `monitor.terminate` | `pg_terminate_backend` | `Monitor#cancel` (`terminate: true`) | server |
| `monitor.repair` | Replication-Slot löschen, Prepared Transaction zurückrollen | `Monitor#drop_slot`, `Monitor#rollback_prepared` | server |
| `serverlog.view` | Server-Log lesen | `ServerLog#info/files/block` | server |
| `serverlog.rotate` | Log rotieren | `ServerLog#rotate` | server |
| `terminal.use` | psql im Browser | `Terminal#start` (WebSocket) | server |
| `ai.use` | AI-Assistent (SQL erzeugen, erklären, fixen, optimieren) | `AI#ask`, `AI#settings`, `AI#test` | database |
| `ai.sample_rows` | Beispielzeilen an den AI-Anbieter senden | Option in `AI#save_settings` | database |

Hinweise zu einzelnen Fähigkeiten:

- **`query.run`** ist praktisch „voller Zugriff im Rahmen der PG-Rolle“. Eine
  Variante `query.run_readonly` (Ausführung in `BEGIN READ ONLY … ROLLBACK`)
  ist möglich, aber nur **Komfort, keine Sicherheitsgrenze**: Mehrfach-
  Statements wie `COMMIT; DELETE …` umgehen sie. Wer wirklich nur lesen
  soll, bekommt Zugangsdaten mit reinen `SELECT`-Rechten.
- **`terminal.use`** ist das stärkste Recht: psql führt beliebiges SQL im
  Rahmen der PG-Rolle aus und kann sich mit jeder Datenbank verbinden, auf
  die die Rolle `CONNECT` hat (ein neues Terminal genügt). Deshalb nur auf
  Serverebene vergebbar, nicht je Datenbank; Datenbank-Einschränkung nur über
  `REVOKE CONNECT` in PostgreSQL. Seit #134 läuft psql standardmäßig in
  `bwrap` ohne `/bin/sh` (keine Shell-Escapes), und das Passfile wird nach
  dem Verbinden geleert – das Passwort des Credentials bleibt verborgen.
  Mit `sandbox: none` gilt beides nicht.
- **`ai.use`** überträgt Schema-Informationen an einen externen Anbieter. Der
  Kontext (`Service::AI::Context`) darf nur Objekte enthalten, die der
  Benutzer per `tree.browse` sehen darf.
- **`monitor.view`** zeigt Queries anderer Sitzungen (inkl. Literale), sofern
  die PG-Rolle `pg_read_all_stats` hat.

### 4.2 Globale Schalter bleiben Obergrenze

Effektives Recht = **Konfiguration ∧ Berechtigung**. Ist
`terminal.enabled: 0`, hilft auch `terminal.use` nichts; die Route wird wie
heute gar nicht angelegt.

## 5. Auswertung

### 5.1 Regeln

Eine Regel ist `(gruppe, fähigkeit, scope, effekt)` mit `effekt ∈ {allow, deny}`.
Der Scope ist ein Pfad, dessen hintere Teile leer sein dürfen (= „alles darunter“):

```text
server_id   dbname   schema   object     kind
   3        shop     sales    orders     NULL     → genau diese Tabelle
   3        shop     NULL     NULL       NULL     → ganze DB "shop"
NULL        NULL     NULL     NULL       NULL     → global
```

`object` ist ein Relations-, Funktions- oder Typname, `kind` schränkt
DDL-Rechte auf eine Objektart ein (`ddl.drop` nur für `index`).
Namen dürfen `*` als Platzhalter am Ende enthalten (`tmp_*`), sonst exakte
Übereinstimmung (Groß-/Kleinschreibung wie in PostgreSQL).

### 5.2 Algorithmus

Für eine Anfrage `(benutzer, fähigkeit, ziel)`:

1. `benutzer.disabled` → **verweigert**.
2. `benutzer.is_admin` → **erlaubt** (Admins umgehen App-Rechte, nie PG-Rechte).
3. Alle Regeln aller Gruppen des Benutzers zu dieser Fähigkeit sammeln, deren
   Scope das Ziel einschließt.
4. Die **spezifischste** Regel gewinnt (längster belegter Pfad).
5. Bei gleicher Spezifität gewinnt **deny**.
6. Keine passende Regel → **verweigert** (*default deny*).

Beispiel: Gruppe *Analyst* hat `data.read` allow auf `server 3 / shop`, und
deny auf `server 3 / shop / hr / *`. → alles in `shop` lesbar, außer Schema `hr`.

Ergänzend gilt eine **Ziel-Erreichbarkeit**: Wer ein Objekt nicht via
`tree.browse` sehen darf, darf es auch nicht anderweitig bearbeiten. Die
Prüfung von z. B. `data.write` schließt implizit `tree.browse` mit ein.

### 5.3 Vordefinierte Gruppen

Werden bei der Migration angelegt, sind aber normale, änderbare Gruppen.

| Fähigkeit | Viewer | Analyst | Developer | DBA |
|---|:-:|:-:|:-:|:-:|
| `tree.browse` | ✓ | ✓ | ✓ | ✓ |
| `data.read` |  | ✓ | ✓ | ✓ |
| `data.write` |  |  | ✓ | ✓ |
| `query.run`, `query.history` |  | ✓¹ | ✓ | ✓ |
| `ddl.*` |  |  | ✓² | ✓ |
| `role.manage` |  |  |  | ✓ |
| `maintenance.view` | ✓ |  | ✓ | ✓ |
| `maintenance.run` |  |  |  | ✓ |
| `monitor.view` | ✓ |  | ✓ | ✓ |
| `monitor.cancel` |  |  | ✓ | ✓ |
| `monitor.terminate`, `monitor.repair` |  |  |  | ✓ |
| `serverlog.*` |  |  |  | ✓ |
| `terminal.use` |  |  |  | ✓ |
| `ai.use` |  | ✓ | ✓ | ✓ |

¹ nur sinnvoll mit Read-only-Zugangsdaten (Abschnitt 6).
² z. B. auf Entwicklungsserver begrenzt.

Die Scopes der Tabelle sind Vorschläge; der Admin setzt sie beim Zuweisen
eines Profils (z. B. *Developer* auf `dev-*` global, auf `prod`
nur `tree.browse`).

## 6. Profile und Zugangsdaten je Gruppe

Das ist der Mechanismus, der Objektrechte auch für freies SQL **hart** macht.

```text
Serverprofil "Prod" (host, port, ssl_mode, maintenance_db)
 ├─ Credential "readonly"  → PG-Rolle gs_readonly  (nur SELECT auf sales.*)
 └─ Credential "dba"       → PG-Rolle gs_dba       (Owner, pg_maintain)

Gruppe Analyst  ──► Prod über "readonly"
Gruppe DBA      ──► Prod über "dba"
```

Regeln:

- Nur der Admin legt Profile und Zugangsdaten an, ändert und löscht sie und
  ordnet sie Gruppen zu (`server_access`). Ein Benutzer sieht nur Profile,
  die einer seiner Gruppen zugeordnet sind; alle anderen liefern 404.
- Benutzer sehen Zugangsdaten nie: kein Passwort, kein Login-Name (die
  Profil-Liste zeigt Name, Host, Port, Datenbank). `GET /api/connections`
  wird für Nicht-Admins zur reinen Lese-Liste; `POST/PUT/DELETE
  /connections` und `/connections/test` wandern nach `/api/admin/servers`.
- Ein gespeichertes Passwort geht nur an den Server, für den es eingegeben
  wurde: Ändern sich Host, Port oder SSL-Modus, müssen alle Passwörter des
  Profils neu eingegeben oder entfernt werden, auch beim Verbindungstest (#12).
- Ist ein Benutzer über mehrere Gruppen auf demselben Profil berechtigt, hat
  jede Zuordnung eine **Priorität**; die höchste gewinnt. Kein stilles
  Mischen von Rechten zweier PG-Rollen. Bei gleicher Priorität gewinnt die
  Zuordnung mit der niedrigeren Gruppen-ID (deterministisch); die Admin-UI
  warnt vor solchen Gleichständen.
- Jedes Profil hat genau ein **Standard-Credential**. Admins verbinden damit,
  sofern sie nicht über eine Gruppe ein anderes zugeordnet bekommen.
- Der Pool-Schlüssel in `Service::ConnMgr` wird
  `session_id + server_id + credential_id + dbname`.

### 6.1 Spalten- und Zeilenrechte

Werden **ausschließlich in PostgreSQL** gelöst, nicht in der App:

- Spalten: `GRANT SELECT (id, name) ON hr.employees TO gs_readonly` oder eine
  View ohne die sensiblen Spalten.
- Zeilen: Row-Level Security (`CREATE POLICY …`).

Die App muss dafür nur sauber mit Rechtefehlern umgehen: SQLSTATE `42501`
(`insufficient_privilege`) wird überall als **403** mit der PostgreSQL-Meldung
in `detail` beantwortet. Das Grid lädt Tabellen, auf die nur Spaltenrechte
bestehen, mit der Liste der lesbaren Spalten (aus
`has_column_privilege(…, 'SELECT')`) statt `SELECT *`, und bietet Inline-Edit
nur für Spalten mit `UPDATE`-Recht an.

Empfehlung für PostgreSQL ≥ 16: je Gruppe eine NOLOGIN-Gruppenrolle mit den
Grants, darunter eine LOGIN-Rolle für Gagnastjori. Für Maintenance ohne
Superuser: `pg_maintain` (PG 17), für Monitor: `pg_monitor`, für das Log:
`pg_read_server_files` bzw. `GRANT EXECUTE ON FUNCTION pg_ls_logdir()`.

## 7. Durchsetzung im Backend

### 7.1 Routen deklarieren ihre Fähigkeit

Jede Route bekommt die Fähigkeit als Default im Stash:

```perl
$dbr->post('/maintenance/:command' => [...])
    ->to('Maintenance#run', 'perm' => 'maintenance.run')->name('maintenance_run');
```

Unter `Auth#require_login` hängt ein zweites `under` (`Authz#check`):

1. Liest `perm` aus dem Stash. **Fehlt sie → 403** (default deny; ein Test
   prüft, dass jede Route unter `/api` außer Login/Health/Me eine `perm` hat).
2. Baut das Ziel aus den Captures (`conn_id`, `dbname`, `schema`, `table`).
3. Prüft über den Helper `$c->authorize($perm, \%ziel)`.

Ziele, die erst im JSON-Body stehen (DDL-Target, Maintenance-Tabellenliste,
`terminate`-Flag, DDL-`kind`), prüft der Controller selbst mit demselben
Helper, bevor SQL gebaut wird. Mehrfachziele (Maintenance über mehrere
Tabellen) werden alle geprüft; ein verbotenes Ziel lässt die ganze Anfrage
scheitern.

Die Abfrage einer angelegten oder geänderten View bzw. Materialized View
liest weitere Objekte, die nicht als Feld im Body stehen. Diese Relationen
ermittelt `Controller::DDL` direkt nach dem Statement, das die View definiert,
aus `pg_depend` der `_RETURN`-Regel (`Service::DDL::View::view_sources_p`).
Eine Materialized View wird dafür immer `WITH NO DATA` angelegt und erst nach
der Prüfung mit `REFRESH` gefüllt: Ihre Abfrage liefe sonst schon vorher, und
eine Fehlermeldung könnte Werte zeigen (#21).
Jede muss sichtbar sein (404) und `data.read` haben (403), sonst wird
zurückgerollt (#149). Gezählt werden nur direkt gelesene Relationen: Eine
sichtbare, lesbare View darf der Benutzer weiterverwenden, auch wenn sie
selbst Verborgenes liest.

Funktionen, die die Abfrage aufruft (`pg_depend` auf `pg_proc`, ohne
`pg_catalog` und `information_schema`), müssen ebenfalls sichtbar sein (404).
Ihre Rümpfe prüft die App nicht: `plpgsql` und `LANGUAGE sql` ohne
`BEGIN ATOMIC` hinterlassen keine Abhängigkeiten, `EXECUTE` ist dynamisch.
Deshalb braucht das Anlegen oder Ersetzen einer Funktion oder Prozedur
zusätzlich `query.run` (#150). Weitere Stellen, an denen Code hinterlegt wird,
nennen keine Relationen: Spalten-`DEFAULT`, `CHECK`, Index-Ausdrücke und
Trigger-`WHEN` erlauben keine Unterabfragen, ein Trigger verweist nur auf eine
Funktion.

Funktionen, die als Text übergebenes SQL ausführen oder eine so benannte
Tabelle lesen (`query_to_xml`, `table_to_xml`, `ts_stat`, `ts_rewrite` mit
Text, `crosstab`, `dblink` …), hinterlassen ebenfalls keine Abhängigkeit auf
das Gelesene, eingebaute Funktionen auch keine auf sich selbst. Eine View, die
eine davon aufruft, braucht deshalb `query.run` (#5). Gesucht werden sie in der
gespeicherten Abfrage (`pg_rewrite.ev_action`) nach ihrem C-Symbol
(`@RUNS_TEXT` in `Service::DDL::RunsText`), weil sich Name und Schema mit
`ddl.alter` ändern lassen. Die Liste nennt die bekannten Funktionen; andere
Erweiterungen mit solchen Funktionen gehören in ein ausgeblendetes Schema.

Für Ausdrücke (`DEFAULT`, `CHECK`, `USING`, Index, Trigger-`WHEN`, Domains) gilt
dasselbe (#20), geprüft wird aber vor der ersten Anweisung: `ADD COLUMN` wertet
den Default sofort aus, und schon eine Fehlermeldung kann Werte zeigen.
`check_expression` sammelt die Namen aller Aufrufe, `called_runs_text_p` fragt
die Datenbank, ob eine Funktion dieses Namens (egal in welchem Schema) eines der
C-Symbole hat. Im Zweifel wird abgelehnt: auch `ts_rewrite` mit drei Argumenten
braucht in einem Ausdruck `query.run`, und ein Funktionsname in der Schreibweise
`U&"…"` ist ungültig (422).

Funktionen, die ein Ausdruck aufruft, müssen wie bei Views sichtbar sein (404,
#23). Ohne Schema zählt jede Funktion dieses Namens im `search_path`, außer sie
gehört einer Erweiterung und überlädt eine eingebaute (`citext`: `replace` …).
Geprüft wird vor jeder Anweisung, weil ein Ausdruck den `search_path` für die
nächste ändern kann (`set_config`). Nur Aufrufe mit Namen werden erkannt,
Operatoren, Casts und die Schreibweise `zeile.funktion` nicht.

Andere Ausdrücke und View-Abfragen brauchen kein `query.run`. DBD::Pg schickt DDL mit
`PQexec`, das alle Anweisungen eines Textes ausführt; dass es bei einer bleibt,
stellt allein die Prüfung vor dem Senden sicher (`check_expression`,
`check_query`). Sie folgt den lexikalischen Regeln von PostgreSQL
(`Service::SQLScript::sql_lexer`); damit der Server den Text ebenso liest, setzt
`ConnMgr::read_sql_as_checked` auf jeder Verbindung
`standard_conforming_strings = on` und schaltet das Entfernen von Backslashes in
DBD::Pg ab.

Antwort bei Verweigerung (wie Abschnitt 6 der CLAUDE.md):

```json
{ "error": "Permission denied", "detail": "maintenance.run on shop.sales.orders", "permission": "maintenance.run" }
```

HTTP **403**. Für Objekte, die der Benutzer nicht einmal sehen darf
(`tree.browse` fehlt), **404** – verrät nicht, dass es sie gibt.

### 7.2 Filtern statt verbieten

Listen-Endpunkte (`Tree#databases`, `Tree#schemas`, `Tree#relations`, …,
`ERD#diagram`, AI-Kontext) filtern das Ergebnis nach `tree.browse`. Der
Filter läuft in Perl nach der Katalogabfrage; für große Kataloge optional als
`WHERE nspname = ANY($1)` mit vorberechneter Liste erlaubter Namen.

`Monitor#stats` filtert `pg_stat_activity` optional auf Datenbanken, die der
Benutzer sehen darf.

### 7.3 Service `Gagnastjori::Service::Authz`

- `can($user, $perm, \%ziel)` → bool
- `effective($user, $server_id)` → Hash aller Fähigkeiten mit Scope, fürs
  Frontend
- `servers_for($user)` → zugeordnete Profile (Admin: alle)
- `credential_for($user, $server_id)` → Credential-ID oder undef (kein
  Zugriff)
- Lädt Regeln pro Request einmal aus SQLite (eine Abfrage, im Stash
  gecacht). Kein prozessweiter Cache – Änderungen wirken sofort.

Laufende Terminals und Pools eines Benutzers werden beendet, wenn ein Admin
seine Gruppen, Rechte oder Zugangsdaten ändert (wie heute bei
Profiländerungen). Bei Änderungen auf der Kommandozeile (anderer Prozess)
prüft der Webprozess laufende Terminals alle 10 Sekunden und beendet sie, wenn
`terminal.use`, das Profil oder die Verbindung nicht mehr dieselben sind.

## 8. Frontend

- `GET /api/me` liefert zusätzlich `is_admin` und `permissions`: die
  Fähigkeiten, die der Benutzer *irgendwo* hat (mindestens eine
  allow-Regel, nicht nur global verboten), begrenzt durch die globalen
  Schalter. Die bisherigen Felder `terminal`, `ai`, `server_log` werden
  daraus abgeleitet.
- `GET /api/connections/:id/permissions` liefert die Fähigkeiten für ein
  Profil inkl. Scopes; `tree.js`, `contextmenu.js`, `workspace.js` blenden
  danach Menüpunkte und Buttons aus (Terminal, Maintenance, Drop, Inline-Edit
  im Grid usw.).
- Ausblenden ist **nur Komfort**. Jede Prüfung passiert im Backend; eine 403
  zeigt eine verständliche Meldung (`toast.js`).
- `connections.js`: Anlegen/Bearbeiten/Löschen von Profilen nur noch für
  Admins sichtbar; Nicht-Admins sehen ihre zugeordneten Profile nur zum
  Verbinden.
- Neuer Admin-Bereich (`public/js/admin.js`): Benutzer, Gruppen,
  Rechte-Editor (Baum-Auswahl des Scopes, allow/deny), Profile mit
  Credentials und Gruppen-Zuordnung.

## 9. Datenmodell (Migration 9, SQLite)

```sql
ALTER TABLE users ADD COLUMN is_admin INTEGER NOT NULL DEFAULT 0 CHECK (is_admin IN (0, 1));
ALTER TABLE users ADD COLUMN disabled INTEGER NOT NULL DEFAULT 0 CHECK (disabled IN (0, 1));

CREATE TABLE groups (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  name        TEXT NOT NULL UNIQUE COLLATE NOCASE,
  description TEXT
);

CREATE TABLE user_groups (
  user_id  INTEGER NOT NULL REFERENCES users (id)  ON DELETE CASCADE,
  group_id INTEGER NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
  PRIMARY KEY (user_id, group_id)
);

-- servers wird neu angelegt (SQLite kann Spalten nicht ändern/entfernen):
-- user_id entfällt (Profile gehören niemandem, created_by nur zur Info),
-- username/encrypted_password wandern nach server_credentials.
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

CREATE TABLE server_credentials (
  id                 INTEGER PRIMARY KEY AUTOINCREMENT,
  server_id          INTEGER NOT NULL REFERENCES servers (id) ON DELETE CASCADE,
  name               TEXT    NOT NULL,
  username           TEXT    NOT NULL,
  encrypted_password TEXT,               -- AES-GCM, Kontext "server:<id>:cred:<id>"
  is_default         INTEGER NOT NULL DEFAULT 0 CHECK (is_default IN (0, 1)),
  UNIQUE (server_id, name)
);
CREATE UNIQUE INDEX server_credentials_default_idx
  ON server_credentials (server_id) WHERE is_default = 1;

CREATE TABLE server_access (
  group_id      INTEGER NOT NULL REFERENCES groups (id)  ON DELETE CASCADE,
  server_id     INTEGER NOT NULL REFERENCES servers (id) ON DELETE CASCADE,
  credential_id INTEGER NOT NULL REFERENCES server_credentials (id) ON DELETE CASCADE,
  priority      INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (group_id, server_id)
);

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
  -- tiefere Ebene nur mit gesetzter höherer Ebene
  CHECK (dbname IS NULL OR server_id IS NOT NULL),
  CHECK (schema IS NULL OR dbname    IS NOT NULL),
  CHECK (object IS NULL OR schema    IS NOT NULL)
);
CREATE INDEX permissions_group_idx ON permissions (group_id, capability);

CREATE TABLE audit_log (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  user_id    INTEGER REFERENCES users (id) ON DELETE SET NULL,
  action     TEXT NOT NULL,      -- z. B. "denied", "terminal.start", "admin.grant"
  capability TEXT,
  target     TEXT,               -- JSON des Ziels
  at         TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);
```

Die Capability-Namen werden im Code (`Service::Authz`) als feste Liste
geführt; unbekannte Namen weist die Admin-API mit 422 ab.

## 10. Migration & Rückwärtskompatibilität

- **Bestehende Benutzer werden Admin** (`is_admin = 1`). So ändert sich für
  heutige Installationen nach dem Update nichts. Die Release-Notes weisen
  darauf hin, Admin-Rechte danach gezielt zu entziehen.
- **Bestehende Profile** werden zu normalen Profilen: Login und Passwort
  werden das Standard-Credential `default`. Das Passwort muss dabei neu
  verschlüsselt werden, weil sich der AES-GCM-Kontext ändert – die Migration
  läuft daher in Perl (nach der SQL-Migration), nicht als reines SQL.
- **Namenskonflikte:** Profilnamen waren nur je Benutzer eindeutig, jetzt
  global. Doppelte Namen bekommen den Benutzernamen angehängt
  (`Prod (alice)`).
- `created_by` übernimmt den bisherigen Besitzer. `erd_layouts` und
  `query_history` bleiben je Benutzer und verweisen weiter auf `server_id`.
- Neue Benutzer: ohne Admin, Mitglied der Gruppe aus
  `permissions.default_group` (Konfiguration; Standard: keine Gruppe = nur
  Login, sieht keine Profile). Ausnahme: Gibt es keinen aktiven Admin, wird
  der neu angelegte Benutzer Admin – eine frische Installation sperrt sich
  so nicht aus.
- Ab Phase 1 verwalten nur Admins Serverprofile (`app.admin`). Nicht-Admins
  sehen bis Phase 2 nur eigene, früher angelegte Profile; Phase 1 und 2
  sollten daher im selben Release ausgeliefert werden.
- Umsetzung Phase 2: Die Migration baut `servers`, `query_history`,
  `erd_layouts` und `permissions` neu auf (neue Tabellen zuerst, dann
  umbenennen), damit beim Löschen der alten Tabelle keine
  Fremdschlüssel-Kaskade Daten löscht. Ein Profil ohne Credential ist für
  niemanden nutzbar (400 „No login for this server“).

## 11. Verwaltung

API (alle `app.admin`, CSRF wie gehabt):

```text
GET/POST          /api/admin/users              PUT/DELETE /api/admin/users/:id
PUT               /api/admin/users/:id/groups
GET/POST          /api/admin/groups             PUT/DELETE /api/admin/groups/:id
GET/PUT           /api/admin/groups/:id/permissions
GET/POST          /api/admin/servers            PUT/DELETE /api/admin/servers/:id
POST              /api/admin/servers/test       (bisher /connections/test)
GET/POST/DELETE   /api/admin/servers/:id/credentials
PUT               /api/admin/servers/:id/access  (Gruppe → Credential, Priorität)
GET               /api/admin/audit
```

CLI (für den Bootstrap ohne UI):

```sh
bin/gagnastjori user add NAME [--admin] [--group Analyst]
bin/gagnastjori user admin NAME on|off
bin/gagnastjori user disable NAME
bin/gagnastjori group list | add NAME | delete NAME
bin/gagnastjori group grant  Analyst data.read --server Prod --db shop
bin/gagnastjori group deny   Analyst data.read --server Prod --db shop --schema hr
bin/gagnastjori server list | add NAME --host H [--port P] [--db D] [--ssl-mode M]
bin/gagnastjori server credential add Prod readonly --login gs_readonly [--default]   # fragt Passwort
bin/gagnastjori server assign Prod Analyst --credential readonly [--priority 10]
bin/gagnastjori user can NAME maintenance.run --server Prod --db shop   # Diagnose
```

Schutzregeln: der letzte aktive Admin kann sich weder Admin entziehen noch
deaktivieren oder löschen.

## 12. Protokollierung

In `audit_log` (und `app->log`):

- jede Verweigerung (403) mit Fähigkeit und Ziel,
- Terminal-Start, `pg_terminate_backend`, `monitor.repair`, `DROP`/`TRUNCATE`,
  Maintenance-Läufe,
- jede Änderung an Benutzern, Gruppen, Rechten, Zugangsdaten.

Nicht protokolliert werden SQL-Texte (die stehen in der Query-Historie des
Benutzers) und niemals Passwörter.

## 13. Umsetzung in Phasen

1. **Funktionsrechte global** – `is_admin`, `disabled`, Gruppen, Regeln
   (allow/deny) nur mit Scope global; `perm` an allen Routen, `Authz#check`,
   `/api/me`, Frontend blendet aus. Liefert sofort „Terminal ja/nein,
   Maintenance ja/nein“.
2. **Admin-verwaltete Profile + Zugangsdaten je Gruppe** – Umbau `servers`,
   `server_credentials`, `server_access`, Migration in Perl, Profilverwaltung
   nach `/api/admin/servers`. Macht Objektrechte für freies SQL hart.
3. **Scopes Server/Datenbank** – Regeln mit `server_id`/`dbname`, Filter im
   Objektbaum.
   Umsetzung: Eine Datenbank ist sichtbar, wenn `tree.browse` auf ihr oder
   auf etwas in ihr erlaubt ist (`Authz::visible`); unsichtbare liefern auf
   allen Routen unter `/db/:dbname` 404, noch vor der Fähigkeit der Route –
   außer bei Fähigkeiten mit Scope global/Server (Terminal, `monitor.repair`,
   `query.history`), die die Datenbank nur zum Verbinden nutzen.
   Routen ohne Serverprofil (AI-Einstellungen) gelten als erlaubt, wenn die
   Fähigkeit irgendwo erlaubt ist. Die feinste Ebene je Fähigkeit (Spalte
   *Scope* in 4.1) prüft die CLI beim Vergeben.
4. **Scopes Schema/Objekt + DDL-`kind`** – feingranulare Rechte, Prüfung
   der Body-Ziele in DDL/Maintenance/TableData, AI-Kontext filtern;
   `42501` → 403, Grid mit Spaltenrechten (Abschnitt 6.1).
   Umsetzung: Sichtbarkeit gilt je Ebene (`Authz::hidden` → 404 „Database/
   Schema/Object not found“). Routen mit Objekt-Fähigkeiten prüfen auf
   Routenebene nur „irgendwo darin erlaubt“; die Controller prüfen jedes
   Objekt aus dem Body exakt. Das Rechte-Ziel stammt nur aus Feldern, die
   das SQL nutzt (Spalte, Constraint, Trigger → Tabelle; Index → Name, beim
   Anlegen die Tabelle; Datenbank-DDL → `dbname`; Erweiterung → die Datenbank
   selbst, dazu das angegebene Zielschema), damit kein mitgeschicktes
   Feld eine Prüfung umlenkt. Ein vorhandener Index braucht das Recht auf
   seinen Namen und auf seine Tabelle (aus dem Katalog,
   `DDL::Index::owning_table_p`). Worauf ein Statement sonst verweist, wird
   ebenso geprüft: Zieltabelle eines Fremdschlüssels (sichtbar und
   `data.read`, denn der Schlüssel verrät vorhandene Werte), auch beim
   Kopieren einer Tabelle, und die Funktion eines Triggers (sichtbar).
   Die Vorlage einer neuen Datenbank wird ganz kopiert, und für die Kopie
   gelten Regeln mit dem alten Namen nicht mehr. Sie braucht deshalb
   `tree.browse` und `data.read` auf der ganzen Datenbank ohne Verbot darin
   (`Authz::allowed_throughout`); `template0` und `template1` sind frei (#32).
   Regeln gelten für Namen. Umbenennen und Verschieben darf dem Benutzer
   deshalb kein Recht geben, das ihm jetzt fehlt (403, #36), weder am Objekt
   noch an etwas darin (Datenbank, Schema, Erweiterung). `Authz::gained`
   vergleicht beide Orte für alle Rechte und alle Namen, die die Regeln
   unterscheiden, ohne zu wissen, welche Objekte es gibt. Weniger Rechte am
   neuen Ort sind erlaubt.
   Namen aus dem Katalog in Antworten (Auswahllisten, Abhängigkeiten,
   Constraint- und Trigger-Definitionen, Monitor) laufen durch dieselbe
   Sichtbarkeit (`visible_places`, `Service::DDL::Visible`): Unsichtbares wird
   nicht genannt, in Abhängigkeitslisten aber gezählt, weil `CASCADE` es
   trotzdem löscht. Die Tabelle, der eine Sequenz zugeordnet wird, muss
   sichtbar sein (#34). Auch Fehlermeldungen von PostgreSQL zu DDL,
   Datenänderungen und Wartung (`visible_error_p`, #39) nennen
   andere Objekte, im `detail` (abhängige Objekte), im `hint` und in der
   Meldung selbst, in der Sprache des Servers. `Visible::hide_names_p` sucht
   deshalb nach den Namen aus dem Katalog statt nach dem Wortlaut (#33):
   Zeilen mit unsichtbaren Namen entfallen und werden gezählt, eine solche
   Meldung wird samt `detail` ersetzt, auch im Abfrageverlauf. Was die
   Anfrage selbst nennt (SQL, Werte), bleibt stehen: Sonst verriete das
   Weglassen, welche verborgenen Namen es gibt. Abbrechen und Beenden geht nur
   bei Sitzungen, die der Monitor dem Benutzer zeigt, sonst 404 (#10). Meldungen
   der Wartung mit `VERBOSE` entfallen ganz, wenn sie Unsichtbares nennen, auch
   einen Index oder die TOAST-Tabelle, und werden gezählt (`visible_notices_p`, #41). SQL-Texte von Benutzern (View-Abfragen, Defaults, laufende
   Abfragen) werden nicht durchsucht.
   Umbenennen/Verschieben prüft auch den neuen Ort. Maintenance über ein Schema läuft nur auf den erlaubten Tabellen,
   eine explizite Liste scheitert an der ersten verbotenen.
5. **Admin-UI und Audit-Ansicht.**
   Umsetzung: `Controller::Admin` (`/api/admin/users`, `/groups`,
   `/groups/:id/permissions`, `/audit`), `public/js/admin.js` (Tab
   „Verwaltung“). Der Rechte-Editor bietet Namen aus dem Katalog des Servers
   als Vorschläge an (Freitext und `*` bleiben möglich). Privilegierte
   Aktionen nach Abschnitt 12 werden jetzt protokolliert.

Tests je Phase: Route-Inventar-Test (jede Route hat `perm`), Matrix-Tests je
Fähigkeit (allow/deny/spezifischer/gleich spezifisch), 404-statt-403 für
unsichtbare Objekte, Online-Tests mit Read-only-Credential gegen
`TEST_ONLINE`.

## 14. Entscheidungen

1. **Profile verwaltet nur der Admin** und weist sie Gruppen zu; keine
   persönlichen Profile (Abschnitt 6).
2. **allow und deny**, spezifischste Regel gewinnt, bei Gleichstand deny
   (Abschnitt 5).
3. **Spalten- und Zeilenrechte nur in PostgreSQL** (Grants, Views, RLS;
   Abschnitt 6.1).
4. **Keine externen Gruppen** (LDAP/OIDC); Gruppen werden nur in der App
   gepflegt.

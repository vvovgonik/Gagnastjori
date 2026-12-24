package Gagnastjori::Service::Inspector;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;

use Gagnastjori::Exception;

# Catalog queries for the object tree, targeting PostgreSQL 14+.
# Every method takes a Mojo::Pg::Database and returns a promise resolving
# to an array of hashes. Names are always passed as bind values.

my $MAX_INDEX_OVERVIEW     = 1000;
my $MAX_MAINTENANCE_STATUS = 2000;

# Counters of pg_stat_all_tables shown in the maintenance status; columns the
# server version lacks (total_*_time before 18) are left out
my @TABLE_STATS = qw(
    n_live_tup n_dead_tup n_mod_since_analyze n_ins_since_vacuum
    last_vacuum last_autovacuum last_analyze last_autoanalyze
    vacuum_count autovacuum_count analyze_count autoanalyze_count
    total_vacuum_time total_autovacuum_time total_analyze_time total_autoanalyze_time
);

my $SQL_DATABASES = <<~'SQL';
  SELECT d.oid,
         d.datname AS name,
         pg_catalog.pg_get_userbyid(d.datdba) AS owner,
         pg_catalog.pg_encoding_to_char(d.encoding) AS encoding,
         d.datallowconn AS allow_connections,
         pg_catalog.has_database_privilege(d.datname, 'CONNECT') AS can_connect,
         CASE WHEN pg_catalog.has_database_privilege(d.datname, 'CONNECT')
              THEN pg_catalog.pg_database_size(d.oid) END AS size_bytes,
         pg_catalog.shobj_description(d.oid, 'pg_database') AS comment,
         pg_catalog.age(d.datfrozenxid) AS xid_age,
         pg_catalog.mxid_age(d.datminmxid) AS mxid_age,
         (SELECT jsonb_object_agg(name, setting) FROM pg_catalog.pg_settings
           WHERE name IN ('autovacuum_freeze_max_age', 'autovacuum_multixact_freeze_max_age',
                          'vacuum_failsafe_age', 'vacuum_multixact_failsafe_age')) AS wraparound_settings
    FROM pg_catalog.pg_database d
   WHERE NOT d.datistemplate
   ORDER BY d.datname
  SQL

my $SQL_ROLES = <<~'SQL';
  SELECT r.rolname AS name,
         r.rolcanlogin AS can_login,
         r.rolsuper AS is_superuser,
         r.rolconnlimit AS connection_limit,
         CASE WHEN r.rolvaliduntil = 'infinity' THEN NULL ELSE r.rolvaliduntil::text END AS valid_until,
         ARRAY(SELECT DISTINCT g.rolname FROM pg_catalog.pg_auth_members m
                 JOIN pg_catalog.pg_roles g ON g.oid = m.roleid
                WHERE m.member = r.oid ORDER BY 1) AS member_of,
         r.rolname IN (current_user, session_user) AS is_current,
         pg_catalog.shobj_description(r.oid, 'pg_authid') AS comment
    FROM pg_catalog.pg_roles r
   WHERE r.rolname !~ '^pg_'
   ORDER BY r.rolname
  SQL

my $SQL_SCHEMAS = <<~'SQL';
  SELECT n.oid,
         s.schema_name AS name,
         s.schema_owner AS owner,
         (s.schema_name IN ('pg_catalog', 'information_schema')) AS is_system,
         pg_catalog.obj_description(n.oid, 'pg_namespace') AS comment
    FROM information_schema.schemata s
    JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name
   WHERE s.schema_name <> 'pg_toast'
     AND s.schema_name NOT LIKE 'pg\_temp\_%'
     AND s.schema_name NOT LIKE 'pg\_toast\_temp\_%'
   ORDER BY (s.schema_name IN ('pg_catalog', 'information_schema')), s.schema_name
  SQL

# Partitions are listed below their parent, not in the schema. Sequences
# (relkind S) come along: the tree shows them in a folder of their own.
my $SQL_RELATIONS = <<~'SQL';
  SELECT c.oid,
         c.relname AS name,
         c.relkind AS relkind,
         CASE c.relkind
           WHEN 'r' THEN 'table'
           WHEN 'p' THEN 'partitioned_table'
           WHEN 'v' THEN 'view'
           WHEN 'm' THEN 'materialized_view'
           WHEN 'S' THEN 'sequence'
         END AS kind,
         pg_catalog.pg_get_userbyid(c.relowner) AS owner,
         CASE WHEN c.reltuples < 0 OR c.relkind = 'S' THEN NULL ELSE c.reltuples::bigint END AS estimated_rows,
         pg_catalog.pg_total_relation_size(c.oid) AS total_bytes,
         pg_catalog.obj_description(c.oid, 'pg_class') AS comment
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = $1
     AND c.relkind IN ('r', 'p', 'v', 'm', 'S')
     AND NOT c.relispartition
   ORDER BY c.relname
  SQL

my $SQL_PARTITIONS = <<~'SQL';
  SELECT c.oid,
         c.relname AS name,
         n.nspname AS schema,
         c.relkind AS relkind,
         CASE c.relkind WHEN 'p' THEN 'partitioned_table' ELSE 'table' END AS kind,
         pg_catalog.pg_get_expr(c.relpartbound, c.oid) AS partition_bound,
         CASE WHEN c.reltuples < 0 THEN NULL ELSE c.reltuples::bigint END AS estimated_rows,
         pg_catalog.pg_total_relation_size(c.oid) AS total_bytes
    FROM pg_catalog.pg_inherits i
    JOIN pg_catalog.pg_class c ON c.oid = i.inhrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE i.inhparent = $1
   ORDER BY c.relname
  SQL

my $SQL_COLUMNS = <<~'SQL';
  SELECT c.column_name AS name,
         c.ordinal_position::int AS position,
         pg_catalog.format_type(a.atttypid, a.atttypmod) AS data_type,
         c.udt_name,
         (c.is_nullable = 'YES') AS nullable,
         c.column_default AS default_value,
         (c.is_identity = 'YES') AS is_identity,
         (c.is_generated = 'ALWAYS') AS is_generated,
         COALESCE(pk.is_pk, false) AS is_primary_key,
         pg_catalog.col_description(a.attrelid, a.attnum) AS comment
    FROM information_schema.columns c
    JOIN pg_catalog.pg_attribute a
      ON a.attrelid = $1 AND a.attname = c.column_name AND NOT a.attisdropped
    LEFT JOIN LATERAL (
      SELECT true AS is_pk
        FROM pg_catalog.pg_index i
       WHERE i.indrelid = a.attrelid AND i.indisprimary AND a.attnum = ANY (i.indkey)
    ) pk ON true
   WHERE c.table_schema = $2 AND c.table_name = $3
   ORDER BY c.ordinal_position
  SQL

my $SQL_INDEXES = <<~'SQL';
  SELECT i.indexname AS name,
         i.indexdef AS definition,
         i.tablespace,
         x.indisunique AS is_unique,
         x.indisprimary AS is_primary,
         x.indisvalid AS is_valid,
         (NOT x.indisvalid AND i.indexname ~ '_cc(new|old)[0-9]*$') AS is_leftover,
         x.indisclustered AS is_clustered,
         am.amname AS method,
         pg_catalog.pg_relation_size(ic.oid) AS size_bytes
    FROM pg_catalog.pg_indexes i
    JOIN pg_catalog.pg_namespace n ON n.nspname = i.schemaname
    JOIN pg_catalog.pg_class ic ON ic.relname = i.indexname AND ic.relnamespace = n.oid
    JOIN pg_catalog.pg_index x ON x.indexrelid = ic.oid
    JOIN pg_catalog.pg_am am ON am.oid = ic.relam
   WHERE i.schemaname = $1 AND i.tablename = $2
   ORDER BY x.indisprimary DESC, i.indexname
  SQL

# Indexes of a schema ($1) or of all user schemas ($1 NULL), there also the
# invalid indexes of pg_toast (left by a failed REINDEX TABLE CONCURRENTLY).
# Leftovers: invalid indexes named ..._ccnew / ..._ccold of a failed
# REINDEX CONCURRENTLY; scans since the last statistics reset.
my $SQL_INDEX_OVERVIEW = <<~'SQL';
  SELECT n.nspname AS schema,
         tc.relname AS table,
         ic.relname AS name,
         am.amname AS method,
         pg_catalog.pg_get_indexdef(ic.oid) AS definition,
         pg_catalog.pg_relation_size(ic.oid) AS size_bytes,
         s.idx_scan AS scans,
         x.indisvalid AS is_valid,
         (NOT x.indisvalid AND ic.relname ~ '_cc(new|old)[0-9]*$') AS is_leftover,
         x.indisunique AS is_unique,
         x.indisprimary AS is_primary,
         (ic.relkind = 'I') AS is_partitioned,
         EXISTS (SELECT 1 FROM pg_catalog.pg_constraint con WHERE con.conindid = ic.oid AND con.contype IN ('p', 'u', 'x')) AS has_constraint
    FROM pg_catalog.pg_index x
    JOIN pg_catalog.pg_class ic ON ic.oid = x.indexrelid
    JOIN pg_catalog.pg_class tc ON tc.oid = x.indrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = ic.relnamespace
    JOIN pg_catalog.pg_am am ON am.oid = ic.relam
    LEFT JOIN pg_catalog.pg_stat_all_indexes s ON s.indexrelid = ic.oid
   WHERE CASE WHEN $1::text IS NULL
              THEN (n.nspname !~ '^pg_' AND n.nspname <> 'information_schema')
                   OR (n.nspname = 'pg_toast' AND NOT x.indisvalid)
              ELSE n.nspname = $1
         END
   ORDER BY x.indisvalid, pg_catalog.pg_relation_size(ic.oid) DESC, n.nspname, ic.relname
   LIMIT $2
  SQL

# Tables, partitioned tables, materialized views and foreign tables of a
# schema ($1) or of all user schemas ($1 NULL) with their statistics
# (to_jsonb: the columns differ between server versions)
my $SQL_MAINTENANCE_STATUS = <<~'SQL';
  SELECT n.nspname AS schema,
         c.relname AS name,
         CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned_table'
                        WHEN 'm' THEN 'materialized_view' ELSE 'foreign_table' END AS kind,
         pg_catalog.pg_total_relation_size(c.oid) AS size_bytes,
         c.reltuples::float8 AS reltuples,
         c.relpages,
         (to_jsonb(c) ->> 'relallfrozen')::int AS relallfrozen,
         c.reloptions,
         CASE WHEN c.relkind IN ('r', 'm') THEN pg_catalog.age(c.relfrozenxid) END AS xid_age,
         CASE WHEN c.relkind IN ('r', 'm') THEN pg_catalog.mxid_age(c.relminmxid) END AS mxid_age,
         to_jsonb(s) AS stats
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_catalog.pg_stat_all_tables s ON s.relid = c.oid
   WHERE c.relkind IN ('r', 'p', 'm', 'f')
     AND c.relpersistence <> 't'
     AND CASE WHEN $1::text IS NULL
              THEN n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
              ELSE n.nspname = $1
         END
   ORDER BY n.nspname, c.relname
   LIMIT $2
  SQL

# Tables with the oldest unfrozen XIDs (the TOAST table counts too) - the
# ones autovacuum has to freeze first; on equal age the larger ones (they
# take longer)
my $SQL_FROZEN = <<~'SQL';
  SELECT n.nspname AS schema,
         c.relname AS name,
         CASE c.relkind WHEN 'm' THEN 'materialized_view' ELSE 'table' END AS kind,
         greatest(pg_catalog.age(c.relfrozenxid), pg_catalog.age(t.relfrozenxid)) AS xid_age,
         greatest(pg_catalog.mxid_age(c.relminmxid), pg_catalog.mxid_age(t.relminmxid)) AS mxid_age,
         pg_catalog.pg_total_relation_size(c.oid) AS size_bytes,
         c.reloptions,
         s.last_vacuum,
         s.last_autovacuum
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_catalog.pg_class t ON t.oid = c.reltoastrelid
    LEFT JOIN pg_catalog.pg_stat_all_tables s ON s.relid = c.oid
   WHERE c.relkind IN ('r', 'm') AND c.relpersistence <> 't'
   ORDER BY 4 DESC, 5 DESC, 6 DESC, n.nspname, c.relname
   LIMIT $1
  SQL

my $SQL_MAINTENANCE_SETTINGS = <<~'SQL';
  SELECT (SELECT jsonb_object_agg(name, setting) FROM pg_catalog.pg_settings WHERE name = ANY ($1)) AS settings,
         (SELECT stats_reset FROM pg_catalog.pg_stat_database WHERE datname = current_database()) AS stats_reset,
         ARRAY(SELECT attname::text FROM pg_catalog.pg_attribute
                WHERE attrelid = 'pg_catalog.pg_stat_all_tables'::regclass AND attnum > 0) AS stats_columns
  SQL

# PostgreSQL 18+ also stores NOT NULL constraints (contype 'n').
my $SQL_CONSTRAINTS = <<~'SQL';
  SELECT con.conname AS name,
         CASE con.contype
           WHEN 'p' THEN 'primary_key'
           WHEN 'u' THEN 'unique'
           WHEN 'f' THEN 'foreign_key'
           WHEN 'c' THEN 'check'
           WHEN 'x' THEN 'exclusion'
           WHEN 't' THEN 'trigger'
           WHEN 'n' THEN 'not_null'
           ELSE con.contype::text
         END AS kind,
         pg_catalog.pg_get_constraintdef(con.oid, true) AS definition,
         CASE WHEN con.contype = 'f' THEN con.confrelid::regclass::text END AS references_table,
         rn.nspname AS ref_schema,
         r.relname AS ref_name,
         con.condeferrable AS deferrable,
         con.condeferred AS deferred,
         con.convalidated AS validated,
         pg_catalog.obj_description(con.oid, 'pg_constraint') AS comment
    FROM pg_catalog.pg_constraint con
    LEFT JOIN pg_catalog.pg_class r ON r.oid = con.confrelid
    LEFT JOIN pg_catalog.pg_namespace rn ON rn.oid = r.relnamespace
   WHERE con.conrelid = $1
   ORDER BY array_position(ARRAY['p', 'u', 'f', 'c', 'x', 'n', 't'], con.contype::text), con.conname
  SQL

# Functions, procedures and aggregates of a schema; members of extensions
# are left out (they belong to the extension, e.g. the citext operators)
my $SQL_ROUTINES = <<~'SQL';
  SELECT p.proname AS name,
         p.prokind AS kind,
         pg_catalog.pg_get_function_identity_arguments(p.oid) AS arguments,
         pg_catalog.pg_get_function_result(p.oid) AS returns,
         l.lanname AS language,
         pg_catalog.pg_get_userbyid(p.proowner) AS owner,
         pg_catalog.obj_description(p.oid, 'pg_proc') AS comment
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    JOIN pg_catalog.pg_language l ON l.oid = p.prolang
   WHERE n.nspname = $1
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                      WHERE d.classid = 'pg_catalog.pg_proc'::pg_catalog.regclass AND d.objid = p.oid AND d.deptype = 'e')
   ORDER BY p.proname, 3
  SQL

# Enum, composite, range types and domains of a schema; array types, row
# types of tables, multiranges and members of extensions are left out
my $SQL_TYPES = <<~'SQL';
  SELECT t.typname AS name,
         CASE t.typtype WHEN 'e' THEN 'enum' WHEN 'c' THEN 'composite' WHEN 'r' THEN 'range' ELSE 'domain' END AS kind,
         pg_catalog.pg_get_userbyid(t.typowner) AS owner,
         pg_catalog.obj_description(t.oid, 'pg_type') AS comment,
         CASE t.typtype
              WHEN 'd' THEN pg_catalog.format_type(t.typbasetype, t.typtypmod)
              WHEN 'r' THEN (SELECT pg_catalog.format_type(r.rngsubtype, NULL) FROM pg_catalog.pg_range r WHERE r.rngtypid = t.oid)
         END AS base_type,
         t.typnotnull AS not_null,
         CASE WHEN t.typtype = 'e'
              THEN ARRAY(SELECT e.enumlabel::text FROM pg_catalog.pg_enum e WHERE e.enumtypid = t.oid ORDER BY e.enumsortorder)
         END AS "values",
         CASE WHEN t.typtype = 'c'
              THEN (SELECT count(*) FROM pg_catalog.pg_attribute a WHERE a.attrelid = t.typrelid AND a.attnum > 0 AND NOT a.attisdropped)
         END AS attributes
    FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    LEFT JOIN pg_catalog.pg_class c ON c.oid = t.typrelid
   WHERE n.nspname = $1 AND t.typtype IN ('e', 'c', 'r', 'd') AND (t.typtype <> 'c' OR c.relkind = 'c')
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                      WHERE d.classid = 'pg_catalog.pg_type'::pg_catalog.regclass AND d.objid = t.oid AND d.deptype = 'e')
   ORDER BY t.typname
  SQL

# Installed extensions with the default version of the server's package
my $SQL_EXTENSIONS = <<~'SQL';
  SELECT e.extname AS name,
         e.extversion AS version,
         n.nspname AS schema,
         e.extrelocatable AS relocatable,
         a.default_version,
         pg_catalog.obj_description(e.oid, 'pg_extension') AS comment
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    LEFT JOIN pg_catalog.pg_available_extensions a ON a.name = e.extname
   ORDER BY e.extname
  SQL

# Triggers of a relation without the internal ones (foreign keys);
# tgenabled O = enabled, D = disabled, R = replica, A = always
my $SQL_TRIGGERS = <<~'SQL';
  SELECT t.tgname AS name,
         t.tgenabled::text AS enabled,
         pg_catalog.pg_get_triggerdef(t.oid, true) AS definition,
         t.tgconstraint <> 0 AS is_constraint,
         t.tgparentid <> 0 AS inherited,
         fn.nspname AS function_schema,
         p.proname AS function_name,
         rn.nspname AS from_schema,
         r.relname AS from_name,
         pg_catalog.obj_description(t.oid, 'pg_trigger') AS comment
    FROM pg_catalog.pg_trigger t
    JOIN pg_catalog.pg_proc p ON p.oid = t.tgfoid
    JOIN pg_catalog.pg_namespace fn ON fn.oid = p.pronamespace
    LEFT JOIN pg_catalog.pg_class r ON r.oid = t.tgconstrrelid
    LEFT JOIN pg_catalog.pg_namespace rn ON rn.oid = r.relnamespace
   WHERE t.tgrelid = $1 AND NOT t.tgisinternal
   ORDER BY t.tgname
  SQL

my $SQL_RESOLVE = <<~'SQL';
  SELECT c.oid, c.relkind
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
  SQL

sub databases_p ($self, $database) {
    return _hashes_p($database, $SQL_DATABASES);
}

# Names of the databases shown in the object tree (as databases_p)
sub database_names_p ($self, $database) {
    return $database->query_p('SELECT datname FROM pg_catalog.pg_database WHERE NOT datistemplate ORDER BY datname')->then(sub ($results) {
        return [map { $_->[0] } @{$results->arrays->to_array}];
    });
}

# Roles of the server without the predefined pg_* roles
sub roles_p ($self, $database) {
    return _hashes_p($database, $SQL_ROLES);
}

sub schemas_p ($self, $database) {
    return _hashes_p($database, $SQL_SCHEMAS);
}

sub extensions_p ($self, $database) {
    return _hashes_p($database, $SQL_EXTENSIONS);
}

sub routines_p ($self, $database, $schema) {
    return _hashes_p($database, $SQL_ROUTINES, $schema);
}

sub types_p ($self, $database, $schema) {
    return _hashes_p($database, $SQL_TYPES, $schema);
}

sub relations_p ($self, $database, $schema) {
    return _hashes_p($database, $SQL_RELATIONS, $schema);
}

sub partitions_p ($self, $database, $schema, $table) {
    return $self->_with_relation_p($database, $schema, $table, sub ($rel) { _hashes_p($database, $SQL_PARTITIONS, $rel->{'oid'}); });
}

sub columns_p ($self, $database, $schema, $table) {
    return $self->_with_relation_p(
        $database, $schema, $table,
        sub ($rel) { _hashes_p($database, $SQL_COLUMNS, $rel->{'oid'}, $schema, $table); },
    );
}

sub indexes_p ($self, $database, $schema, $table) {
    return $self->_with_relation_p($database, $schema, $table, sub ($rel) { _hashes_p($database, $SQL_INDEXES, $schema, $table); });
}

# → {indexes: [...], truncated: bool} (at most $MAX_INDEX_OVERVIEW rows)
sub index_overview_p ($self, $database, $schema = undef) {
    return _hashes_p($database, $SQL_INDEX_OVERVIEW, $schema, $MAX_INDEX_OVERVIEW + 1)->then(sub ($rows) {
        my $truncated = @{$rows} > $MAX_INDEX_OVERVIEW;
        splice @{$rows}, $MAX_INDEX_OVERVIEW if $truncated;
        for my $row (@{$rows}) {
            $row->{$_} = $row->{$_} ? \1 : \0 for qw(is_valid is_leftover is_unique is_primary is_partitioned has_constraint);
            $row->{'size_bytes'} += 0;
            $row->{'scans'}      += 0 if defined $row->{'scans'};
        }
        return {'indexes' => $rows, 'truncated' => $truncated ? \1 : \0};
    });
}

# Vacuum/analyze statistics of the tables of a schema or (no schema) of the
# database: {settings: {name => value}, stats_reset, tables: [rows], truncated}
# - rows with the columns of $SQL_MAINTENANCE_STATUS and the @TABLE_STATS
# the server has (null without statistics)
sub maintenance_status_p ($self, $database, $settings, $schema = undef) {
    my $server;

    # one handle runs one query at a time
    return $database->query_p($SQL_MAINTENANCE_SETTINGS, $settings)->then(sub ($results) {
        $server = $results->expand->hash;
        return $database->query_p($SQL_MAINTENANCE_STATUS, $schema, $MAX_MAINTENANCE_STATUS + 1);
    })->then(sub ($results) {
        my $rows      = $results->expand->hashes->to_array;
        my $truncated = @{$rows} > $MAX_MAINTENANCE_STATUS;
        splice @{$rows}, $MAX_MAINTENANCE_STATUS if $truncated;
        my %present = map  { ($_ => 1) } @{$server->{'stats_columns'}};
        my @columns = grep { $present{$_} } @TABLE_STATS;
        for my $row (@{$rows}) {
            my $stats = delete $row->{'stats'} // {};
            $row->{$_} = $stats->{$_} for @columns;
        }
        return {
            'settings'    => $server->{'settings'} // {},
            'stats_reset' => $server->{'stats_reset'},
            'columns'     => \@columns,
            'tables'      => $rows,
            'truncated'   => $truncated ? \1 : \0,
        };
    });
}

# Oldest tables of the database (system catalogs included: they need freezing too)
sub frozen_p ($self, $database, $limit) {
    return _hashes_p($database, $SQL_FROZEN, $limit);
}

sub triggers_p ($self, $database, $schema, $table) {
    return $self->_with_relation_p($database, $schema, $table, sub ($rel) { _hashes_p($database, $SQL_TRIGGERS, $rel->{'oid'}); });
}

sub constraints_p ($self, $database, $schema, $table) {
    return $self->_with_relation_p(
        $database, $schema, $table,
        sub ($rel) { _hashes_p($database, $SQL_CONSTRAINTS, $rel->{'oid'}); },
    );
}

# Resolve schema.table to its oid first; unknown relations reject with 404.
sub _with_relation_p ($self, $database, $schema, $table, $next) {
    return $database->query_p($SQL_RESOLVE, $schema, $table)->then(sub ($results) {
        my $rel = $results->hash or
            Gagnastjori::Exception->throw(404, 'Relation not found', 'detail' => qq{"$schema"."$table" does not exist});
        return $next->($rel);
    });
}

sub _hashes_p ($database, $sql, @bind) {
    return $database->query_p($sql, @bind)->then(sub ($results) {
        $results->hashes->to_array;
    });
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Inspector - pg_catalog / information_schema queries

=head1 SYNOPSIS

  $inspector->relations_p($database, 'public')->then(sub ($rows) { ... });

=head1 DESCRIPTION

Non-blocking catalog queries for the object tree (PostgreSQL 14+):
databases, schemas, relations (tables, partitioned tables, views,
materialized views), partitions, columns, indexes and constraints.
Schema and table names are bound as parameters, never interpolated.

=cut

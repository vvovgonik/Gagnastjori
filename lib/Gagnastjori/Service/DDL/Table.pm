package Gagnastjori::Service::DDL::Table;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Autovacuum qw(autovacuum_parameters autovacuum_limits_p autovacuum_sql reloptions_map);
use Gagnastjori::Service::DDL::Util
    qw(check_name check_optional_name check_comment check_bool check_choice check_expression literal invalid);
use Gagnastjori::Service::DDL::Visible qw(visible_schemas visible_rows keep_visible dependent_views_p);
use Gagnastjori::Service::PgResults    qw(query_checked_p);

# Tables: CREATE / ALTER / DROP / TRUNCATE TABLE, COMMENT ON TABLE/COLUMN,
# copies of a table (action "copy").
# Target: { "schema": "...", "name": "..." }; a drop also takes several
# tables at once: { "tables": [{ "schema": "...", "name": "..." }, ...] }.
#
# Column types are free text ("varchar(20)", "timestamp with time zone",
# "integer[]", "public.mood"); validate_p resolves them with to_regtype and
# format_type, so only names PostgreSQL knows reach the SQL. Defaults are
# user written expressions (see check_expression).

my @PARTITION_METHODS = qw(range list hash);
my @IDENTITY          = qw(always by_default);
my $MAX_COLUMNS       = 1600;                 # PostgreSQL's limit
my $MAX_DROP          = 1000;

my %FK_ACTION = ('a' => 'NO ACTION',   'r' => 'RESTRICT', 'c' => 'CASCADE', 'n' => 'SET NULL', 'd' => 'SET DEFAULT');
my %FK_MATCH  = ('f' => ' MATCH FULL', 'p' => ' MATCH PARTIAL', 's' => '');

# Type modifiers: length or precision[, scale]
my $TYPMOD = qr/\d{1,4}(?:\s*,\s*\d{1,4})?/x;

# Types offered in the create dialog (any other type can be typed in)
my @COMMON_TYPES = (
    'integer',   'bigint',  'smallint', 'numeric',                     'real', 'double precision', 'text', 'character varying',
    'character', 'boolean', 'date',     'timestamp without time zone', 'timestamp with time zone', 'time without time zone',
    'interval',  'uuid',    'json',     'jsonb',                       'bytea', 'inet', 'cidr', 'macaddr', 'money', 'xml', 'tsvector',
);

my $SQL_TYPE = 'SELECT pg_catalog.format_type(pg_catalog.to_regtype($1), NULL)';

my $SQL_PROPERTIES = <<~'SQL';
  SELECT c.oid,
         n.nspname AS schema,
         c.relname AS name,
         c.relkind,
         pg_catalog.pg_get_userbyid(c.relowner) AS owner,
         pg_catalog.obj_description(c.oid, 'pg_class') AS comment,
         c.relpersistence = 'u' AS unlogged,
         c.relispartition AS is_partition,
         CASE WHEN c.relkind = 'p' THEN pg_catalog.pg_get_partkeydef(c.oid) END AS partition_key,
         t.spcname AS tablespace,
         c.reloptions,
         (SELECT tc.reloptions FROM pg_catalog.pg_class tc WHERE tc.oid = c.reltoastrelid) AS toast_reloptions,
         c.reltoastrelid <> 0 AS has_toast,
         CASE WHEN c.reltuples < 0 THEN NULL ELSE c.reltuples::bigint END AS estimated_rows,
         pg_catalog.pg_total_relation_size(c.oid) AS total_bytes,
         (SELECT count(*) FROM pg_catalog.pg_inherits i WHERE i.inhparent = c.oid) AS partitions
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_catalog.pg_tablespace t ON t.oid = c.reltablespace
   WHERE n.nspname = $1 AND c.relname = $2
  SQL

# Foreign keys of other tables that refer to the table
my $SQL_REFERENCING = <<~'SQL';
  SELECT f.conrelid::pg_catalog.regclass::text || ' (' || f.conname || ')' AS label, n.nspname AS schema, c.relname AS object
    FROM pg_catalog.pg_constraint f
    JOIN pg_catalog.pg_class c ON c.oid = f.conrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE f.confrelid = $1 AND f.contype = 'f' AND f.conrelid <> $1
   ORDER BY 1
  SQL

# Source of a copy: the table, its columns and foreign keys
my $SQL_COPY_TABLE = <<~'SQL';
  SELECT c.oid, CASE WHEN c.relkind = 'p' THEN pg_catalog.pg_get_partkeydef(c.oid) END AS partition_key,
         pg_catalog.obj_description(c.oid, 'pg_class') AS comment
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind IN ('r', 'p')
  SQL

# serial: an integer column whose default takes the next value of a
# sequence owned by it (CREATE TABLE ... LIKE would share that sequence)
my $SQL_COPY_COLUMNS = <<~'SQL';
  SELECT a.attname AS name, pg_catalog.format_type(a.atttypid, a.atttypmod) AS type,
         a.attgenerated <> '' AS generated, a.attidentity <> '' AS identity,
         EXISTS (SELECT 1 FROM pg_catalog.pg_depend dep
                   JOIN pg_catalog.pg_class s ON s.oid = dep.objid AND s.relkind = 'S'
                  WHERE dep.refobjid = a.attrelid AND dep.refobjsubid = a.attnum AND dep.deptype = 'a')
           AND pg_catalog.pg_get_expr(d.adbin, d.adrelid) LIKE 'nextval(%' AS serial
    FROM pg_catalog.pg_attribute a
    LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
   WHERE a.attrelid = $1 AND a.attnum > 0 AND NOT a.attisdropped
   ORDER BY a.attnum
  SQL

my $SQL_COPY_FOREIGN_KEYS = <<~'SQL';
  SELECT ARRAY(SELECT a.attname FROM unnest(con.conkey) WITH ORDINALITY k(attnum, pos)
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.attnum ORDER BY k.pos) AS columns,
         rn.nspname AS ref_schema, r.relname AS ref_table, con.confrelid = con.conrelid AS self,
         ARRAY(SELECT a.attname FROM unnest(con.confkey) WITH ORDINALITY k(attnum, pos)
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = con.confrelid AND a.attnum = k.attnum ORDER BY k.pos) AS ref_columns,
         con.confupdtype AS on_update, con.confdeltype AS on_delete, con.confmatchtype AS match,
         con.condeferrable AS deferrable, con.condeferred AS deferred
    FROM pg_catalog.pg_constraint con
    JOIN pg_catalog.pg_class r ON r.oid = con.confrelid
    JOIN pg_catalog.pg_namespace rn ON rn.oid = r.relnamespace
   WHERE con.conrelid = $1 AND con.contype = 'f'
   ORDER BY con.conname
  SQL

my $SQL_OPTIONS = <<~'SQL';
  SELECT ARRAY(SELECT nspname FROM pg_catalog.pg_namespace
                WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
                  AND pg_catalog.has_schema_privilege(oid, 'CREATE')
                ORDER BY 1) AS schemas,
         ARRAY(SELECT spcname FROM pg_catalog.pg_tablespace ORDER BY 1) AS tablespaces
  SQL

my $SQL_USER_TYPES = <<~'SQL';
  SELECT pg_catalog.format_type(t.oid, NULL) AS label, n.nspname AS schema, t.typname AS object
    FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
   WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
     AND t.typtype IN ('e', 'd', 'c', 'r') AND t.typisdefined
     AND (t.typrelid = 0 OR (SELECT c.relkind FROM pg_catalog.pg_class c WHERE c.oid = t.typrelid) = 'c')
   ORDER BY 1
  SQL

sub transactional ($class, $request = undef) { return 1; }

# One table ({schema, name}); the controller passes each object of a request
sub label ($class, $target) {
    return join q{.}, grep { defined } @{$target}{qw(schema name)};
}

sub actions ($class) { return ('truncate', 'copy'); }

# create: resolve the column types with PostgreSQL (columns[i]._sql_type is
# set to the canonical, safe type name); copy: read the source table
# (options._source); alter with autovacuum: read the ranges and global
# values from pg_settings (changes._autovacuum_settings)
sub validate_p ($class, $database, $action, $input, $target = undef) {
    return $class->_copy_source_p($database, $input, $target) if $action eq 'copy';
    if ($action eq 'alter') {
        delete $input->{'_autovacuum_settings'}; # never trust a client value
        return Mojo::Promise->resolve if !exists $input->{'autovacuum'};
        return autovacuum_limits_p($database)->then(sub ($settings) {
            $input->{'_autovacuum_settings'} = $settings;
        });
    }
    return Mojo::Promise->resolve if $action ne 'create';
    my $columns = $input->{'columns'} // [];
    invalid('columns', 'must be a list')                               if ref $columns ne 'ARRAY';
    invalid('columns', "must not have more than $MAX_COLUMNS entries") if @{$columns} > $MAX_COLUMNS;

    # One query at a time: a connection runs a single non-blocking query
    my $chain = Mojo::Promise->resolve;
    for my $index (0 .. $#{$columns}) {
        my $column = $columns->[$index];
        invalid("columns.$index", 'must be an object') if ref $column ne 'HASH';
        my $resolve = $class->resolve_type_p($database, "columns.$index.type", $column);
        $chain = $chain->then(sub { $resolve->(); });
    }
    return $chain;
}

# Prepare the resolution of $holder->{type} (+ length): returns a code ref
# whose promise sets $holder->{_sql_type} to the canonical type name or
# rejects with a field error. Syntax errors are reported at once.
sub resolve_type_p ($class, $database, $field, $holder) {
    delete $holder->{'_sql_type'}; # never trust a client value
    my ($base, $modifiers, $arrays) = parse_type($field, $holder->{'type'}, $holder->{'length'});
    return sub {
        return query_checked_p($database, $SQL_TYPE, $base)->then(
            sub ($results) {
                my $type = $results->array->[0] // invalid($field, 'is not a known type');
                $holder->{'_sql_type'} = type_with_modifiers($type, $modifiers) . ('[]' x $arrays);
            },
            sub ($err) { invalid($field, 'is not a known type'); },
        );
    };
}

# { schema, name, owner?, comment?, unlogged?, tablespace?,
#   partition?: {method, columns: [names]},
#   columns: [{name, type, length?, not_null?, default?, identity?, primary_key?, comment?}] }
sub create ($class, $dbh, $values) {
    my $schema  = check_name('schema', $values->{'schema'});
    my $name    = check_name('name',   $values->{'name'});
    my $table   = $dbh->quote_identifier($schema) . q{.} . $dbh->quote_identifier($name);
    my $columns = $values->{'columns'} // [];
    invalid('columns', 'must be a list') if ref $columns ne 'ARRAY';

    my (@definitions, @primary_key, @comments, %seen);
    for my $index (0 .. $#{$columns}) {
        my $column      = $columns->[$index];
        my $column_name = check_name("columns.$index.name", $column->{'name'});
        invalid("columns.$index.name", 'already exists') if $seen{$column_name}++;
        my $type       = $column->{'_sql_type'} // invalid("columns.$index.type", 'is not a known type');
        my $quoted     = $dbh->quote_identifier($column_name);
        my $definition = "$quoted $type";

        my $identity = _given($column->{'identity'}) ? check_choice("columns.$index.identity", $column->{'identity'}, @IDENTITY) : undef;
        if (defined $identity) {
            invalid("columns.$index.default", 'cannot be combined with identity') if _given($column->{'default'});
            $definition .= ' GENERATED ' . ($identity eq 'always' ? 'ALWAYS' : 'BY DEFAULT') . ' AS IDENTITY';
        }
        $definition .= ' NOT NULL' if _flag("columns.$index.not_null", $column->{'not_null'});

        # In parentheses, see Service::DDL::Column
        $definition .= ' DEFAULT (' . check_expression("columns.$index.default", $column->{'default'}) . ')'
            if _given($column->{'default'});
        push @definitions, $definition;
        push @primary_key, $quoted if _flag("columns.$index.primary_key", $column->{'primary_key'});

        my $comment = check_comment("columns.$index.comment", $column->{'comment'});
        push @comments, "COMMENT ON COLUMN $table.$quoted IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    }
    push @definitions, 'PRIMARY KEY (' . join(', ', @primary_key) . ')' if @primary_key;

    my $sql = 'CREATE ' . (_flag('unlogged', $values->{'unlogged'}) ? 'UNLOGGED ' : '') . "TABLE $table (";
    $sql .= @definitions ? "\n    " . join(",\n    ", @definitions) . "\n)" : ')';

    if (_given($values->{'partition'})) {
        my $partition = $values->{'partition'};
        invalid('partition', 'must be an object') if ref $partition ne 'HASH';
        my $method = check_choice('partition.method', $partition->{'method'}, @PARTITION_METHODS);
        my $keys   = $partition->{'columns'};
        invalid('partition.columns', 'is required') if ref $keys ne 'ARRAY' || !@{$keys};
        for my $key (@{$keys}) {
            invalid('partition.columns', qq{"$key" is not a column of the table}) if !defined $key || ref $key || !$seen{$key};
        }
        $sql .= ' PARTITION BY ' . uc($method) . ' (' . join(', ', map { $dbh->quote_identifier($_) } @{$keys}) . ')';
    }
    if (defined(my $tablespace = check_optional_name('tablespace', $values->{'tablespace'}))) {
        $sql .= ' TABLESPACE ' . $dbh->quote_identifier($tablespace);
    }

    my @sql = ($sql);
    if (defined(my $owner = check_optional_name('owner', $values->{'owner'}))) {
        push @sql, "ALTER TABLE $table OWNER TO " . $dbh->quote_identifier($owner);
    }
    my $comment = check_comment('comment', $values->{'comment'});
    push @sql, "COMMENT ON TABLE $table IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return (@sql, @comments);
}

# changes: { name?, schema?, owner?, comment?,
#            autovacuum?: {name | "toast." . name => value | null (RESET)} }
sub alter ($class, $dbh, $target, $changes) {
    my ($schema, $name) = _target($target);
    my $table = $dbh->quote_identifier($schema) . q{.} . $dbh->quote_identifier($name);
    my @sql;
    if (exists $changes->{'autovacuum'}) {
        push @sql,
            autovacuum_sql($dbh, $table, $changes->{'autovacuum'}, $dbh->{'pg_server_version'}, $changes->{'_autovacuum_settings'} // {});
    }
    if (exists $changes->{'owner'}) {
        push @sql, "ALTER TABLE $table OWNER TO " . $dbh->quote_identifier(check_name('owner', $changes->{'owner'}));
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON TABLE $table IS " . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        if ($new_name ne $name) {
            push @sql, "ALTER TABLE $table RENAME TO " . $dbh->quote_identifier($new_name);
            $table = $dbh->quote_identifier($schema) . q{.} . $dbh->quote_identifier($new_name);
        }
    }
    if (exists $changes->{'schema'}) {
        my $new_schema = check_name('schema', $changes->{'schema'});
        push @sql, "ALTER TABLE $table SET SCHEMA " . $dbh->quote_identifier($new_schema) if $new_schema ne $schema;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

# options: { cascade }; several tables in one statement (PostgreSQL then
# allows foreign keys between them without CASCADE)
sub drop ($class, $dbh, $target, $options) {
    my @tables;
    if (exists $target->{'tables'}) {
        my $list = $target->{'tables'};
        invalid('tables', 'must be a non-empty list')                  if ref $list ne 'ARRAY' || !@{$list};
        invalid('tables', "must not have more than $MAX_DROP entries") if @{$list} > $MAX_DROP;
        @tables = map { [_target($_)] } @{$list};
    } else {
        @tables = ([_target($target)]);
    }
    my %seen;
    my @names = grep { !$seen{$_}++ } map { $dbh->quote_identifier($_->[0]) . q{.} . $dbh->quote_identifier($_->[1]) } @tables;
    return ('DROP TABLE ' . join(', ', @names) . ($options->{'cascade'} ? ' CASCADE' : ''));
}

# truncate { restart_identity?, cascade? }
# copy { schema?, name, foreign_keys?, data? }
sub action ($class, $dbh, $action, $target, $options) {
    my ($schema, $name) = _target($target);
    check_choice('action', $action, $class->actions);
    return $class->_copy($dbh, $schema, $name, $options) if $action eq 'copy';
    return (
        'TRUNCATE TABLE ' .
            $dbh->quote_identifier($schema) . q{.} .
            $dbh->quote_identifier($name) .
            (_flag('restart_identity', $options->{'restart_identity'}) ? ' RESTART IDENTITY' : '') .
            (_flag('cascade',          $options->{'cascade'})          ? ' CASCADE'          : ''),
    );
}

# A new table like the source: columns with defaults, identity and generated
# columns, NOT NULL, CHECK, primary key, unique constraints, indexes and
# comments (LIKE ... INCLUDING ALL), own sequences for serial columns, the
# partition key; optionally the foreign keys (a self reference points to the
# copy) and the rows.
sub _copy ($class, $dbh, $schema, $name, $options) {
    my $source     = $options->{'_source'}                               // invalid('target', 'is not a table');
    my $new_schema = check_optional_name('schema', $options->{'schema'}) // $schema;
    my $new_name   = check_name('name', $options->{'name'});
    invalid('name', 'must differ from the source table') if $new_schema eq $schema && $new_name eq $name;
    my $quote = sub ($ident) { $dbh->quote_identifier($ident); };
    my $from  = $quote->($schema) . q{.} . $quote->($name);
    my $to    = $quote->($new_schema) . q{.} . $quote->($new_name);
    my $data  = _flag('data', $options->{'data'});
    invalid('data', 'cannot be copied into a partitioned table without partitions') if $data && defined $source->{'partition_key'};

    my @sql = ("CREATE TABLE $to (LIKE $from INCLUDING ALL)" .
            (defined $source->{'partition_key'} ? " PARTITION BY $source->{'partition_key'}" : ''));
    push @sql, "COMMENT ON TABLE $to IS " . $dbh->quote($source->{'comment'}) if defined $source->{'comment'};
    for my $column (grep { $_->{'serial'} } @{$source->{'columns'}}) {
        my $sequence = $quote->($new_schema) . q{.} . $quote->(check_name('name', "${new_name}_$column->{'name'}_seq"));
        my $quoted   = $quote->($column->{'name'});
        push @sql, "CREATE SEQUENCE $sequence AS $column->{'type'} OWNED BY $to.$quoted",
            "ALTER TABLE $to ALTER COLUMN $quoted SET DEFAULT nextval(" . $dbh->quote($sequence) . '::regclass)';
    }
    my @insertable = map { $quote->($_->{'name'}) } grep { !$_->{'generated'} } @{$source->{'columns'}};
    if ($data && @insertable) {
        my $columns = join ', ', @insertable;
        push @sql, "INSERT INTO $to ($columns) OVERRIDING SYSTEM VALUE SELECT $columns FROM $from";
        for my $column (grep { $_->{'serial'} || $_->{'identity'} } @{$source->{'columns'}}) {
            my $quoted = $quote->($column->{'name'});
            push @sql,
                'SELECT pg_catalog.setval(pg_catalog.pg_get_serial_sequence(' .
                $dbh->quote($to) . ', ' .
                $dbh->quote($column->{'name'}) .
                "), max($quoted)) FROM $to HAVING max($quoted) IS NOT NULL";
        }
    }
    if (_flag('foreign_keys', $options->{'foreign_keys'})) {
        for my $foreign_key (@{$source->{'foreign_keys'}}) {
            my $ref = $foreign_key->{'self'} ? $to : $quote->($foreign_key->{'ref_schema'}) . q{.} . $quote->($foreign_key->{'ref_table'});
            push @sql,
                "ALTER TABLE $to ADD FOREIGN KEY (" .
                join(', ', map { $quote->($_) } @{$foreign_key->{'columns'}}) .
                ") REFERENCES $ref (" .
                join(', ', map { $quote->($_) } @{$foreign_key->{'ref_columns'}}) . ')' .
                ($FK_MATCH{$foreign_key->{'match'}} // '') .
                " ON UPDATE $FK_ACTION{$foreign_key->{'on_update'}} ON DELETE $FK_ACTION{$foreign_key->{'on_delete'}}" .
                ($foreign_key->{'deferrable'} ? ' DEFERRABLE' . ($foreign_key->{'deferred'} ? ' INITIALLY DEFERRED' : '') : '');
        }
    }
    return @sql;
}

# Tables the statements refer to by what validate_p read from the database:
# those of the copied foreign keys, as [{schema, name}, ...]
sub catalog_references ($class, $action, $input) {
    return if $action ne 'copy' || !_flag('foreign_keys', $input->{'foreign_keys'});
    return
        map { {'schema' => $_->{'ref_schema'}, 'name' => $_->{'ref_table'}} } grep { !$_->{'self'} } @{$input->{'_source'}{'foreign_keys'}};
}

# Read the source table of a copy into $input->{_source}
sub _copy_source_p ($class, $database, $input, $target) {
    delete $input->{'_source'}; # never trust a client value
    my ($schema, $name) = _target($target);
    my %source;
    return query_checked_p($database, $SQL_COPY_TABLE, $schema, $name)->then(sub ($results) {
        my $row = $results->hash or Gagnastjori::Exception->throw(404, 'Table not found', 'detail' => qq{"$schema"."$name" is not a table});
        @source{qw(partition_key comment)} = @{$row}{qw(partition_key comment)};
        $source{'oid'} = $row->{'oid'};
        return query_checked_p($database, $SQL_COPY_COLUMNS, $row->{'oid'});
    })->then(sub ($results) {
        $source{'columns'} = $results->hashes->to_array;
        return query_checked_p($database, $SQL_COPY_FOREIGN_KEYS, $source{'oid'});
    })->then(sub ($results) {
        $source{'foreign_keys'} = $results->hashes->to_array;
        $input->{'_source'} = \%source;
    });
}

sub properties_p ($class, $database, $target, $visible) {
    my ($schema, $name) = _target($target);
    my ($row, $oid);
    return query_checked_p($database, $SQL_PROPERTIES, $schema, $name)->then(sub ($results) {
        $row = $results->hash;
        Gagnastjori::Exception->throw(404, 'Table not found', 'detail' => qq{"$schema"."$name" is not a table})
            if !$row || $row->{'relkind'} !~ m/\A[rp]\z/x;
        $oid = delete $row->{'oid'};
        $row->{'autovacuum'} = reloptions_map(delete $row->{'reloptions'}, delete $row->{'toast_reloptions'});
        $row->{$_} = $row->{$_}         ? \1             : \0    for qw(unlogged is_partition has_toast);
        $row->{$_} = defined $row->{$_} ? $row->{$_} + 0 : undef for qw(estimated_rows total_bytes partitions);
        return dependent_views_p($database, $oid);
    })->then(sub ($views) {
        keep_visible($row, 'dependent_views', $views, $visible);
        return query_checked_p($database, $SQL_REFERENCING, $oid);
    })->then(sub ($results) {
        keep_visible($row, 'referencing_foreign_keys', $results->hashes->to_array, $visible);
        return $row;
    });
}

sub options_p ($class, $database, $query, $visible) {
    my ($settings, @user_types);
    return autovacuum_limits_p($database)->then(sub ($limits) {
        $settings = $limits;
        return query_checked_p($database, $SQL_USER_TYPES);
    })->then(sub ($results) {
        @user_types = map { $_->{'label'} } @{visible_rows($results->hashes->to_array, $visible)};
        return query_checked_p($database, $SQL_OPTIONS);
    })->then(sub ($results) {
        my $row = $results->hash;
        return {
            'autovacuum'        => autovacuum_parameters($database->dbh->{'pg_server_version'}, $settings),
            'schemas'           => visible_schemas($row->{'schemas'}, $visible),
            'tablespaces'       => $row->{'tablespaces'},
            'types'             => [@COMMON_TYPES, @user_types],
            'partition_methods' => [@PARTITION_METHODS],
            'identity'          => [@IDENTITY],
        };
    });
}

sub _target ($target) {
    invalid('target', 'must be an object') if ref $target ne 'HASH';
    return (check_name('schema', $target->{'schema'}), check_name('name', $target->{'name'}));
}

# "varchar(20)[]" → ("varchar", "20", 1); a separate length ("10,2") wins
sub parse_type ($field, $text, $length) {
    invalid($field, 'is required')                            if !defined $text || ref $text || $text !~ m/\S/x;
    invalid($field, 'must not be longer than 200 characters') if length $text > 200;
    my ($base, $modifiers, $arrays) = $text =~ m/\A\s*(.+?)\s*(?:\(\s*($TYPMOD)\s*\))?\s*((?:\[\]\s*)*)\z/x;
    invalid($field, 'is not a valid type name') if !defined $base || $base =~ m/[();\[\]]/x;
    if (_given($length)) {
        invalid("$field.length", 'must be a number or two numbers like 10,2') if ref $length || $length !~ m/\A\s*$TYPMOD\s*\z/x;
        $modifiers = $length;
    }
    $modifiers =~ s/\s+//gx if defined $modifiers;
    my $count = () = ($arrays // '') =~ m/\[\]/gx;
    return ($base, $modifiers, $count);
}

# Type modifiers go after the type name, except for time and timestamp
# ("timestamp(3) with time zone")
sub type_with_modifiers ($type, $modifiers) {
    return $type if !defined $modifiers;
    if (my ($head, $zone) = $type =~ m/\A(time(?:stamp)?)(\ with(?:out)?\ time\ zone)\z/x) {
        return "$head($modifiers)$zone";
    }
    return "$type($modifiers)";
}

sub _given ($value) { return defined $value && (ref $value || $value ne ''); }

sub _flag ($field, $value) { return _given($value) ? check_bool($field, $value) : 0; }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Table - Create, change, truncate and drop tables

=cut

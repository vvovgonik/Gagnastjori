package Gagnastjori::Service::ERD;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);
use List::Util qw(all any);

use Gagnastjori::Exception;
use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK = qw(diagram_p tables_p shown);

# Tables, columns, keys and foreign keys for an entity-relationship diagram,
# all in one answer:
#   - a schema: its tables (without partitions), or all schemas except the
#     system ones when no schema is given
#   - a table: the table and the tables it references or that reference it
# Tables in other schemas that a foreign key of a schema's table points to
# are added as "external". At most $MAX_TABLES tables (truncated: true).

my $MAX_TABLES = 300;

my $SQL_SCHEMA_TABLES = <<~'SQL';
  SELECT c.oid
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition
     AND ($1::text IS NULL AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' OR n.nspname = $1)
   ORDER BY n.nspname, c.relname
   LIMIT $2
  SQL

my $SQL_TABLE = <<~'SQL';
  SELECT c.oid
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind IN ('r', 'p')
  SQL

# The table and its neighbours along foreign keys in both directions
my $SQL_NEIGHBOURS = <<~'SQL';
  SELECT DISTINCT o.oid
    FROM (SELECT $1::oid AS oid
          UNION SELECT con.confrelid FROM pg_catalog.pg_constraint con WHERE con.contype = 'f' AND con.conrelid = $1
          UNION SELECT con.conrelid FROM pg_catalog.pg_constraint con WHERE con.contype = 'f' AND con.confrelid = $1) o
    JOIN pg_catalog.pg_class c ON c.oid = o.oid
   WHERE NOT c.relispartition
   LIMIT $2
  SQL

# Targets of foreign keys that are not part of the diagram yet
my $SQL_TARGETS = <<~'SQL';
  SELECT DISTINCT con.confrelid AS oid
    FROM pg_catalog.pg_constraint con
   WHERE con.contype = 'f' AND con.conrelid = ANY($1::oid[]) AND NOT con.confrelid = ANY($1::oid[])
  SQL

my $SQL_TABLES = <<~'SQL';
  SELECT c.oid, n.nspname AS schema, c.relname AS name,
         CASE c.relkind WHEN 'p' THEN 'partitioned_table' ELSE 'table' END AS kind,
         pg_catalog.obj_description(c.oid, 'pg_class') AS comment
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE c.oid = ANY($1::oid[])
   ORDER BY n.nspname, c.relname
  SQL

my $SQL_COLUMNS = <<~'SQL';
  SELECT a.attrelid AS oid, a.attname AS name,
         pg_catalog.format_type(a.atttypid, a.atttypmod) AS type,
         a.attnotnull AS not_null,
         pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS default,
         pg_catalog.col_description(a.attrelid, a.attnum) AS comment
    FROM pg_catalog.pg_attribute a
    LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
   WHERE a.attrelid = ANY($1::oid[]) AND a.attnum > 0 AND NOT a.attisdropped
   ORDER BY a.attrelid, a.attnum
  SQL

# Primary keys, unique constraints and foreign keys with their columns in
# key order (all foreign keys of the tables: junction tables are recognised
# by them, the diagram shows those between its tables only)
my $SQL_KEYS = <<~'SQL';
  SELECT con.conname AS name, con.contype AS type, con.conrelid AS oid, con.confrelid AS target,
         ARRAY(SELECT a.attname FROM unnest(con.conkey) WITH ORDINALITY k(attnum, pos)
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.attnum ORDER BY k.pos) AS columns,
         ARRAY(SELECT a.attname FROM unnest(con.confkey) WITH ORDINALITY k(attnum, pos)
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = con.confrelid AND a.attnum = k.attnum ORDER BY k.pos) AS target_columns,
         con.confupdtype AS on_update, con.confdeltype AS on_delete
    FROM pg_catalog.pg_constraint con
   WHERE con.conrelid = ANY($1::oid[]) AND con.contype IN ('p', 'u', 'f')
   ORDER BY con.conrelid, con.contype, con.conname
  SQL

my %ACTION = ('a' => 'NO ACTION', 'r' => 'RESTRICT', 'c' => 'CASCADE', 'n' => 'SET NULL', 'd' => 'SET DEFAULT');

# { schema? , table? } → promise of
# { tables: [{schema, name, kind, comment, external, junction (n:m table),
#   columns: [{name, type, not_null, default, comment, primary_key, unique
#   (single-column UNIQUE constraint), foreign_key}]}],
#   foreign_keys: [{name, schema, table, columns, target_schema,
#   target_table, target_columns, on_update, on_delete, one_to_one,
#   optional, many_to_many (one of the two keys of a junction table)}],
#   truncated, max_tables }
sub diagram_p ($database, $scope) {
    my %state;
    return tables_p($database, $scope)->then(
        sub ($oids, $truncated) {
            $state{'truncated'} = $truncated;
            $state{'base'}      = {map { $_ => 1 } @{$oids}};

            # Around a table only its neighbours, not their foreign key targets
            return defined $scope->{'table'} ? undef : query_checked_p($database, $SQL_TARGETS, $oids);
        },
    )->then(
        sub ($results = undef) {
            my @oids = (keys %{$state{'base'}}, map { $_->[0] } @{$results ? $results->arrays->to_array : []});
            $state{'oids'} = \@oids;
            return query_checked_p($database, $SQL_TABLES, \@oids);
        },
    )->then(sub ($results) {
        $state{'tables'} = [grep { shown($scope, $_) } @{$results->hashes->to_array}];
        $state{'oids'}   = [map { $_->{'oid'} } @{$state{'tables'}}];
        return query_checked_p($database, $SQL_COLUMNS, $state{'oids'});
    })->then(sub ($results) {
        $state{'columns'} = $results->hashes->to_array;
        return query_checked_p($database, $SQL_KEYS, $state{'oids'});
    })->then(sub ($results) {
        return _diagram(\%state, $results->hashes->to_array);
    });
}

# Whether a table ({schema, name}) may be shown: $scope->{visible} is an
# optional filter (schema, name) of the tables the user may see
sub shown ($scope, $table) {
    return !$scope->{'visible'} || $scope->{'visible'}->($table->{'schema'}, $table->{'name'});
}

# Tables of the scope (schema, all schemas or a table with its neighbours):
# promise of (\@oids, $truncated)
sub tables_p ($database, $scope) {
    my ($schema, $table) = @{$scope}{qw(schema table)};
    my $found;
    if (defined $table) {
        $found = query_checked_p($database, $SQL_TABLE, $schema, $table)->then(sub ($results) {
            my $row = $results->hash or
                Gagnastjori::Exception->throw(404, 'Table not found', 'detail' => qq{"$schema"."$table" does not exist});
            return query_checked_p($database, $SQL_NEIGHBOURS, $row->{'oid'}, $MAX_TABLES + 1);
        });
    } else {
        $found = query_checked_p($database, $SQL_SCHEMA_TABLES, $schema, $MAX_TABLES + 1);
    }
    return $found->then(sub ($results) {
        my @oids      = map { $_->[0] } @{$results->arrays->to_array};
        my $truncated = @oids > $MAX_TABLES;
        splice @oids, $MAX_TABLES if $truncated;
        return (\@oids, $truncated);
    });
}

sub _diagram ($state, $keys) {
    my %tables = map { $_->{'oid'} => $_ } @{$state->{'tables'}};
    my ($junctions, $links) = _junctions($keys);
    for my $table (values %tables) {
        $table->{'external'} = $state->{'base'}{$table->{'oid'}} ? \0 : \1;
        $table->{'junction'} = $junctions->{$table->{'oid'}}     ? \1 : \0;
        $table->{'columns'}  = [];
    }
    my %column;
    for my $col (@{$state->{'columns'}}) {
        my $table = $tables{$col->{'oid'}} or next;
        my %entry = (%{$col}, 'not_null' => $col->{'not_null'} ? \1 : \0, 'primary_key' => \0, 'unique' => \0, 'foreign_key' => \0);
        delete $entry{'oid'};
        push @{$table->{'columns'}}, \%entry;
        $column{$col->{'oid'}}{$col->{'name'}} = \%entry;
    }

    # Unique column sets per table: a foreign key over one of them is 1:1
    my %unique;
    for my $key (grep { $_->{'type'} ne 'f' } @{$keys}) {
        $unique{$key->{'oid'}}{join "\0", sort @{$key->{'columns'}}} = 1;
        my $columns = $column{$key->{'oid'}};
        $columns->{$key->{'columns'}[0]}{'unique'} = \1
            if $key->{'type'} eq 'u' && @{$key->{'columns'}} == 1 && $columns->{$key->{'columns'}[0]};
        next if $key->{'type'} ne 'p';
        $column{$key->{'oid'}}{$_}{'primary_key'} = \1 for grep { $column{$key->{'oid'}}{$_} } @{$key->{'columns'}};
    }

    my @foreign_keys;
    for my $key (grep { $_->{'type'} eq 'f' } @{$keys}) {
        my ($from, $to) = @tables{$key->{'oid'}, $key->{'target'}};
        next if !$from || !$to;
        my $columns = $column{$key->{'oid'}};
        $columns->{$_}{'foreign_key'} = \1 for grep { $columns->{$_} } @{$key->{'columns'}};
        push @foreign_keys, {
            'name'           => $key->{'name'},
            'schema'         => $from->{'schema'},
            'table'          => $from->{'name'},
            'columns'        => $key->{'columns'},
            'target_schema'  => $to->{'schema'},
            'target_table'   => $to->{'name'},
            'target_columns' => $key->{'target_columns'},
            'on_update'      => $ACTION{$key->{'on_update'}} // $key->{'on_update'},
            'on_delete'      => $ACTION{$key->{'on_delete'}} // $key->{'on_delete'},
            'one_to_one'     => $unique{$key->{'oid'}}{join "\0", sort @{$key->{'columns'}}}                     ? \1 : \0,
            'optional'       => (grep { $columns->{$_} && !${$columns->{$_}{'not_null'}} } @{$key->{'columns'}}) ? \1 : \0,
            'many_to_many'   => $links->{"$key->{'oid'}\0$key->{'name'}"}                                       ? \1 : \0,
        };
    }
    delete $_->{'oid'} for values %tables;
    return {
        'tables'       => [sort { $a->{'schema'} cmp $b->{'schema'} || $a->{'name'} cmp $b->{'name'}; } values %tables],
        'foreign_keys' =>
            [sort { $a->{'schema'} cmp $b->{'schema'} || $a->{'table'} cmp $b->{'table'} || $a->{'name'} cmp $b->{'name'}; } @foreign_keys],
        'truncated'  => $state->{'truncated'} ? \1 : \0,
        'max_tables' => $MAX_TABLES,
    };
}

# Junction tables of n:m relationships: a primary key or UNIQUE constraint
# made up of the columns of exactly two foreign keys, neither of them
# covering it alone. Returns ({oid => 1}, {"oid\0foreign key name" => 1}).
sub _junctions ($keys) {
    my %foreign;
    push @{$foreign{$_->{'oid'}}}, $_ for grep { $_->{'type'} eq 'f' } @{$keys};
    my (%tables, %links);
    for my $key (grep { $_->{'type'} ne 'f' && $foreign{$_->{'oid'}} } @{$keys}) {
        my %in_key   = map { $_ => 1 } @{$key->{'columns'}};
        my @covering = grep {
            all { $in_key{$_} } @{$_->{'columns'}}
        } @{$foreign{$key->{'oid'}}};
        next if @covering != 2 || any { @{$_->{'columns'}} == keys %in_key } @covering;
        my %union = map { $_ => 1 } map { @{$_->{'columns'}} } @covering;
        next if keys %union != keys %in_key;
        $tables{$key->{'oid'}} = 1;
        $links{"$key->{'oid'}\0$_->{'name'}"} = 1 for @covering;
    }
    return (\%tables, \%links);
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::ERD - Catalog data for entity-relationship diagrams

=cut

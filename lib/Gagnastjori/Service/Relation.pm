package Gagnastjori::Service::Relation;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter   qw(import);
use Mojo::JSON qw(from_json);
use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK = qw(relation_p is_editable readable_columns column_json query_source_p);

# Relation metadata: kind and row estimate (PostgreSQL 14+ catalogs).
my $SQL_RELATION = <<~'SQL';
  SELECT c.oid,
         c.relkind,
         CASE WHEN c.reltuples < 0 THEN NULL ELSE c.reltuples::bigint END AS estimated_rows
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
  SQL

my $SQL_COLUMNS = <<~'SQL';
  SELECT a.attname AS name,
         a.attnum AS position,
         t.typname AS type,
         pg_catalog.format_type(a.atttypid, a.atttypmod) AS data_type,
         NOT a.attnotnull AS nullable,
         a.attidentity <> '' AS is_identity,
         a.attgenerated <> '' AS is_generated,
         (a.atthasdef OR a.attidentity <> '') AS has_default,
         COALESCE(pk.key_position, 0) AS pk_position,
         pg_catalog.has_column_privilege(a.attrelid, a.attnum, 'SELECT') AS can_select,
         pg_catalog.has_column_privilege(a.attrelid, a.attnum, 'INSERT') AS can_insert,
         pg_catalog.has_column_privilege(a.attrelid, a.attnum, 'UPDATE') AS can_update
    FROM pg_catalog.pg_attribute a
    JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
    LEFT JOIN LATERAL (
      -- int2vector keeps its lower bound 0 when cast: make the position 1-based
      SELECT array_position(i.indkey::int2[], a.attnum) - array_lower(i.indkey::int2[], 1) + 1 AS key_position
        FROM pg_catalog.pg_index i
       WHERE i.indrelid = a.attrelid AND i.indisprimary
    ) pk ON true
   WHERE a.attrelid = $1 AND a.attnum > 0 AND NOT a.attisdropped
   ORDER BY a.attnum
  SQL

# Identifiers quoted the way EXPLAIN VERBOSE prints them
my $SQL_QUOTE_IDENTS = <<~'SQL';
  SELECT pg_catalog.quote_ident($1),
         ARRAY(SELECT pg_catalog.quote_ident(n) FROM unnest($2::text[]) WITH ORDINALITY u(n, i) ORDER BY i)
  SQL

# Plan nodes that pass the rows of a single base relation through unchanged
my %ROW_PRESERVING_NODES = map { $_ => 1 } (
    'Seq Scan', 'Index Scan', 'Index Only Scan', 'Bitmap Heap Scan', 'Bitmap Index Scan', 'Tid Scan',
    'Tid Range Scan', 'Sample Scan', 'Sort', 'Incremental Sort', 'Limit', 'Gather', 'Gather Merge',
    'Result',
);

# Resolves { oid, relkind, estimated_rows, columns => [...], pk_columns => [...] };
# rejects with a 404 Gagnastjori::Exception if the relation does not exist.
sub relation_p ($database, $schema, $table) {
    my %relation;
    return query_checked_p($database, $SQL_RELATION, $schema, $table)->then(sub ($results) {
        my $row = $results->hash or
            Gagnastjori::Exception->throw(404, 'Relation not found', 'detail' => qq{"$schema"."$table" does not exist});
        %relation = %{$row};
        return query_checked_p($database, $SQL_COLUMNS, $row->{'oid'});
    })->then(sub ($results) {
        my $columns = $results->hashes->to_array;
        $relation{'columns'}    = $columns;
        $relation{'pk_columns'} = [
            map { $_->{'name'} }
            sort { $a->{'pk_position'} <=> $b->{'pk_position'}; } grep { $_->{'pk_position'} } @{$columns},
        ];
        return \%relation;
    });
}

# Rows can be changed and deleted: an ordinary or partitioned table with
# primary key whose key columns the role may read (UPDATE and DELETE read
# them in WHERE)
sub is_editable ($relation) {
    my %readable = map { $_->{'name'} => 1 } grep { $_->{'can_select'} // 1 } @{$relation->{'all_columns'} // $relation->{'columns'}};
    return @{$relation->{'pk_columns'}} &&
        $relation->{'relkind'} =~ m/\A[rp]\z/x &&
        !grep { !$readable{$_} } @{$relation->{'pk_columns'}};
}

# The relation with only the columns the role may read ("columns"); all of
# them stay in "all_columns". Without any readable column: 403 (42501).
sub readable_columns ($relation) {
    my @readable = grep { $_->{'can_select'} // 1 } @{$relation->{'columns'}};
    Gagnastjori::Exception->throw(
        403, 'Permission denied', 'sqlstate' => '42501',
        'detail' => 'The role may read no column of this relation',
    ) if !@readable && @{$relation->{'columns'}};
    return {%{$relation}, 'columns' => \@readable, 'all_columns' => $relation->{'columns'}};
}

sub column_json ($column) {
    return {
        'name'           => $column->{'name'},
        'type'           => $column->{'type'},
        'data_type'      => $column->{'data_type'},
        'position'       => $column->{'position'} + 0,
        'nullable'       => $column->{'nullable'}     ? \1 : \0,
        'is_identity'    => $column->{'is_identity'}  ? \1 : \0,
        'is_generated'   => $column->{'is_generated'} ? \1 : \0,
        'has_default'    => $column->{'has_default'}  ? \1 : \0,
        'is_primary_key' => $column->{'pk_position'}  ? \1 : \0,

        # Column privileges of the server profile's role (unknown: allowed)
        'can_insert' => ($column->{'can_insert'} // 1) ? \1 : \0,
        'can_update' => ($column->{'can_update'} // 1) ? \1 : \0,
    };
}

# Find out whether the rows of a query result can be edited in place: the
# query reads exactly one table with primary key, every result column is a
# plain column of it under its own name, and all primary key columns are
# part of the result. Decided from EXPLAIN (VERBOSE) without running the
# query again. Resolves { schema, table, pk_columns, columns } or with no
# value; never rejects (any error means "not editable").
sub query_source_p ($database, $sql, $names) {
    my %seen;
    return Mojo::Promise->resolve if !@{$names} || grep { $seen{$_}++ } @{$names};

    my $source;
    return query_checked_p($database, "EXPLAIN (VERBOSE, FORMAT JSON) $sql")->then(sub ($results) {
        my $plan = _decode_plan($results->array->[0]);
        $source = _single_relation($plan) or return;
        return query_checked_p($database, $SQL_QUOTE_IDENTS, $source->{'alias'}, $names)->then(sub ($quoted) {
            my ($alias, $columns) = @{$quoted->array};
            my $output = $plan->{'Output'} // [];
            return if @{$output} != @{$columns};

            # Column references are qualified only if the query has more than one range table entry
            return if grep { $output->[$_] ne "$alias.$columns->[$_]" && $output->[$_] ne $columns->[$_] } 0 .. $#{$columns};
            return relation_p($database, $source->{'schema'}, $source->{'table'});
        });
    })->then(
        sub ($relation = undef) {
            return if !$relation || !is_editable($relation);
            my %in_result = map { $_ => 1 } @{$names};
            return if grep { !$in_result{$_} } @{$relation->{'pk_columns'}};
            return {
                'schema'     => $source->{'schema'},
                'table'      => $source->{'table'},
                'pk_columns' => $relation->{'pk_columns'},
                'columns'    => [map { column_json($_) } @{$relation->{'columns'}}],
            };
        },
    )->catch(sub ($err) {
        return;
    });
}

sub _decode_plan ($json) {
    my $explain = ref $json ? $json : from_json($json);
    return ref $explain eq 'ARRAY' && ref $explain->[0] eq 'HASH' ? $explain->[0]{'Plan'} : undef;
}

# The one base relation the plan reads ({ schema, table, alias }), or undef
# if the plan joins, aggregates, uses subplans or anything else.
sub _single_relation ($plan) {
    return if ref $plan ne 'HASH';
    my @nodes = _plan_nodes($plan);
    return if grep { !_passes_rows_through($_) } @nodes;
    my @relations = grep { defined $_->{'Relation Name'} } @nodes;
    return if @relations != 1;
    my $relation = $relations[0];
    return if !defined $relation->{'Schema'} || !defined $relation->{'Alias'};
    return {'schema' => $relation->{'Schema'}, 'table' => $relation->{'Relation Name'}, 'alias' => $relation->{'Alias'}};
}

# Node passes rows through unchanged and is no subplan (InitPlan/SubPlan)
sub _passes_rows_through ($node) {
    return $ROW_PRESERVING_NODES{$node->{'Node Type'} // ''} &&
        ($node->{'Parent Relationship'} // '') !~ m/\A(?:InitPlan|SubPlan)\z/x;
}

# A plan node and all nodes below it (depth first)
sub _plan_nodes ($node) {
    return ($node, map { _plan_nodes($_) } @{$node->{'Plans'} // []});
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Relation - Relation metadata and editability of query results

=head1 DESCRIPTION

C<relation_p> reads columns and primary key of a table, view or
materialized view. C<query_source_p> decides from C<EXPLAIN (VERBOSE,
FORMAT JSON)> whether the rows of a query result come unchanged from one
table with a primary key, so that the query tool can edit and delete them
through the table data endpoints.

=cut

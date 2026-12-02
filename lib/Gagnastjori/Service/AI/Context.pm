package Gagnastjori::Service::AI::Context;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter   qw(import);
use List::Util qw(pairs);
use Mojo::JSON qw(to_json);
use Mojo::Promise;

use Gagnastjori::Service::ERD       qw(diagram_p shown);
use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK = qw(context_p format_context names_in);

# Schema context for the AI assistant: a compact, stable (sorted) text with
# tables and views, their columns, keys and foreign keys - and, only when the
# user allows it, a few sample rows per table.
#
#   context_p($database, { schema?, tables?: [[schema, name], ...], sql?, sample_rows?, statistics? })
#   → promise of { text, tables, views, truncated, matched, relations: [[schema, name], ...] }
#
# With sql (and without tables) only the tables and views named in the SQL
# are described; the names of all others are listed, so the assistant can
# tell a missing table from one left out. If the SQL names none of them, all
# are described (matched: 0).
#
# statistics (task "optimize") adds, for the described tables and
# materialized views, the estimated row count (reltuples), the size, scan
# counters, when they were last analyzed, their indexes (pg_get_indexdef,
# size, scans) and the planner statistics of their columns (pg_stats:
# null_frac, n_distinct, correlation).

my $MAX_TABLES       = 80;
my $MAX_SAMPLE_TABLE = 20;
my $SAMPLE_ROWS      = 3;
my $MAX_VALUE        = 40;
my $MAX_COMMENT      = 200;
my $MAX_OTHER_NAMES  = 300;
my $MAX_INDEXES      = 30;

# Identifiers in SQL: "quoted" (exact) or plain words (folded to lower case)
my $QUOTED_NAME = qr/"((?:[^"]|"")+)"/x;
my $PLAIN_NAME  = qr/([[:alpha:]_][[:alnum:]_\$]*)/x;

# Columns never sent as sample values (name contains one of these; the
# option sensitive adds more). Column grants or views in PostgreSQL are the
# reliable way to keep data away from a user.
my @SENSITIVE = qw(
    pass secret token apikey api_key salt hash credential private
    mail phone mobile fax iban bic account card cvv salary wage income tax ssn
    birth address street zip postcode passport license
);

my $SQL_VIEWS = <<~'SQL';
  SELECT n.nspname AS schema, c.relname AS name, c.relkind = 'm' AS materialized,
         pg_catalog.obj_description(c.oid, 'pg_class') AS comment,
         ARRAY(SELECT a.attname || ' ' || pg_catalog.format_type(a.atttypid, a.atttypmod)
                 FROM pg_catalog.pg_attribute a
                WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum) AS columns
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE c.relkind IN ('v', 'm')
     AND ($1::text IS NULL AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' OR n.nspname = $1)
   ORDER BY n.nspname, c.relname
   LIMIT $2
  SQL

# Statistics of tables and materialized views, given as two arrays (schemas, names)
my $SQL_STATISTICS = <<~'SQL';
  SELECT n.nspname AS schema, c.relname AS name, c.relkind = 'm' AS materialized,
         c.reltuples::bigint AS estimated_rows, pg_catalog.pg_size_pretty(pg_catalog.pg_total_relation_size(c.oid)) AS total_size,
         s.seq_scan, s.idx_scan, s.n_live_tup, s.n_dead_tup,
         to_char(GREATEST(s.last_analyze, s.last_autoanalyze) AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI') AS last_analyzed,
         ARRAY(SELECT pg_catalog.pg_get_indexdef(i.indexrelid) || ' -- ' ||
                      pg_catalog.pg_size_pretty(pg_catalog.pg_relation_size(i.indexrelid)) ||
                      COALESCE(', ' || si.idx_scan || ' scans', '') ||
                      CASE WHEN i.indisprimary THEN ', primary key' ELSE '' END ||
                      CASE WHEN NOT i.indisvalid THEN ', INVALID' ELSE '' END
                 FROM pg_catalog.pg_index i
                 LEFT JOIN pg_catalog.pg_stat_all_indexes si ON si.indexrelid = i.indexrelid
                WHERE i.indrelid = c.oid
                ORDER BY i.indisprimary DESC, i.indexrelid
                LIMIT $3) AS indexes,
         ARRAY(SELECT st.attname || ' null_frac=' || round(st.null_frac::numeric, 2) ||
                      ' n_distinct=' || round(st.n_distinct::numeric, 2) ||
                      COALESCE(' correlation=' || round(st.correlation::numeric, 2), '')
                 FROM pg_catalog.pg_stats st
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attname = st.attname
                WHERE st.schemaname = n.nspname AND st.tablename = c.relname AND NOT st.inherited
                ORDER BY a.attnum) AS column_statistics
    FROM unnest($1::text[], $2::text[]) AS wanted(schema, name)
    JOIN pg_catalog.pg_namespace n ON n.nspname = wanted.schema
    JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = wanted.name AND c.relkind IN ('r', 'p', 'm')
    LEFT JOIN pg_catalog.pg_stat_all_tables s ON s.relid = c.oid
   ORDER BY n.nspname, c.relname
  SQL

sub context_p ($database, $options = {}) {
    my %state;
    my $schema = $options->{'schema'};

    # visible: optional filter (schema, name) of the objects the user may see
    return diagram_p($database, {'schema' => $schema, 'visible' => $options->{'visible'}})->then(sub ($diagram) {
        $state{'diagram'} = $diagram;
        return query_checked_p($database, $SQL_VIEWS, $schema, $MAX_TABLES + 1);
    })->then(sub ($results) {
        $state{'views'} = [grep { shown($options, $_) } @{$results->hashes->to_array}];
        my $names = !$options->{'tables'} && defined $options->{'sql'} ? names_in($options->{'sql'}) : undef;
        _select(\%state, $options->{'tables'}, $names);
        return $options->{'statistics'} ? _statistics_p($database, $state{'tables'}, $state{'views'}) : [];
    })->then(sub ($statistics) {
        $state{'statistics'} = $statistics;
        return $options->{'sample_rows'} ? _samples_p($database, $state{'tables'}, $options) : {};
    })->then(sub ($samples) {
        my %version = ('server_version' => $database->dbh->{'pg_server_version'});
        return {
            'text'      => format_context({%state, 'samples' => $samples, %version}),
            'tables'    => scalar @{$state{'tables'}},
            'views'     => scalar @{$state{'views'}},
            'truncated' => $state{'truncated'} ? 1 : 0,
            'matched'   => $state{'matched'}   ? 1 : 0,
            'relations' => [map { [$_->{'schema'}, $_->{'name'}] } @{$state{'tables'}}, @{$state{'views'}}],
        };
    });
}

# Names that may refer to tables or views in SQL: { name => 1 }
sub names_in ($sql) {
    my %names;
    for my $pair (pairs $sql =~ m/$QUOTED_NAME|$PLAIN_NAME/gx) {
        my ($quoted, $plain) = @{$pair};
        $names{defined $quoted ? $quoted =~ s/""/"/grx : lc $plain} = 1;
    }
    return \%names;
}

# Keep the chosen tables (or those named in the SQL, or all), at most
# $MAX_TABLES tables and views
sub _select ($state, $chosen, $names = undef) {
    my $diagram = $state->{'diagram'};
    my @tables  = grep { !${$_->{'external'}} } @{$diagram->{'tables'}};
    my @views   = @{$state->{'views'}};
    if ($chosen) {
        my %wanted = map { ("$_->[0]\0$_->[1]" => 1) } @{$chosen};
        @tables = grep { $wanted{"$_->{'schema'}\0$_->{'name'}"} } @{$diagram->{'tables'}};
        @views  = grep { $wanted{"$_->{'schema'}\0$_->{'name'}"} } @views;
    } elsif ($names) {
        my @named_tables = grep { $names->{$_->{'name'}} } @tables;
        my @named_views  = grep { $names->{$_->{'name'}} } @views;
        if (@named_tables || @named_views) {
            my %named  = map { ("$_->{'schema'}\0$_->{'name'}" => 1) } @named_tables, @named_views;
            my @others = map { "$_->{'schema'}.$_->{'name'}" } grep { !$named{"$_->{'schema'}\0$_->{'name'}"} } @tables, @views;
            $state->{'others'}  = [sort @others];
            $state->{'matched'} = 1;
            @tables             = @named_tables;
            @views              = @named_views;
        }
    }
    my $truncated = ${$diagram->{'truncated'}} || @tables + @views > $MAX_TABLES;
    splice @tables, $MAX_TABLES           if @tables > $MAX_TABLES;
    splice @views,  $MAX_TABLES - @tables if @tables + @views > $MAX_TABLES;
    my %kept = map { ("$_->{'schema'}\0$_->{'name'}" => 1) } @tables;
    $state->{'tables'}       = \@tables;
    $state->{'views'}        = \@views;
    $state->{'truncated'}    = $truncated;
    $state->{'foreign_keys'} = [grep { $kept{"$_->{'schema'}\0$_->{'table'}"} } @{$diagram->{'foreign_keys'}}];
    $state->{'hidden'}       = @{$diagram->{'tables'}} - @tables;
    return;
}

# Statistics of the described tables and materialized views (no rights: none)
sub _statistics_p ($database, $tables, $views) {
    my @relations = (@{$tables}, grep { $_->{'materialized'} } @{$views});
    return Mojo::Promise->resolve([]) if !@relations;
    return query_checked_p($database, $SQL_STATISTICS, [map { $_->{'schema'} } @relations], [map { $_->{'name'} } @relations], $MAX_INDEXES)
        ->then(sub ($results) {
        $results->hashes->to_array;
        })->catch(sub { []; });
}

# A few rows per table (sensitive columns left out), one table after another.
# Options: may_read (code ref: may the user read the rows of schema, table;
# tables without the right get no samples), sensitive (more name parts).
sub _samples_p ($database, $tables, $options = {}) {
    my %samples;
    my $chain     = Mojo::Promise->resolve;
    my $dbh       = $database->dbh;
    my $may_read  = $options->{'may_read'}  // sub (@ignored) { 1; };
    my $extra     = $options->{'sensitive'} // [];
    my @sensitive = (@SENSITIVE, map { lc } ref $extra eq 'ARRAY' ? @{$extra} : ($extra));
    my @sampled   = grep { @{$_->{'columns'}} && $may_read->($_->{'schema'}, $_->{'name'}) } @{$tables};
    splice @sampled, $MAX_SAMPLE_TABLE if @sampled > $MAX_SAMPLE_TABLE;

    for my $table (@sampled) {
        my @columns = grep { !_sensitive($_->{'name'}, \@sensitive) } @{$table->{'columns'}};
        next if !@columns;
        my $sql =
            'SELECT ' .
            join(', ', map { $dbh->quote_identifier($_->{'name'}) . '::text' } @columns) .
            ' FROM ' .
            $dbh->quote_identifier($table->{'schema'}) . q{.} .
            $dbh->quote_identifier($table->{'name'}) .
            " LIMIT $SAMPLE_ROWS";
        $chain = $chain->then(sub { query_checked_p($database, $sql); })->then(sub ($results) {
            my $rows = $results->arrays->to_array;
            $samples{"$table->{'schema'}.$table->{'name'}"} = {
                'columns' => [map { $_->{'name'} } @columns],
                'rows'    => [map { [map { defined ? _cut($_, $MAX_VALUE) : undef } @{$_}] } @{$rows}],
            } if @{$rows};
        })->catch(sub { }); # no rights on a table: no samples, no failure
    }
    return $chain->then(sub { \%samples; });
}

# The context text (also used by the tests)
sub format_context ($state) {
    my @lines;
    if (my $version = $state->{'server_version'}) {
        push @lines, sprintf 'PostgreSQL %d.%d', int($version / 10_000), $version % 10_000; ## no critic (ProhibitMagicNumbers) - server_version_num format
    }
    push @lines, 'Schema context (one line per table or view: name(column type [PK] [NOT NULL] [UNIQUE], ...)):';
    for my $table (@{$state->{'tables'}}) {
        my $columns = join ', ', map {
            join q{ }, $_->{'name'}, $_->{'type'}, (${$_->{'primary_key'}} ? 'PK' : ()),
                (${$_->{'not_null'}} && !${$_->{'primary_key'}} ? 'NOT NULL' : ()),
                (${$_->{'unique'}}                              ? 'UNIQUE'   : ())
        } @{$table->{'columns'}};
        push @lines, "TABLE $table->{'schema'}.$table->{'name'}($columns)" . _comment($table->{'comment'});
    }
    for my $view (@{$state->{'views'}}) {
        push @lines,
            ($view->{'materialized'} ? 'MATERIALIZED VIEW' : 'VIEW') .
            " $view->{'schema'}.$view->{'name'}(" .
            join(', ', @{$view->{'columns'}}) . ')' .
            _comment($view->{'comment'});
    }
    push @lines, '(no tables or views)'                             if !@{$state->{'tables'}} && !@{$state->{'views'}};
    push @lines, '... and more tables or views that are not listed' if $state->{'truncated'};
    if (my $others = $state->{'others'}) {
        my @names = @{$others};
        my $more  = @names > $MAX_OTHER_NAMES ? splice @names, $MAX_OTHER_NAMES : 0;
        push @lines, q{},
            @names ? 'Other tables and views of the database (not described above): ' . join(', ', @names) . ($more ? ', ...' : q{}) :
            'The database has no other tables or views.';
    }
    if (@{$state->{'foreign_keys'} // []}) {
        push @lines, q{}, 'Foreign keys:';
        for my $key (@{$state->{'foreign_keys'}}) {
            push @lines,
                "$key->{'schema'}.$key->{'table'}(" .
                join(', ', @{$key->{'columns'}}) .
                ") -> $key->{'target_schema'}.$key->{'target_table'}(" .
                join(', ', @{$key->{'target_columns'}}) . ')' .
                ($key->{'on_delete'} ne 'NO ACTION' ? " ON DELETE $key->{'on_delete'}" : q{});
        }
    }
    if (@{$state->{'statistics'} // []}) {
        push @lines, q{}, 'Statistics (estimated rows from reltuples, total size with indexes, scans since the statistics were reset):';
        for my $relation (@{$state->{'statistics'}}) {
            my @facts = (
                ($relation->{'estimated_rows'} >= 0 ? "~$relation->{'estimated_rows'} rows" : 'row count unknown'),
                $relation->{'total_size'},
                (
                    defined $relation->{'seq_scan'} ?
                        ("$relation->{'seq_scan'} sequential scans", ($relation->{'idx_scan'} // 0) . ' index scans') :
                        ()
                ),
                ($relation->{'n_dead_tup'} ? "$relation->{'n_dead_tup'} dead rows" : ()),
                'last analyzed ' . ($relation->{'last_analyzed'} ? "$relation->{'last_analyzed'} UTC" : 'never'),
            );
            push @lines, "$relation->{'schema'}.$relation->{'name'}: " . join ', ', @facts;
            push @lines, map { "  INDEX $_" } @{$relation->{'indexes'}};
            push @lines, '  (no indexes)' if !@{$relation->{'indexes'}};
            push @lines, '  Columns: ' . join '; ', @{$relation->{'column_statistics'}} if @{$relation->{'column_statistics'}};
        }
    }
    my $samples = $state->{'samples'} // {};
    if (%{$samples}) {
        push @lines, q{}, 'Sample rows (values cut to 40 characters, JSON arrays in column order):';
        for my $name (sort keys %{$samples}) {
            push @lines, "$name (" . join(', ', @{$samples->{$name}{'columns'}}) . '):';
            push @lines, map { q{  } . to_json($_) } @{$samples->{$name}{'rows'}};
        }
    }
    return join "\n", @lines;
}

sub _sensitive ($name, $parts = \@SENSITIVE) {
    my $lower = lc $name;
    return grep { index($lower, $_) >= 0 } @{$parts};
}

sub _comment ($comment) {
    return defined $comment && length $comment ? ' -- ' . _cut($comment =~ s/\s+/ /gxr, $MAX_COMMENT) : q{};
}

sub _cut ($text, $max) {
    return length $text > $max ? substr($text, 0, $max - 1) . '…' : $text;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::AI::Context - Schema context for the AI assistant

=cut

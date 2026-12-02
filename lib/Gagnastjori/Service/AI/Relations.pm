package Gagnastjori::Service::AI::Relations;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter   qw(import);
use Mojo::JSON qw(true false);
use Mojo::Promise;

use Gagnastjori::Plugin::Errors;
use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK = qw(check_relations_p catalog_p validate_suggestions violations_p);

# Foreign key suggestions of the AI assistant (task "relations", parsed by
# Service::AI::Suggestion) checked against the database before they are
# shown:
#
#   check_relations_p($database, \@suggestions, { check_data?, timeout_ms? })
#   → promise of the suggestions, each with valid (true/false), problem and
#     problem_detail when not valid, the schemas filled in and target_columns
#     resolved to the primary key when not given; with check_data also
#     violations (rows of the source without a matching target row, at most
#     $MAX_VIOLATIONS, violations_more when there are more) or check_error.
#
# A suggestion is valid when both tables exist (unqualified names: in exactly
# one schema that is not a system schema), all columns exist, the target
# columns are the primary key or have a UNIQUE constraint or index (without
# condition or expressions), the column types are compatible (the same type,
# or both numbers, both strings or both date/time types) and no foreign key
# with the same columns and target exists yet or comes earlier in the list.
# Problems: syntax, not_foreign_key, table_not_found, table_ambiguous,
# target_not_found, target_ambiguous, column_not_found, target_column_not_found,
# column_count, no_primary_key, target_not_unique, type_mismatch, exists,
# duplicate.

my $MAX_VIOLATIONS = 1000;

# Type categories (pg_type.typcategory) whose types compare with each other
my %COMPARABLE_CATEGORY = map { $_ => 1 } qw(N S D);

# Tables (and partitioned tables) by schema (NULL: any schema except the
# system ones) and name: columns, unique keys and foreign keys
my $SQL_CATALOG = <<~'SQL';
  SELECT c.oid, n.nspname AS schema, c.relname AS name,
         (SELECT json_agg(json_build_object('name', a.attname, 'type', pg_catalog.format_type(a.atttypid, a.atttypmod),
                                            'type_oid', a.atttypid, 'category', ty.typcategory) ORDER BY a.attnum)
            FROM pg_catalog.pg_attribute a
            JOIN pg_catalog.pg_type ty ON ty.oid = a.atttypid
           WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped) AS columns,
         (SELECT json_agg(json_build_object('primary', i.indisprimary,
                   'columns', (SELECT json_agg(a.attname ORDER BY k.ord)
                                 FROM unnest(i.indkey::int2[]) WITH ORDINALITY AS k(attnum, ord)
                                 JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = k.attnum
                                WHERE k.ord <= i.indnkeyatts)))
            FROM pg_catalog.pg_index i
           WHERE i.indrelid = c.oid AND i.indisunique AND i.indisvalid AND i.indpred IS NULL AND i.indexprs IS NULL) AS unique_keys,
         (SELECT json_agg(json_build_object('name', con.conname, 'target_oid', con.confrelid,
                   'columns', (SELECT json_agg(a.attname ORDER BY k.ord)
                                 FROM unnest(con.conkey) WITH ORDINALITY AS k(attnum, ord)
                                 JOIN pg_catalog.pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.attnum),
                   'target_columns', (SELECT json_agg(a.attname ORDER BY k.ord)
                                        FROM unnest(con.confkey) WITH ORDINALITY AS k(attnum, ord)
                                        JOIN pg_catalog.pg_attribute a ON a.attrelid = con.confrelid AND a.attnum = k.attnum)))
            FROM pg_catalog.pg_constraint con
           WHERE con.conrelid = c.oid AND con.contype = 'f') AS foreign_keys
    FROM (SELECT DISTINCT * FROM unnest($1::text[], $2::text[]) AS w(schema, name)) AS w
    JOIN pg_catalog.pg_namespace n
      ON (w.schema IS NULL AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' OR n.nspname = w.schema)
    JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = w.name
   WHERE c.relkind IN ('r', 'p')
   ORDER BY n.nspname, c.relname
  SQL

sub check_relations_p ($database, $suggestions, $options = {}) {
    return catalog_p($database, $suggestions)->then(sub ($catalog) {
        my $checked = validate_suggestions($suggestions, $catalog);
        return $checked if !$options->{'check_data'};
        my $chain    = Mojo::Promise->resolve;
        my $may_read = $options->{'may_read'} // sub (@ignored) { 1; };

        # Counting rows reads both tables: only where the user may read them
        my @readable =
            grep { $_->{'valid'} && $may_read->($_->{'schema'}, $_->{'table'}) && $may_read->($_->{'target_schema'}, $_->{'target_table'}) }
            @{$checked};
        for my $suggestion (@readable) {
            $chain = $chain->then(sub { violations_p($database, $suggestion, $options->{'timeout_ms'}); })->then(sub ($count) {
                $suggestion->{'violations'}      = $count > $MAX_VIOLATIONS ? $MAX_VIOLATIONS : $count;
                $suggestion->{'violations_more'} = $count > $MAX_VIOLATIONS ? true            : false;
                return;
            })->catch(sub ($message) {
                $suggestion->{'check_error'} = $message =~ s/\s+\z//rx;
                return;
            });
        }
        return $chain->then(sub { $checked; });
    });
}

# Promise of the tables named in the suggestions (rows of $SQL_CATALOG)
sub catalog_p ($database, $suggestions) {
    my (@schemas, @names);
    for my $suggestion (grep { !$_->{'problem'} } @{$suggestions}) {
        push @schemas, $suggestion->{'schema'}, $suggestion->{'target_schema'};
        push @names,   $suggestion->{'table'},  $suggestion->{'target_table'};
    }
    return Mojo::Promise->resolve([]) if !@names;
    return query_checked_p($database, $SQL_CATALOG, \@schemas, \@names)->then(sub ($results) {
        my %seen; # a table may be named with and without its schema
        return [grep { !$seen{$_->{'oid'}}++ } @{$results->expand->hashes->to_array}];
    });
}

# The suggestions checked against the catalog (copies, see above)
sub validate_suggestions ($suggestions, $catalog) {
    my @checked;
    my %suggested; # source oid, columns, target oid of the valid ones so far
    for my $original (@{$suggestions}) {
        my %suggestion = %{$original};
        my ($problem, $detail) = $suggestion{'problem'} ? ($suggestion{'problem'}) : _check(\%suggestion, $catalog, \%suggested);
        if ($problem) {
            $suggestion{'valid'}          = false;
            $suggestion{'problem'}        = $problem;
            $suggestion{'problem_detail'} = $detail if defined $detail;
        } else {
            $suggestion{'valid'} = true;
        }
        push @checked, \%suggestion;
    }
    return \@checked;
}

# (problem, detail) or an empty list; fills in schemas and target columns
sub _check ($suggestion, $catalog, $suggested) {
    my ($source, $source_problem) = _find($catalog, $suggestion->{'schema'}, $suggestion->{'table'});
    return ("table_$source_problem", _label($suggestion->{'schema'}, $suggestion->{'table'})) if !$source;
    my ($target, $target_problem) = _find($catalog, $suggestion->{'target_schema'}, $suggestion->{'target_table'});
    return ("target_$target_problem", _label($suggestion->{'target_schema'}, $suggestion->{'target_table'})) if !$target;
    $suggestion->{'schema'}        = $source->{'schema'};
    $suggestion->{'target_schema'} = $target->{'schema'};

    my %source_column = map { ($_->{'name'} => $_) } @{$source->{'columns'} // []};
    my %target_column = map { ($_->{'name'} => $_) } @{$target->{'columns'} // []};
    my @unique        = @{$target->{'unique_keys'} // []};
    if (!@{$suggestion->{'target_columns'} // []}) {
        my ($primary) = grep { $_->{'primary'} } @unique;
        return ('no_primary_key', _label($target->{'schema'}, $target->{'name'})) if !$primary;
        $suggestion->{'target_columns'} = [@{$primary->{'columns'}}];
    }
    my @columns        = @{$suggestion->{'columns'}};
    my @target_columns = @{$suggestion->{'target_columns'}};
    for my $name (@columns) {
        return ('column_not_found', _label($source->{'schema'}, $source->{'name'}) . ".$name") if !$source_column{$name};
    }
    for my $name (@target_columns) {
        return ('target_column_not_found', _label($target->{'schema'}, $target->{'name'}) . ".$name") if !$target_column{$name};
    }
    return ('column_count', scalar(@columns) . ' → ' . scalar(@target_columns)) if @columns != @target_columns;

    my $wanted = join "\0", sort @target_columns;
    return ('target_not_unique', join ', ', @target_columns)
        if !grep { join("\0", sort @{$_->{'columns'} // []}) eq $wanted } @unique;
    for my $index (0 .. $#columns) {
        my ($from, $to) = ($source_column{$columns[$index]}, $target_column{$target_columns[$index]});
        return ('type_mismatch', "$from->{'name'} $from->{'type'} → $to->{'name'} $to->{'type'}") if !_compatible($from, $to);
    }

    my $signature = join "\0", $source->{'oid'}, @columns, '>', $target->{'oid'}, @target_columns;
    for my $existing (@{$source->{'foreign_keys'} // []}) {
        my $other = join "\0", $source->{'oid'}, @{$existing->{'columns'}}, '>', $existing->{'target_oid'},
            @{$existing->{'target_columns'}};
        return ('exists', $existing->{'name'}) if $other eq $signature;
    }
    return ('duplicate', undef) if $suggested->{$signature}++;
    return;
}

# (table) or (undef, not_found|ambiguous)
sub _find ($catalog, $schema, $name) {
    my @found = grep { $_->{'name'} eq $name && (!defined $schema || $_->{'schema'} eq $schema) } @{$catalog};
    return $found[0] if @found == 1;
    return (undef, @found ? 'ambiguous' : 'not_found');
}

sub _compatible ($from, $to) {
    return 1 if $from->{'type_oid'} == $to->{'type_oid'};
    return $from->{'category'} eq $to->{'category'} && $COMPARABLE_CATEGORY{$from->{'category'}};
}

sub _label ($schema, $name) {
    return defined $schema ? "$schema.$name" : $name;
}

# Promise of the number of rows of the source whose key (all columns not
# NULL, MATCH SIMPLE) has no target row, counting at most $MAX_VIOLATIONS + 1;
# read only, with statement_timeout, rolled back. Rejected with the message
# of PostgreSQL (e.g. the timeout).
sub violations_p ($database, $suggestion, $timeout_ms = 0) {
    my $dbh   = $database->dbh;
    my $quote = sub ($name) { $dbh->quote_identifier($name); };
    my @pairs =
        map { [$quote->($suggestion->{'columns'}[$_]), $quote->($suggestion->{'target_columns'}[$_])] } 0 .. $#{$suggestion->{'columns'}};
    my $source = $quote->($suggestion->{'schema'}) . q{.} . $quote->($suggestion->{'table'});
    my $target = $quote->($suggestion->{'target_schema'}) . q{.} . $quote->($suggestion->{'target_table'});
    my $sql =
        'SELECT count(*) FROM (SELECT 1 FROM ' .
        $source .
        ' s WHERE ' .
        join(' AND ', map { "s.$_->[0] IS NOT NULL" } @pairs) .
        ' AND NOT EXISTS (SELECT 1 FROM ' .
        $target .
        ' t WHERE ' .
        join(' AND ', map { "t.$_->[1] = s.$_->[0]" } @pairs) . ')' .
        ' LIMIT ' .
        ($MAX_VIOLATIONS + 1) .
        ') AS orphans';
    my $chain = $database->query_p('BEGIN READ ONLY');
    $chain = $chain->then(sub { $database->query_p('SET LOCAL statement_timeout = ' . int $timeout_ms); }) if ($timeout_ms // 0) > 0;
    return $chain->then(sub { query_checked_p($database, $sql); })->then(sub ($results) {
        my $count = $results->array->[0];
        return $database->query_p('ROLLBACK')->then(sub { $count + 0; });
    })->catch(sub ($err) {
        my $message = Gagnastjori::Plugin::Errors::pg_error_info($err, $database)->{'error'};   # before the rollback
        return $database->query_p('ROLLBACK')->catch(sub { })->then(sub { die "$message\n"; }); ## no critic (RequireCarping) - message for the answer
    });
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::AI::Relations - Check foreign key suggestions of the AI assistant against the database

=cut

package Gagnastjori::Controller::TableData;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::Promise;
use Mojo::JSON   qw(to_json);
use Mojo::Util   qw(steady_time);
use Scalar::Util qw(blessed);

use Gagnastjori::Exception;
use Gagnastjori::Plugin::Errors;
use Gagnastjori::Service::PgResults qw(query_checked_p convert_row);
use Gagnastjori::Service::Relation  qw(relation_p is_editable readable_columns column_json);

my $DEFAULT_LIMIT = 100;
my $MAX_LIMIT     = 1000;
my $MAX_DELETE    = 1000;

# Partitioned tables keep no statistics themselves: sum up their leaves.
my $SQL_PARTITION_ESTIMATE = <<~'SQL';
  SELECT sum(c.reltuples)::bigint
    FROM pg_catalog.pg_partition_tree($1) p
    JOIN pg_catalog.pg_class c ON c.oid = p.relid
   WHERE p.isleaf AND c.reltuples >= 0
  SQL

# GET /api/connections/:conn_id/db/:dbname/tables/:schema/:table/data
#   ?limit=100&offset=0&sort_col=name&sort_dir=asc&count=exact
sub read ($self) { ## no critic (ProhibitBuiltinHomonyms) - Mojolicious action name
    my %params = $self->_params or return;
    my ($schema, $table) = ($self->param('schema'), $self->param('table'));

    my $database = eval {
        $self->connmgr->database(
            $self->session_id, $self->current_user->{'id'}, $self->param('conn_id'),
            $self->param('dbname'),
        );
    } or return $self->reply->pg_error($@);

    my $started = steady_time;
    my %page;
    $self->render_later;

    return relation_p($database, $schema, $table)->then(sub ($relation) {

        # Only the columns the role may read (column privileges)
        %page = %{readable_columns($relation)};
        return $self->_check_sort(\%params, \%page);
    })->then(sub {
        return $self->_total_p($database, \%page, \%params);
    })->then(sub ($total) {
        @page{qw(total total_is_estimate)} = @{$total};
        my ($sql, @bind) = $self->_select_sql($database, $schema, $table, \%page, \%params);
        return query_checked_p($database, $sql, @bind);
    })->then(sub ($results) {
        my @types = map { $_->{'type'} } @{$page{'columns'}};
        my $rows  = [map { convert_row($_, \@types) } @{$results->arrays->to_array}];
        $self->render(
            'json' => {
                'schema'     => $schema,
                'table'      => $table,
                'relkind'    => $page{'relkind'},
                'columns'    => [map { column_json($_) } @{$page{'columns'}}],
                'pk_columns' => $page{'pk_columns'},

                # Columns left out: the role may not read them
                'hidden_columns'    => @{$page{'all_columns'}} - @{$page{'columns'}},
                'editable'          => is_editable(\%page) && $self->permitted('data.write') ? \1 : \0,
                'write_permitted'   => $self->permitted('data.write')                        ? \1 : \0,
                'rows'              => $rows,
                'row_count'         => scalar @{$rows},
                'offset'            => $params{'offset'},
                'limit'             => $params{'limit'},
                'sort_col'          => $params{'sort_col'},
                'sort_dir'          => $params{'sort_col'} ? lc $params{'sort_dir'} : undef,
                'total'             => $page{'total'},
                'total_is_estimate' => $page{'total_is_estimate'} ? \1 : \0,
                'duration_ms'       => sprintf('%.1f', (steady_time - $started) * 1000) + 0,
            },
        );
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# POST /api/connections/:conn_id/db/:dbname/tables/:schema/:table/data
#   { "values": { "name": "neu" } }
#
# Inserts one row and answers 201 { row: [...] } with the stored values in
# column order (defaults, identity and generated columns filled in). Columns
# left out get their default; an empty object inserts DEFAULT VALUES.
sub insert ($self) {
    my $json   = $self->req->json;
    my $values = ref $json eq 'HASH' ? $json->{'values'} : undef;
    return $self->reply->json_error(400, 'Invalid request', 'detail' => 'Expected {"values": {...}}')
        if ref $values ne 'HASH';

    my ($schema, $table) = ($self->param('schema'), $self->param('table'));
    my $database = eval {
        $self->connmgr->database(
            $self->session_id, $self->current_user->{'id'}, $self->param('conn_id'),
            $self->param('dbname'),
        );
    } or return $self->reply->pg_error($@);

    my $relation;
    $self->render_later;

    return relation_p($database, $schema, $table)->then(sub ($meta) {
        $relation = readable_columns($meta);
        my ($sql, @bind) = $self->_insert_sql($database, $relation, $values);
        return query_checked_p($database, $sql, @bind);
    })->then(sub ($results) {
        my @types = map { $_->{'type'} } @{$relation->{'columns'}};
        $self->app->log->info(
            sprintf 'User "%s" inserted a row into %s.%s',
            $self->current_user->{'username'}, $schema, $table,
        );
        $self->render('status' => 201, 'json' => {'row' => convert_row($results->arrays->first, \@types)});
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# PATCH /api/connections/:conn_id/db/:dbname/tables/:schema/:table/data
#   { "pk": { "id": 5 }, "changes": { "name": "neu" } }
#
# Updates exactly one row identified by its complete primary key and returns
# it as stored ({ row: [...] } in column order). Identifiers are quoted,
# values bound; PostgreSQL infers parameter types from the columns.
sub update ($self) {
    my $json = $self->req->json;
    my ($key_values, $changes) = ref $json eq 'HASH' ? @{$json}{qw(pk changes)} : ();
    return $self->reply->json_error(400, 'Invalid request', 'detail' => 'Expected {"pk": {...}, "changes": {...}}')
        if ref $key_values ne 'HASH' || ref $changes ne 'HASH' || !%{$key_values} || !%{$changes};

    my ($schema, $table) = ($self->param('schema'), $self->param('table'));
    my $database = eval {
        $self->connmgr->database(
            $self->session_id, $self->current_user->{'id'}, $self->param('conn_id'),
            $self->param('dbname'),
        );
    } or return $self->reply->pg_error($@);

    my ($relation, $in_transaction);
    $self->render_later;

    return relation_p($database, $schema, $table)->then(sub ($meta) {
        $relation = readable_columns($meta);
        my ($sql, @bind) = $self->_update_sql($database, $relation, $key_values, $changes);
        $in_transaction = 1;
        return query_checked_p($database, 'BEGIN')->then(sub { query_checked_p($database, $sql, @bind); });
    })->then(sub ($results) {
        my $rows = $results->arrays->to_array;
        if (@{$rows} != 1) {
            my ($status, $error) = @{$rows} ? (409, 'More than one row would be changed') : (409, 'Row not found');
            Gagnastjori::Exception->throw(
                $status, $error,
                'detail' => @{$rows} ? 'The primary key is not unique' : 'The row was changed or deleted in the meantime',
            );
        }
        return query_checked_p($database, 'COMMIT')->then(sub {
            $in_transaction = 0;
            my @types = map { $_->{'type'} } @{$relation->{'columns'}};
            $self->app->log->info(
                sprintf 'User "%s" updated %s.%s (%s)',
                $self->current_user->{'username'}, $schema, $table, join(', ', sort keys %{$changes}),
            );
            $self->render('json' => {'row' => convert_row($rows->[0], \@types)});
        });
    })->catch(sub ($err) {
        $self->_rollback_and_reply($database, $err, $in_transaction);
    });
}

# DELETE /api/connections/:conn_id/db/:dbname/tables/:schema/:table/data
#   { "pks": [ { "id": 5 }, { "id": 7 } ] }
#
# Deletes the rows identified by their complete primary keys in one
# transaction and answers { deleted: N }. If not every row is found (changed
# or deleted in the meantime) nothing is deleted (409).
sub delete ($self) { ## no critic (ProhibitBuiltinHomonyms) - Mojolicious action name
    my $json = $self->req->json;
    my $keys = ref $json eq 'HASH' ? $json->{'pks'} : undef;
    return $self->reply->json_error(400, 'Invalid request', 'detail' => 'Expected {"pks": [{...}, ...]}')
        if ref $keys ne 'ARRAY' || !@{$keys} || grep { ref $_ ne 'HASH' || !%{$_} } @{$keys};
    return $self->reply->json_error(422, 'Too many rows', 'detail' => "At most $MAX_DELETE rows can be deleted at once")
        if @{$keys} > $MAX_DELETE;

    my ($schema, $table) = ($self->param('schema'), $self->param('table'));
    my $database = eval {
        $self->connmgr->database(
            $self->session_id, $self->current_user->{'id'}, $self->param('conn_id'),
            $self->param('dbname'),
        );
    } or return $self->reply->pg_error($@);

    my ($expected, $in_transaction);
    $self->render_later;

    return relation_p($database, $schema, $table)->then(sub ($relation) {
        my ($sql, @bind);
        ($sql, $expected, @bind) = $self->_delete_sql($database, $relation, $keys);
        $in_transaction = 1;
        return query_checked_p($database, 'BEGIN')->then(sub { query_checked_p($database, $sql, @bind); });
    })->then(sub ($results) {
        my $deleted = $results->rows;
        Gagnastjori::Exception->throw(
            409, 'Row not found',
            'detail' => sprintf('Only %d of %d rows exist; they were changed or deleted in the meantime', $deleted, $expected),
        ) if $deleted != $expected;
        return query_checked_p($database, 'COMMIT')->then(sub {
            $in_transaction = 0;
            $self->app->log->info(
                sprintf 'User "%s" deleted %d rows from %s.%s',
                $self->current_user->{'username'}, $deleted, $schema, $table,
            );
            $self->render('json' => {'deleted' => $deleted + 0});
        });
    })->catch(sub ($err) {
        $self->_rollback_and_reply($database, $err, $in_transaction);
    });
}

# Build DELETE ... WHERE (<pk> = ...) OR (...); duplicate keys count once.
# Returns ($sql, $number_of_distinct_keys, @bind).
sub _delete_sql ($self, $database, $relation, $keys) {
    Gagnastjori::Exception->throw(422, 'Table cannot be edited', 'detail' => 'Only tables with a primary key are editable')
        if !is_editable($relation);
    my @pk_columns = @{$relation->{'pk_columns'}};
    for my $key (@{$keys}) {
        _check_key(\@pk_columns, $key);
    }

    my $dbh = $database->dbh;
    my (%seen, @conditions, @bind);
    for my $key (@{$keys}) {
        my @values = map { _bind_value($key->{$_}) } @pk_columns;
        next if $seen{to_json(\@values)}++;
        my @where;
        for my $index (0 .. $#pk_columns) {
            push @bind,  $values[$index];
            push @where, $dbh->quote_identifier($pk_columns[$index]) . ' = $' . scalar @bind;
        }
        push @conditions, '(' . join(' AND ', @where) . ')';
    }

    my $sql = 'DELETE FROM ' . _qualified($database, $self->param('schema'), $self->param('table')) . ' WHERE ' . join(' OR ', @conditions);
    return ($sql, scalar @conditions, @bind);
}

# A primary key value must name exactly the primary key columns, none NULL
sub _check_key ($pk_columns, $key) {
    my @given = sort keys %{$key};
    Gagnastjori::Exception->throw(
        422, 'Incomplete or invalid primary key',
        'detail' => 'Expected exactly: ' . join(', ', @{$pk_columns}),
    ) if join("\0", @given) ne join("\0", sort @{$pk_columns}) || grep { !defined $key->{$_} } @given;
    return;
}

# Roll back an open transaction, then answer with the (PostgreSQL) error
sub _rollback_and_reply ($self, $database, $err, $in_transaction) {
    my $info = Gagnastjori::Plugin::Errors::pg_error_info($err, $database);                              # before ROLLBACK resets it
    my $done = $in_transaction ? $database->query_p('ROLLBACK')->catch(sub { }) : Mojo::Promise->resolve;
    return $done->then(sub {
        my $status = delete $info->{'status'};
        my $error  = delete $info->{'error'};
        $self->reply->json_error($status, $error, %{$info});
    });
}

# Build INSERT ... (<given columns>) VALUES (...) RETURNING <readable columns>.
sub _insert_sql ($self, $database, $relation, $values) {
    Gagnastjori::Exception->throw(422, 'Table cannot be edited', 'detail' => 'Only tables with a primary key are editable')
        if !is_editable($relation);
    _check_columns($relation, $values);

    my $dbh       = $database->dbh;
    my @names     = sort keys %{$values};
    my @bind      = map { _bind_value($values->{$_}) } @names;
    my $returning = join ', ', map { $dbh->quote_identifier($_->{'name'}) } @{$relation->{'columns'}};
    my $target    = _qualified($database, $self->param('schema'), $self->param('table'));
    my $sql =
        @names ?
        "INSERT INTO $target (" .
        join(', ', map { $dbh->quote_identifier($_) } @names) .
        ') VALUES (' .
        join(', ', map { '$' . $_ } 1 .. @names) . ')' :
        "INSERT INTO $target DEFAULT VALUES";
    return ("$sql RETURNING $returning", @bind);
}

# Columns to be written must exist and must not be generated (unreadable
# ones may be written with the column privilege INSERT or UPDATE)
sub _check_columns ($relation, $values) {
    my %columns = map  { $_->{'name'} => $_ } @{$relation->{'all_columns'} // $relation->{'columns'}};
    my @unknown = grep { !$columns{$_} } sort keys %{$values};
    Gagnastjori::Exception->throw(422, 'Unknown column', 'detail' => join(', ', @unknown)) if @unknown;

    my @generated = grep { $columns{$_}{'is_generated'} } sort keys %{$values};
    Gagnastjori::Exception->throw(422, 'Generated columns cannot be changed', 'detail' => join(', ', @generated))
        if @generated;
    return;
}

# Build UPDATE ... SET ... WHERE <complete pk> RETURNING <readable columns>.
# Dies with Gagnastjori::Exception on invalid input.
sub _update_sql ($self, $database, $relation, $key_values, $changes) {
    my @pk_columns = @{$relation->{'pk_columns'}};
    Gagnastjori::Exception->throw(422, 'Table cannot be edited', 'detail' => 'Only tables with a primary key are editable')
        if !is_editable($relation);

    _check_columns($relation, $changes);

    _check_key(\@pk_columns, $key_values);

    my $dbh = $database->dbh;
    my (@assignments, @where, @bind);
    for my $name (sort keys %{$changes}) {
        push @bind,        _bind_value($changes->{$name});
        push @assignments, $dbh->quote_identifier($name) . ' = $' . scalar @bind;
    }
    for my $name (@pk_columns) {
        push @bind,  _bind_value($key_values->{$name});
        push @where, $dbh->quote_identifier($name) . ' = $' . scalar @bind;
    }
    my $returning = join ', ', map { $dbh->quote_identifier($_->{'name'}) } @{$relation->{'columns'}};

    my $sql =
        'UPDATE ' .
        _qualified($database, $self->param('schema'), $self->param('table')) . ' SET ' .
        join(', ', @assignments) .
        ' WHERE ' .
        join(' AND ', @where) .
        " RETURNING $returning";
    return ($sql, @bind);
}

# JSON values to bind values: booleans as true/false text, objects as JSON
# text (json/jsonb columns); arrays are passed through (DBD::Pg converts
# them to PostgreSQL arrays).
sub _bind_value ($value) {
    return $value                    if !ref $value || ref $value eq 'ARRAY';
    return $value ? 'true' : 'false' if blessed $value && $value->isa('JSON::PP::Boolean');
    return to_json($value); # characters, not UTF-8 bytes (DBD::Pg encodes)
}

# Validate query parameters; renders 400 and returns nothing on error.
sub _params ($self) {
    my %params = (
        'limit'    => $self->param('limit')    // $DEFAULT_LIMIT,
        'offset'   => $self->param('offset')   // 0,
        'sort_col' => $self->param('sort_col') // '',
        'sort_dir' => uc($self->param('sort_dir') // 'ASC'),
        'count'    => $self->param('count') // 'estimate',
    );

    my $error =
        $params{'limit'} !~ m/\A\d{1,4}\z/x ||
        $params{'limit'} < 1 ||
        $params{'limit'} > $MAX_LIMIT                  ? "limit must be an integer between 1 and $MAX_LIMIT" :
        $params{'offset'} !~ m/\A\d{1,12}\z/x          ? 'offset must be a non-negative integer' :
        $params{'sort_dir'} !~ m/\A(?:ASC|DESC)\z/x    ? 'sort_dir must be asc or desc' :
        $params{'count'} !~ m/\A(?:estimate|exact)\z/x ? 'count must be estimate or exact' :
        undef;
    if ($error) {
        $self->reply->json_error(400, 'Invalid parameter', 'detail' => $error);
        return;
    }
    $params{$_} += 0 for qw(limit offset);
    return %params;
}

# sort_col must name an existing column (compared exactly, never interpolated)
sub _check_sort ($self, $params, $relation) {
    my $sort_col = $params->{'sort_col'};
    return if $sort_col eq '';
    return if grep { $_->{'name'} eq $sort_col } @{$relation->{'columns'}};
    return Gagnastjori::Exception->throw(400, 'Invalid parameter', 'detail' => qq{Unknown sort column "$sort_col"});
}

# Resolves [total, is_estimate]
sub _total_p ($self, $database, $relation, $params) {
    if ($params->{'count'} eq 'exact') {
        my $sql = 'SELECT count(*) FROM ' . _qualified($database, $self->param('schema'), $self->param('table'));
        return query_checked_p($database, $sql)->then(sub ($results) {
            [$results->array->[0] + 0, 0];
        });
    }
    if ($relation->{'relkind'} eq 'p') {
        return query_checked_p($database, $SQL_PARTITION_ESTIMATE, $relation->{'oid'})->then(sub ($results) {
            [_maybe_number($results->array->[0]), 1];
        });
    }
    return Mojo::Promise->resolve([_maybe_number($relation->{'estimated_rows'}), 1]);
}

# SELECT with quoted identifiers; values (limit, offset) are bound.
# Without explicit sort the primary key gives a stable order; with one, the
# primary key breaks ties so pages do not overlap.
sub _select_sql ($self, $database, $schema, $table, $relation, $params) {
    my $dbh    = $database->dbh;
    my @select = map { $dbh->quote_identifier($_->{'name'}) } @{$relation->{'columns'}};
    my @order;
    push @order, $dbh->quote_identifier($params->{'sort_col'}) . " $params->{'sort_dir'}" if $params->{'sort_col'} ne '';
    push @order, map { $dbh->quote_identifier($_) } grep { $_ ne $params->{'sort_col'} } @{$relation->{'pk_columns'}};

    my $sql = 'SELECT ' . (join(', ', @select) || '*') . ' FROM ' . _qualified($database, $schema, $table);
    $sql .= ' ORDER BY ' . join(', ', @order) if @order;
    $sql .= ' LIMIT $1 OFFSET $2';
    return ($sql, $params->{'limit'}, $params->{'offset'});
}

sub _qualified ($database, $schema, $table) {
    my $dbh = $database->dbh;
    return $dbh->quote_identifier($schema) . q{.} . $dbh->quote_identifier($table);
}

sub _maybe_number ($value) { return defined $value ? $value + 0 : undef; }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::TableData - Paginated table data

=head1 DESCRIPTION

Reads one page of a table, view or materialized view. Identifiers are
quoted with C<quote_identifier>; C<sort_col> must match an existing column
exactly, C<limit> (max. 1000) and C<offset> are bound parameters. The total
row count is estimated from C<reltuples> unless C<count=exact> is requested.
The response lists the primary key columns and whether rows are editable.

=cut

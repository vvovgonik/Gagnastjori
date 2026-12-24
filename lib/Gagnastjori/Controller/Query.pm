package Gagnastjori::Controller::Query;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::Promise;
use Mojo::Util qw(steady_time);

use Gagnastjori::Plugin::Errors;
use Gagnastjori::Service::PgResults qw(query_checked_p convert_row);
use Gagnastjori::Service::Relation  qw(query_source_p);
use Gagnastjori::Service::SQLScript qw(split_statements redact_passwords);

my $MAX_SQL_LENGTH = 1_000_000;
my $CURSOR         = 'gagnastjori_cursor';
my $CURSOR_PREFIX  = "DECLARE $CURSOR NO SCROLL CURSOR FOR ";
my $HISTORY_KEEP   = 1000;
my $MAX_AI_PROMPT  = 10_000;

my $PLAIN_PASSWORD_NOTICE =
'The password was sent to PostgreSQL in plain text and may show up in its server log; the role dialog sends a SCRAM-SHA-256 hash instead';

# pg_ping results (DBD::Pg)
my $TXN_IDLE   = 1;
my $TXN_OPEN   = 3;
my $TXN_FAILED = 4;

# POST /api/connections/:conn_id/db/:dbname/query  { "sql": "...", "run_id"?, "ai_prompt"? }
#
# ai_prompt: the question to the AI assistant the SQL was generated from; it
# is stored with the history entry.
#
# Runs the statements of the script one after another on one connection and
# returns the result of the last one:
#   { columns: [{name, type}], rows: [[...]], row_count, truncated,
#     command, rows_affected, statement_count, duration_ms, notices, edit }
#
# edit is null, or - if the rows come unchanged from one table with primary
# key - { schema, table, pk_columns, columns } for editing them through the
# table data endpoints.
#
# Statements that return rows from a query (SELECT, WITH, VALUES, TABLE) are
# read through a cursor and limited to row_limit rows (truncated: true).
# Transactions left open by the script are rolled back.
#
# Passwords never reach the query history, the log or error answers: see
# redact_passwords in Gagnastjori::Service::SQLScript. A role statement with
# PASSWORD '***' (copied from the history) is refused, it would set that
# password.
sub run ($self) {
    my $json = $self->req->json;
    my $sql  = ref $json eq 'HASH' ? $json->{'sql'} : undef;
    return $self->reply->json_error(400, 'JSON object with "sql" expected') if !defined $sql || ref $sql;
    return $self->reply->json_error(422, 'SQL is too long', 'detail' => "Maximum is $MAX_SQL_LENGTH characters")
        if length $sql > $MAX_SQL_LENGTH;

    my @statements = split_statements($sql);
    return $self->reply->json_error(422, 'No SQL statement to execute') unless @statements;
    my @notices;
    for my $index (0 .. $#statements) {
        next if !_sets_password($statements[$index]);
        my (undef, $found) = redact_passwords($statements[$index]{'sql'});
        return $self->reply->json_error(
            422, 'Masked password',
            'detail'    => q{The statement contains PASSWORD '***' from the query history; enter the password again},
            'statement' => $index + 1,
        ) if $found->{'placeholders'};
        @notices = ($PLAIN_PASSWORD_NOTICE) if $found->{'masked'};
    }

    # Optional client-chosen id, used to cancel the run (POST .../query/cancel)
    my $run_id = $json->{'run_id'};
    return $self->reply->json_error(400, 'Invalid run_id', 'detail' => 'Use 1-64 characters of A-Z a-z 0-9 _ -')
        if defined $run_id && (ref $run_id || $run_id !~ m/\A[A-Za-z0-9_-]{1,64}\z/x);

    my $ai_prompt = $json->{'ai_prompt'};
    return $self->reply->json_error(422, 'Invalid ai_prompt', 'detail' => "Text of at most $MAX_AI_PROMPT characters expected")
        if defined $ai_prompt && (ref $ai_prompt || length $ai_prompt > $MAX_AI_PROMPT);
    $ai_prompt = undef if defined $ai_prompt && $ai_prompt !~ m/\S/x;

    my $user_id  = $self->current_user->{'id'};
    my $database = eval { $self->connmgr->database($self->session_id, $user_id, $self->param('conn_id'), $self->param('dbname')) } or
        return $self->reply->pg_error($@);

    # User SQL is passed through verbatim: only $1-style placeholders exist
    # for DBD::Pg, so operators like ? (jsonb) and slices [1:2] work.
    my $dbh = $database->dbh;
    $self->connmgr->register_run($self->session_id, $self->param('conn_id'), $run_id, $database->pid) if defined $run_id;
    $dbh->{'pg_placeholder_dollaronly'} = 1;
    $dbh->{'pg_placeholder_nocolons'}   = 1;

    my %run = (
        'db'        => $database,
        'limit'     => $self->config('row_limit'),
        'notices'   => \@notices,
        'started'   => steady_time,
        'ai_prompt' => $ai_prompt,
    );
    $self->render_later;

    my $timeout = $self->config('query')->{'statement_timeout_ms'} // 0;
    my $chain   = Mojo::Promise->resolve;
    $chain = $chain->then(sub { $database->query_p('SET statement_timeout = ' . int $timeout); }) if $timeout;

    for my $index (0 .. $#statements) {
        $chain = $chain->then(sub {
            $run{'index'} = $index;
            return $self->_execute_p(\%run, $statements[$index]);
        })->then(sub ($result) {
            $run{'result'} = $result;
        });
    }

    return $chain->then(sub { $self->_close_transaction_p(\%run); })
        ->then(sub { $self->_edit_target_p(\%run, $statements[-1]); })
        ->then(sub { $self->_render_result(\%run, $sql, scalar @statements); })
        ->catch(sub ($err) {
        $self->_render_error(\%run, $err, $sql, \@statements);
        })->finally(sub {
        $self->connmgr->unregister_run($self->session_id, $self->param('conn_id'), $run_id) if defined $run_id;
        $database->query_p('RESET statement_timeout')->catch(sub { })                       if $timeout;
        %{$dbh->{'CachedKids'} // {}} = (); # do not keep ad-hoc statements prepared
        });
}

# POST /api/connections/:conn_id/db/:dbname/query/cancel  { "run_id": "..." }
#
# Cancels a running query of this session (pg_cancel_backend on the backend
# executing it). The query request then answers 422 with SQLSTATE 57014.
sub cancel ($self) {
    my $json   = $self->req->json;
    my $run_id = ref $json eq 'HASH' ? $json->{'run_id'} : undef;
    return $self->reply->json_error(400, 'run_id expected') if !defined $run_id || ref $run_id;

    my $pid = $self->connmgr->run_pid($self->session_id, $self->param('conn_id'), $run_id) or
        return $self->reply->json_error(404, 'No running query with this id');

    my $database = eval {
        $self->connmgr->database(
            $self->session_id, $self->current_user->{'id'}, $self->param('conn_id'),
            $self->param('dbname'),
        );
    } or return $self->reply->pg_error($@);

    $self->render_later;
    return query_checked_p($database, 'SELECT pg_catalog.pg_cancel_backend($1::int)', $pid)->then(sub ($results) {
        $self->render('json' => {'run_id' => $run_id, 'cancelled' => $results->array->[0] ? \1 : \0});
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# GET /api/connections/:conn_id/db/:dbname/history?limit=&offset=
sub history ($self) {
    my $user_id = $self->current_user->{'id'};
    my $server  = $self->accessible_server($self->param('conn_id')) or
        return $self->reply->json_error(404, 'Server not found');

    my $entries = $self->query_history->list(
        $user_id,
        'server_id' => $server->{'id'},
        'dbname'    => $self->param('dbname'),
        'limit'     => _int($self->param('limit'),  100),
        'offset'    => _int($self->param('offset'), 0),
    );
    return $self->render('json' => [map { _history_json($_) } @{$entries}]);
}

sub _execute_p ($self, $run, $statement) {
    my $database = $run->{'db'};
    $run->{'prefix_length'} = 0;

    my $txn = $database->dbh->pg_ping;
    return $self->_plain_p($run, $statement) if !$statement->{'is_query'} || $txn == $TXN_FAILED;

    # Read through a cursor so at most row_limit + 1 rows are produced/sent
    my $own_txn = $txn == $TXN_IDLE;
    $run->{'own_txn'} = $own_txn;
    my $chain = $own_txn ? $database->query_p('BEGIN') : Mojo::Promise->resolve;
    return $chain->then(sub {
        $run->{'prefix_length'} = length $CURSOR_PREFIX;
        return query_checked_p($database, $CURSOR_PREFIX . $statement->{'sql'});
    })->then(sub {
        $run->{'prefix_length'} = 0;

        # Every cursor has its own columns: a statement handle cached for the
        # previous FETCH of a script would crash DBD::Pg (3.21) when reused
        my $fetch  = "FETCH FORWARD @{[ $run->{'limit'} + 1 ]} FROM $CURSOR";
        my $cached = $database->dbh->{'CachedKids'} // {};
        delete @{$cached}{grep { index($_, $fetch) == 0 } keys %{$cached}};
        return query_checked_p($database, $fetch);
    })->then(sub ($results) {
        my $result = _result($results, $run->{'limit'});
        $result->{'command'} = "SELECT $result->{'row_count'}" . (${$result->{'truncated'}} ? '+' : '');
        return $database->query_p("CLOSE $CURSOR")
            ->then(sub { $own_txn ? $database->query_p('COMMIT') : undef; })
            ->then(sub { $run->{'own_txn'} = 0; return $result; });
    });
}

sub _plain_p ($self, $run, $statement) {
    return query_checked_p($run->{'db'}, $statement->{'sql'})->then(sub ($results) {
        _result($results, $run->{'limit'});
    });
}

# Rows of a query result are editable if they come from one table with a
# primary key (see Gagnastjori::Service::Relation) and the user may change
# table data; sets $run->{'result'}{'edit'}.
sub _edit_target_p ($self, $run, $statement) {
    my $result = $run->{'result'};
    $result->{'edit'} = undef;
    return if !$statement->{'is_query'} || !@{$result->{'columns'}} || !$self->permitted('data.write', {}, 'within' => 1);
    my @names = map { $_->{'name'} } @{$result->{'columns'}};
    return query_source_p($run->{'db'}, $statement->{'sql'}, \@names)->then(
        sub ($edit = undef) {

            # data.write on the source table itself (rules per schema or table)
            my %table = $edit ? ('schema' => $edit->{'schema'}, 'object' => $edit->{'table'}) : ();
            $result->{'edit'} = $edit && $self->visible(\%table) && $self->permitted('data.write', \%table) ? $edit : undef;
        },
    );
}

# Roll back a transaction the script left open (connections are pooled and
# shared by the session's requests, so no transaction may outlive a request).
sub _close_transaction_p ($self, $run) {
    my $database = $run->{'db'};
    return unless $database->dbh->pg_ping == $TXN_OPEN || $database->dbh->pg_ping == $TXN_FAILED;
    push @{$run->{'notices'}},
        'Open transaction was rolled back; run COMMIT in the same script to keep changes';
    return $database->query_p('ROLLBACK');
}

sub _render_result ($self, $run, $sql, $count) {
    my $result      = $run->{'result'};
    my $duration_ms = _ms($run->{'started'});
    $self->_remember($run, $sql, $duration_ms, $result->{'row_count'}, undef);
    return $self->render(
        'json' => {
            %{$result},
            'statement_count' => $count,
            'duration_ms'     => $duration_ms,
            'notices'         => $run->{'notices'},
        },
    );
}

sub _render_error ($self, $run, $err, $sql, $statements) {
    my $database = $run->{'db'};
    my $info     = Gagnastjori::Plugin::Errors::pg_error_info($err, $database); # read before further queries
    my $stmt     = $statements->[$run->{'index'} // 0];

    # Messages may quote the statement (e.g. libpq's LINE n: context)
    $info->{$_} = (redact_passwords($info->{$_}))[0] for grep { defined $info->{$_} } qw(error detail hint);

    # Map the statement position to a position in the submitted script
    if (defined $info->{'position'} && $stmt) {
        my $pos = $info->{'position'} - $run->{'prefix_length'};
        $info->{'position'} = $pos >= 1 ? $stmt->{'offset'} + $pos : undef;
    }
    $info->{'statement'} = ($run->{'index'} // 0) + 1 if @{$statements} > 1;

    my $duration_ms = _ms($run->{'started'});
    $self->_remember($run, $sql, $duration_ms, undef, $info->{'error'});

    # Leave the pooled connection clean
    my $cleanup = eval { $database->dbh->pg_ping >= $TXN_OPEN } ? $database->query_p('ROLLBACK') : Mojo::Promise->resolve;
    return $cleanup->catch(sub { })->then(sub {
        my $status = delete $info->{'status'};
        my $error  = delete $info->{'error'};
        $self->reply->json_error($status, $error, %{$info}, 'duration_ms' => $duration_ms);
    });
}

sub _remember ($self, $run, $sql, $duration_ms, $row_count, $error) {
    my $user_id = $self->current_user->{'id'};
    eval {
        $self->query_history->add({
                'user_id'     => $user_id,
                'server_id'   => $self->param('conn_id'),
                'dbname'      => $self->param('dbname'),
                'sql'         => (redact_passwords($sql))[0],
                'duration_ms' => $duration_ms,
                'row_count'   => $row_count,
                'error'       => $error,
                'ai_prompt'   => $run->{'ai_prompt'},
            },
        );
        $self->query_history->prune($user_id, $HISTORY_KEEP);
        1;
    } or $self->app->log->warn("Could not store query history: $@");
    return;
}

# Convert Mojo::Pg::Results into the API shape.
sub _result ($results, $limit) {
    my $sth    = $results->sth;
    my %result = ('columns' => [], 'rows' => [], 'row_count' => 0, 'truncated' => \0);
    $result{'command'} = $sth->{'pg_cmd_status'};

    if ($sth->{'NUM_OF_FIELDS'}) {
        my @names = @{$sth->{'NAME'}};
        my @types = @{$sth->{'pg_type'}};
        $result{'columns'} = [map { +{'name' => $names[$_], 'type' => $types[$_]} } 0 .. $#names];

        my $rows = $results->arrays->to_array;
        if (@{$rows} > $limit) {
            splice @{$rows}, $limit;
            $result{'truncated'} = \1;
        }
        $result{'rows'}      = [map { convert_row($_, \@types) } @{$rows}];
        $result{'row_count'} = scalar @{$rows};
    } else {
        my $affected = $results->rows;
        $result{'rows_affected'} = $affected >= 0 ? $affected + 0 : undef;
    }
    return \%result;
}

sub _history_json ($entry) {
    return {
        'id'          => $entry->{'id'},
        'sql'         => $entry->{'sql'},
        'dbname'      => $entry->{'dbname'},
        'duration_ms' => defined $entry->{'duration_ms'} ? $entry->{'duration_ms'} + 0 : undef,
        'row_count'   => defined $entry->{'row_count'}   ? $entry->{'row_count'} + 0   : undef,
        'error'       => $entry->{'error'},
        'ai_prompt'   => $entry->{'ai_prompt'},
        'executed_at' => $entry->{'executed_at'},
    };
}

# CREATE/ALTER ROLE, USER, GROUP (and USER MAPPING): statements that set passwords
sub _sets_password ($statement) {
    my ($verb, $object) = @{$statement->{'words'}};
    return ($verb // '') =~ m/\A(?:CREATE|ALTER)\z/x && ($object // '') =~ m/\A(?:ROLE|USER|GROUP)\z/x;
}

sub _ms ($started) { return sprintf('%.1f', (steady_time - $started) * 1000) + 0; }

sub _int ($value, $default) { return defined $value && $value =~ m/\A\d+\z/x ? $value + 0 : $default; }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::Query - Non-blocking SQL execution and query history

=head1 DESCRIPTION

Scripts are split into statements (L<Gagnastjori::Service::SQLScript>) and
executed sequentially with C<query_p> on the session's pooled connection.

=over

=item * Row-returning queries run through C<DECLARE ... CURSOR> and
C<FETCH row_limit + 1>, so no more than C<row_limit> (default 1000) rows are
produced; C<truncated> reports the cut.

=item * Errors stop the script and answer with the PostgreSQL message,
detail and C<position> mapped to the submitted script (1-based characters),
plus C<statement> (1-based) for multi-statement scripts.

=item * Connections are shared by a session's requests, so a transaction
left open by a script is rolled back (reported in C<notices>).

=back

=cut

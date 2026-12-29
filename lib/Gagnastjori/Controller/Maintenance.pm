package Gagnastjori::Controller::Maintenance;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;

use Mojo::Base 'Mojolicious::Controller';
use Mojo::Promise;
use Mojo::Util qw(encode steady_time);

use Gagnastjori::Exception;
use Gagnastjori::Service::Maintenance  qw(maintenance_options maintenance_sql reindex_sql rewrite_sql @COMMANDS);
use Gagnastjori::Service::Notices      qw(collect_notices);
use Gagnastjori::Service::VacuumStatus qw(table_status parse_reloptions @SETTINGS);
use Gagnastjori::Service::Wraparound   qw(wraparound_state worst_level @WRAPAROUND_SETTINGS);
use Gagnastjori::Service::PgResults    qw(query_checked_p);

# Routine maintenance of a database (see Gagnastjori::Service::Maintenance):
#
#   GET  .../db/:dbname/maintenance/options
#        → { server_version_num, is_superuser, vacuum: [...], analyze: [...], reindex: [...] }
#   POST .../db/:dbname/maintenance/:command   command: vacuum | analyze | reindex
#        { tables?: [[schema, name], ...] | schema?: "...", columns?: [...],
#          system?: false, options?: {...}, preview?: false, run_id?: "..." }
#        → { sql: [...], executed, tables?, duration_ms?, notices?, notices_collected? }
#   GET  .../db/:dbname/maintenance/indexes?schema=...
#        → { indexes: [{ schema, table, name, size_bytes, scans, is_valid, is_leftover, ... }], truncated }
#   GET  .../db/:dbname/maintenance/status?schema=...
#        → { server_version_num, settings, stats_reset, columns, truncated,
#            tables: [{ schema, name, kind, size_bytes, n_dead_tup, ..., autovacuum, due, hints }] }
#        vacuum/analyze state of the tables and the autovacuum thresholds
#        (Gagnastjori::Service::VacuumStatus)
#   GET  .../db/:dbname/maintenance/frozen
#        → { settings, tables: [{ schema, name, kind, xid_age, mxid_age, size_bytes,
#            last_vacuum, last_autovacuum, xid: state, mxid: state, level }] }
#        the 20 tables with the oldest unfrozen IDs (Service::Wraparound)
#
# Without tables and schema the whole database (all tables the user may
# maintain); with schema its tables, partitioned tables and materialized
# views. REINDEX takes one table, a schema, the database or (system: true)
# its system catalogs. The statements run outside a transaction (PostgreSQL
# refuses VACUUM, REINDEX CONCURRENTLY and REINDEX of a schema, database or
# partitioned table inside one), with the server's statement_timeout, and
# can be cancelled with
# POST .../query/cancel and the run_id. Server messages (VERBOSE output,
# warnings about skipped tables) come back as notices - unless another
# maintenance run collects messages in this process (notices_collected:
# false). Executed statements are logged and stored in the query history.

my $MAX_TABLES     = 1000;
my $MAX_NAME_BYTES = 63;
my $TXN_IDLE       = 1;

my $SQL_OPTIONS = <<~'SQL';
  SELECT ARRAY(SELECT spcname FROM pg_catalog.pg_tablespace WHERE spcname <> 'pg_global' ORDER BY 1) AS tablespaces,
         current_setting('is_superuser') = 'on' AS is_superuser
  SQL

my $SQL_SCHEMA_TABLES = <<~'SQL';
  SELECT n.nspname, c.relname
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = $1 AND c.relkind IN ('r', 'p', 'm') AND NOT c.relispartition
   ORDER BY c.relname
   LIMIT $2
  SQL

sub options ($self) {
    my $database = $self->_database or return;
    my $version  = $database->dbh->{'pg_server_version'};
    $self->render_later;
    return query_checked_p($database, $SQL_OPTIONS)->then(sub ($results) {
        my $row = $results->hash;
        return $self->render(
            'json' => {
                'server_version_num' => $version,
                'is_superuser'       => $row->{'is_superuser'} ? \1 : \0,
                map { $_ => maintenance_options($_, $version, $row->{'tablespaces'}) } @COMMANDS,
            },
        );
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# Indexes of a schema or of the database (user schemas and invalid indexes
# of pg_toast) with size, scans and validity
sub indexes ($self) {
    my $schema = $self->param('schema');
    return $self->_invalid('schema', 'is not a valid name') if defined $schema && !_name($schema);
    return if defined $schema && !$self->require_visible($self->permission_target({'schema' => $schema}));
    my $database = $self->_database or return;
    $self->render_later;
    return $self->inspector->index_overview_p($database, $schema)->then(sub ($overview) {
        $overview->{'indexes'} = $self->_visible_rows($overview->{'indexes'}, 'table');
        return $self->render('json' => $overview);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

sub run ($self) {
    my $json = $self->req->json;
    return $self->reply->json_error(400, 'JSON object expected') if ref $json ne 'HASH';
    my $command = $self->param('command');
    my $run_id  = $json->{'run_id'};
    return $self->_invalid('run_id', 'use 1-64 characters of A-Z a-z 0-9 _ -')
        if defined $run_id && (ref $run_id || $run_id !~ m/\A[A-Za-z0-9_-]{1,64}\z/x);
    my $tables = $json->{'tables'};
    return $self->_invalid('tables', "must be a list of 1 to $MAX_TABLES [schema, name]")
        if defined $tables &&
        (ref $tables ne 'ARRAY' ||
        !@{$tables} ||
        @{$tables} > $MAX_TABLES ||
        grep { ref $_ ne 'ARRAY' || @{$_} != 2 || !_name($_->[0]) || !_name($_->[1]) } @{$tables});
    my $schema = $json->{'schema'};
    return $self->_invalid('schema', 'is not a valid name')      if defined $schema && !_name($schema);
    return $self->_invalid('schema', 'not together with tables') if defined $schema && defined $tables;
    return                                                   if !$self->_check_scope($tables, $schema);
    return $self->_reindex($json, $tables, $schema, $run_id) if $command eq 'reindex';
    return $self->_rewrite($json, $tables, $schema, $run_id) if $command eq 'rewrite';
    return $self->_invalid('system', 'only for REINDEX')     if $json->{'system'};

    my $database = $self->_database or return;
    $self->render_later;
    my $targets = defined $schema ? $self->_schema_tables_p($database, $schema) : Mojo::Promise->resolve($tables // []);

    # Of a schema only the tables the user may maintain
    $targets = $targets->then(sub ($list) {
        $self->_maintainable($list);
    }) if defined $schema;
    return $targets->then(sub ($list) {
        my $version = $database->dbh->{'pg_server_version'};
        my $sql     = maintenance_sql($database->dbh, $command, $version, $list, $json->{'options'} // {}, $json->{'columns'});
        my %answer  = ('sql' => [$sql], 'tables' => scalar @{$list});
        return $self->render('json' => {%answer, 'executed' => \0}) if $json->{'preview'};
        return $self->_execute_p($database, $sql, $run_id, \%answer);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# REINDEX of one table, a schema, the database or its system catalogs
sub _reindex ($self, $json, $tables, $schema, $run_id) {
    return $self->_invalid('tables', 'REINDEX takes one table') if defined $tables && @{$tables} != 1;
    my $system = $json->{'system'};
    return $self->_invalid('system',  'must be true or false') if defined $system && ref $system && ref $system ne 'JSON::PP::Boolean';
    return $self->_invalid('system',  'not together with tables or schema') if $system && (defined $tables || defined $schema);
    return $self->_invalid('columns', 'only for ANALYZE')                   if defined $json->{'columns'};
    my ($kind, $name) =
        defined $tables ? ('table',  $tables->[0]) :
        defined $schema ? ('schema', $schema) :
        (($system ? 'system' : 'database'), $self->param('dbname'));

    my $database = $self->_database or return;
    $self->render_later;
    return Mojo::Promise->resolve->then(sub {
        my $sql = reindex_sql($database->dbh, $database->dbh->{'pg_server_version'}, $kind, $name, $json->{'options'} // {});
        return $self->render('json' => {'sql' => [$sql], 'executed' => \0}) if $json->{'preview'};
        return $self->_execute_p($database, $sql, $run_id, {'sql' => [$sql]});
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

my $SQL_TABLE_SIZE = <<~'SQL';
  SELECT pg_catalog.pg_total_relation_size(c.oid) AS size_bytes
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = $1 AND c.relname = $2
  SQL

# Rewrite one table (VACUUM FULL / CLUSTER / REPACK) with its total size
# (table, indexes, TOAST) before and after; the preview tells the size now
sub _rewrite ($self, $json, $tables, $schema, $run_id) {
    return $self->_invalid('tables',  'a rewrite takes one table') if !defined $tables || @{$tables} != 1 || defined $schema;
    return $self->_invalid('system',  'only for REINDEX')          if $json->{'system'};
    return $self->_invalid('columns', 'only for ANALYZE')          if defined $json->{'columns'};
    my $table    = $tables->[0];
    my $database = $self->_database or return;
    $self->render_later;
    my $size = sub {
        query_checked_p($database, $SQL_TABLE_SIZE, @{$table})->then(sub ($results) {
            return ($results->hash // {})->{'size_bytes'};
        });
    };
    return Mojo::Promise->resolve->then(sub {
        my $sql = rewrite_sql($database->dbh, $database->dbh->{'pg_server_version'}, $table, $json->{'options'} // {});
        if ($json->{'preview'}) {
            return $size->()->then(sub ($bytes) {
                $self->render('json' => {'sql' => [$sql], 'executed' => \0, 'size_bytes' => _bytes($bytes)});
            });
        }
        return $size->()->then(sub ($before) {
            my $after = sub {
                $size->()->then(sub ($bytes) {
                    return {'size_before' => _bytes($before), 'size_after' => _bytes($bytes)};
                });
            };
            return $self->_execute_p($database, $sql, $run_id, {'sql' => [$sql]}, $after);
        });
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

sub _bytes ($value) { return defined $value ? $value + 0 : undef; }

# maintenance.run (docs/berechtigungskonzept.md section 7.1) on every table
# of the request (404 if one is hidden), on the schema, or without either
# on the whole database; renders the error and returns false
sub _check_scope ($self, $tables, $schema) {
    if (defined $tables) {
        for my $table (@{$tables}) {
            return 0 if !$self->require_object('maintenance.run', {'schema' => $table->[0], 'object' => $table->[1]});
        }
        return 1;
    }
    return $self->require_object('maintenance.run', defined $schema ? {'schema' => $schema} : {});
}

# Rows ({schema, <$object>}) of the objects the user may see
sub _visible_rows ($self, $rows, $object) {
    return $rows if $self->current_user->{'is_admin'};
    return [grep { $self->visible({'schema' => $_->{'schema'}, 'object' => $_->{$object}}) } @{$rows}];
}

# Tables ([schema, name]) the user may see and maintain
sub _maintainable ($self, $list) {
    my @allowed = grep {
        my %place = ('schema' => $_->[0], 'object' => $_->[1]);
        $self->visible(\%place) && $self->permitted('maintenance.run', \%place)
    } @{$list};
    Gagnastjori::Exception->throw(422, 'The schema has no tables you may maintain', 'detail' => $list->[0][0]) if !@allowed;
    return \@allowed;
}

# Tables, partitioned tables and materialized views of a schema
sub _schema_tables_p ($self, $database, $schema) {
    return query_checked_p($database, $SQL_SCHEMA_TABLES, $schema, $MAX_TABLES + 1)->then(sub ($results) {
        my $list = $results->arrays->to_array;
        Gagnastjori::Exception->throw(422, 'The schema has no tables', 'detail' => $schema)                     if !@{$list};
        Gagnastjori::Exception->throw(422, 'Too many tables', 'detail' => "At most $MAX_TABLES tables at once") if @{$list} > $MAX_TABLES;
        return $list;
    });
}

# $after: optional code returning a promise of further answer fields (read
# after the statement, e.g. the size of a rewritten table)
sub _execute_p ($self, $database, $sql, $run_id, $answer, $after = undef) {
    my $dbh = $database->dbh;
    Gagnastjori::Exception->throw(
        409, 'A transaction is open on the connection',
        'detail' => uc($self->param('command')) . ' cannot run inside a transaction',
    ) if $dbh->pg_ping != $TXN_IDLE;
    $self->connmgr->register_run($self->session_id, $self->param('conn_id'), $run_id, $database->pid) if defined $run_id;
    my $collector = collect_notices($dbh);
    my $collected = $collector ? \1 : \0;
    my $started   = steady_time;
    my @notices;
    my $stop = sub { @notices = $collector ? $collector->() : (); undef $collector; };
    return query_checked_p($database, $sql)->then(sub {
        $stop->();
        my $duration_ms = _ms($started);
        $self->app->log->info(
            sprintf 'User "%s" ran %s on server %s/%s: %s',
            $self->current_user->{'username'}, $self->param('command'), $self->param('conn_id'), $self->param('dbname'), $sql,
        );
        $self->_remember($sql, $duration_ms, undef);
        $self->audit(
            'maintenance.' . $self->param('command'),
            {'server_id' => $self->param('conn_id'), 'dbname' => $self->param('dbname'), 'tables' => $answer->{'tables'}},
            'maintenance.run',
        );
        my $extra = $after ?
            $after->()->catch(sub (@ignored) {
            return {};
            }) :
            Mojo::Promise->resolve({});
        my $fields;
        return $extra->then(sub ($read) {
            $fields = $read;
            return $self->visible_notices_p(\@notices, $database, 'known' => [$sql]);
        })->then(
            sub ($shown, $hidden) {
                return $self->render(
                    'json' => {
                        %{$answer},
                        %{$fields},
                        $hidden ? ('hidden' => {'notices' => $hidden}) : (),
                        'executed'          => \1,
                        'duration_ms'       => $duration_ms,
                        'notices'           => $shown,
                        'notices_collected' => $collected,
                    },
                );
            },
        );
    })->catch(sub ($err) {
        $stop->();
        my $duration_ms = _ms($started);
        my $info;
        return $self->visible_error_p($err, $database, 'known' => [$sql])->then(sub ($visible) {
            $info = $visible;
            return $self->visible_notices_p(\@notices, $database, 'known' => [$sql]);
        })->then(
            sub ($shown, $hidden) {
                $info->{'hidden'}{'notices'} = $hidden if $hidden;
                $self->_remember($sql, $duration_ms, $info->{'error'});
                my $status = delete $info->{'status'};
                my $error  = delete $info->{'error'};
                return $self->reply->json_error(
                    $status, $error, %{$info}, 'sql' => [$sql], 'notices' => $shown,
                    'notices_collected' => $collected,
                );
            },
        );
    })->finally(sub {
        $self->connmgr->unregister_run($self->session_id, $self->param('conn_id'), $run_id) if defined $run_id;
    });
}

sub _remember ($self, $sql, $duration_ms, $error) {
    eval {
        $self->query_history->add({
                'user_id'     => $self->current_user->{'id'},
                'server_id'   => $self->param('conn_id'),
                'dbname'      => $self->param('dbname'),
                'sql'         => "$sql;",
                'duration_ms' => $duration_ms,
                'row_count'   => undef,
                'error'       => $error,
            },
        );
        1;
    } or $self->app->log->warn("Could not store query history: $@");
    return;
}

sub _database ($self) {
    my $database =
        eval { $self->connmgr->database($self->session_id, $self->current_user->{'id'}, $self->param('conn_id'), $self->param('dbname')) };
    return $database if $database;
    $self->reply->pg_error($@);
    return;
}

sub status ($self) {
    my $schema = $self->param('schema');
    return $self->_invalid('schema', 'is not a valid name') if defined $schema && !_name($schema);
    return if defined $schema && !$self->require_visible($self->permission_target({'schema' => $schema}));
    my $database = $self->_database or return;
    my $version  = $database->dbh->{'pg_server_version'};
    $self->render_later;
    return $self->inspector->maintenance_status_p($database, [@SETTINGS], $schema)->then(sub ($status) {
        my $settings = $status->{'settings'};
        $status->{'tables'} = [map { table_status($settings, $_, $version) } @{$self->_visible_rows($status->{'tables'}, 'name')}];
        return $self->render('json' => {%{$status}, 'server_version_num' => $version});
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

my $FROZEN_TABLES = 20;

my $SQL_FROZEN_SETTINGS = 'SELECT jsonb_object_agg(name, setting) AS settings FROM pg_catalog.pg_settings WHERE name = ANY ($1)';

sub frozen ($self) {
    my $database = $self->_database or return;
    my $settings;
    $self->render_later;
    return query_checked_p($database, $SQL_FROZEN_SETTINGS, [@WRAPAROUND_SETTINGS])->then(sub ($results) {
        $settings = $results->expand->hash->{'settings'} // {};
        return $self->inspector->frozen_p($database, $FROZEN_TABLES);
    })->then(sub ($rows) {
        my @tables;
        for my $row (@{$self->_visible_rows($rows, 'name')}) {

            # a lower autovacuum_freeze_max_age of the table counts for it
            my $own   = parse_reloptions(delete $row->{'reloptions'});
            my %limit = (
                %{$settings}, map { ($_ => $own->{$_}) } grep { defined $own->{$_} && $own->{$_} < ($settings->{$_} // 0) }
                    qw(autovacuum_freeze_max_age autovacuum_multixact_freeze_max_age),
            );
            my $xid  = wraparound_state($row->{'xid_age'},  \%limit, 'xid');
            my $mxid = wraparound_state($row->{'mxid_age'}, \%limit, 'mxid');
            push @tables,
                {
                %{$row}, 'size_bytes' => $row->{'size_bytes'} + 0, 'xid' => $xid, 'mxid' => $mxid,
                'level' => worst_level($xid->{'level'}, $mxid->{'level'}),
                };
        }
        return $self->render('json' => {'settings' => $settings, 'tables' => \@tables});
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

sub _invalid ($self, $field, $message) {
    $self->reply->json_error(422, 'Invalid input', 'detail' => "$field: $message", 'fields' => {$field => $message});
    return;
}

sub _name ($value) {
    return defined $value                                  &&
        !ref $value                                        &&
        $value ne ''                                       &&
        length(encode('UTF-8', $value)) <= $MAX_NAME_BYTES &&
        $value !~ m/[\x00-\x1f\x7f]/x;
}

sub _ms ($started) { return sprintf('%.1f', (steady_time - $started) * 1000) + 0; } ## no critic (ProhibitMagicNumbers) - seconds to ms

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::Maintenance - VACUUM, ANALYZE and REINDEX for tables, schemas and the database

=cut

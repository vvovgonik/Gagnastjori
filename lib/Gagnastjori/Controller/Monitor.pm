package Gagnastjori::Controller::Monitor;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Plugin::Errors;
use Gagnastjori::Service::PgResults  qw(query_checked_p);
use Gagnastjori::Service::Progress   qw(autovacuum_places progress_sql progress_entry);
use Gagnastjori::Service::Wraparound qw(wraparound_state worst_level @WRAPAROUND_SETTINGS $WRAP_LIMIT);

my $MAX_BLOCKERS = 50;
my $TXN_IDLE     = 1;

# Wraparound: ages of all databases (templates too - autovacuum freezes them
# as well) and the settings for the levels (Service::Wraparound)
my $SQL_WRAPAROUND_DATABASES = <<~'SQL';
  SELECT d.datname,
         d.datistemplate AS is_template,
         d.datallowconn AS allow_connections,
         pg_catalog.age(d.datfrozenxid) AS xid_age,
         pg_catalog.mxid_age(d.datminmxid) AS mxid_age
    FROM pg_catalog.pg_database d
   ORDER BY pg_catalog.age(d.datfrozenxid) DESC, d.datname
  SQL

my $SQL_WRAPAROUND_SETTINGS = 'SELECT jsonb_object_agg(name, setting) AS settings FROM pg_catalog.pg_settings WHERE name = ANY ($1)';

# What holds back freezing: transactions with an XID or snapshot (xmin),
# prepared transactions and replication slots with an xmin. Without the
# privilege for a view (42501) the list is left out.
my %SQL_BLOCKERS = (
    'transactions' => <<~'SQL',
      SELECT a.pid,
             a.usename AS username,
             a.datname,
             a.application_name,
             a.backend_type,
             a.state,
             a.xact_start,
             EXTRACT(EPOCH FROM (now() - a.xact_start))::float8 AS xact_seconds,
             pg_catalog.age(a.backend_xid) AS xid_age,
             pg_catalog.age(a.backend_xmin) AS xmin_age,
             left(a.query, 500) AS query
        FROM pg_catalog.pg_stat_activity a
       WHERE (a.backend_xid IS NOT NULL OR a.backend_xmin IS NOT NULL)
         AND a.pid <> pg_catalog.pg_backend_pid()
       ORDER BY greatest(pg_catalog.age(a.backend_xid), pg_catalog.age(a.backend_xmin)) DESC NULLS LAST, a.pid
      SQL
    'prepared' => <<~'SQL',
      SELECT p.gid,
             p.prepared,
             p.owner,
             p.database AS datname,
             EXTRACT(EPOCH FROM (now() - p.prepared))::float8 AS prepared_seconds,
             pg_catalog.age(p.transaction) AS xid_age
        FROM pg_catalog.pg_prepared_xacts p
       ORDER BY pg_catalog.age(p.transaction) DESC, p.gid
      SQL
    'slots' => <<~'SQL',
      SELECT s.slot_name,
             s.slot_type,
             s.database AS datname,
             s.active,
             s.active_pid,
             s.wal_status,
             pg_catalog.age(s.xmin) AS xmin_age,
             pg_catalog.age(s.catalog_xmin) AS catalog_xmin_age
        FROM pg_catalog.pg_replication_slots s
       WHERE s.xmin IS NOT NULL OR s.catalog_xmin IS NOT NULL
       ORDER BY greatest(pg_catalog.age(s.xmin), pg_catalog.age(s.catalog_xmin)) DESC, s.slot_name
      SQL

    # autovacuum names these runs "autovacuum: VACUUM s.t (to prevent wraparound)"
    'vacuums' => <<~'SQL',
      SELECT a.pid,
             a.datname,
             a.query,
             EXTRACT(EPOCH FROM (now() - a.query_start))::float8 AS seconds
        FROM pg_catalog.pg_stat_activity a
       WHERE a.backend_type = 'autovacuum worker' AND a.query LIKE '%(to prevent wraparound)%'
       ORDER BY a.query_start
      SQL
);
my @BLOCKERS = qw(transactions prepared slots vacuums);

# Global autovacuum and statistics settings (read-only); names the server
# version does not know are simply missing
my @AUTOVACUUM_SETTINGS = qw(
    autovacuum track_counts autovacuum_naptime autovacuum_max_workers autovacuum_work_mem
    autovacuum_vacuum_threshold autovacuum_vacuum_scale_factor autovacuum_vacuum_max_threshold
    autovacuum_vacuum_insert_threshold autovacuum_vacuum_insert_scale_factor
    autovacuum_analyze_threshold autovacuum_analyze_scale_factor
    autovacuum_vacuum_cost_delay autovacuum_vacuum_cost_limit
    autovacuum_freeze_max_age autovacuum_multixact_freeze_max_age
    vacuum_failsafe_age vacuum_multixact_failsafe_age
    log_autovacuum_min_duration default_statistics_target
);

my $SQL_AUTOVACUUM_SETTINGS = <<~'SQL';
  SELECT s.name, s.setting, s.unit, s.source, s.short_desc AS description, s.context
    FROM pg_catalog.pg_settings s
   WHERE s.name = ANY ($1)
   ORDER BY array_position($1, s.name::text)
  SQL

# Sessions of the server except the monitor's own connection. Query texts
# of other users are only visible with pg_read_all_stats (PostgreSQL shows
# "<insufficient privilege>" otherwise).
my $SQL_ACTIVITY = <<~'SQL';
  SELECT a.pid,
         a.usename AS username,
         a.application_name,
         host(a.client_addr) AS client_addr,
         a.datname,
         a.state,
         a.wait_event_type,
         a.wait_event,
         a.backend_type,
         a.query,
         a.query_start,
         a.xact_start,
         a.backend_start,
         EXTRACT(EPOCH FROM (now() - a.query_start))::float8 AS query_seconds,
         EXTRACT(EPOCH FROM (now() - a.xact_start))::float8 AS xact_seconds,
         pg_catalog.pg_blocking_pids(a.pid) AS blocked_by
    FROM pg_catalog.pg_stat_activity a
   WHERE a.pid <> pg_catalog.pg_backend_pid()
   ORDER BY (a.state = 'active') DESC, a.query_start NULLS LAST, a.pid
  SQL

# One session with what _visible_rows looks at
my $SQL_BACKEND = 'SELECT a.pid, a.datname, a.query FROM pg_catalog.pg_stat_activity a WHERE a.pid = $1';

my $SQL_DATABASES = <<~'SQL';
  SELECT d.datname,
         d.numbackends,
         d.xact_commit,
         d.xact_rollback,
         d.blks_read,
         d.blks_hit,
         CASE WHEN d.blks_hit + d.blks_read > 0
              THEN round(100.0 * d.blks_hit / (d.blks_hit + d.blks_read), 2) END AS cache_hit_ratio,
         d.tup_returned,
         d.tup_fetched,
         d.tup_inserted,
         d.tup_updated,
         d.tup_deleted,
         d.conflicts,
         d.deadlocks,
         d.temp_bytes,
         d.stats_reset
    FROM pg_catalog.pg_stat_database d
   WHERE d.datname IS NOT NULL
   ORDER BY d.datname
  SQL

my $SQL_SERVER = <<~'SQL';
  SELECT pg_catalog.version() AS version,
         current_setting('server_version_num')::int AS server_version_num,
         current_setting('max_connections')::int AS max_connections,
         pg_catalog.pg_postmaster_start_time() AS started_at,
         now() AS now,
         (SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE backend_type = 'client backend') AS connections,
         pg_catalog.pg_backend_pid() AS monitor_pid
  SQL

my %INT_FIELDS = map { $_ => 1 } qw(numbackends xact_commit xact_rollback blks_read blks_hit tup_returned
    tup_fetched tup_inserted tup_updated tup_deleted conflicts deadlocks temp_bytes);

# GET /api/connections/:conn_id/stats
sub stats ($self) {
    my $database = $self->_database or return;
    my %stats;
    $self->render_later;

    my $visible = $self->_visible_rows;

    return query_checked_p($database, $SQL_SERVER)->then(sub ($results) {
        $stats{'server'} = $results->hash;
        return query_checked_p($database, $SQL_ACTIVITY);
    })->then(sub ($results) {
        $stats{'activity'} = [map { _activity_json($_) } grep { $visible->($_) } @{$results->hashes->to_array}];
        return query_checked_p($database, $SQL_DATABASES);
    })->then(sub ($results) {
        $stats{'databases'} = [map { _database_json($_) } grep { $visible->($_) } @{$results->hashes->to_array}];
        $stats{'totals'}    = _totals($stats{'databases'}, $stats{'activity'});

        # running maintenance (Service::Progress); left out when it fails
        return query_checked_p($database, progress_sql($database->dbh->{'pg_server_version'}))->then(
            sub ($progress) {
                $stats{'maintenance'} = [map { progress_entry($_) } grep { $visible->($_) } @{$progress->expand->hashes->to_array}];
                return;
            },
            sub ($err) { $stats{'maintenance'} = undef; return; },
        );
    })->then(sub (@ignored) {
        $self->render('json' => \%stats);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# POST /api/connections/:conn_id/pids/:pid/cancel   { "terminate": false }
sub cancel ($self) {
    my $pid = $self->param('pid');
    return $self->reply->json_error(400, 'Invalid pid', 'detail' => 'pid must be a positive integer')
        if $pid !~ m/\A[1-9]\d{0,9}\z/x;

    my $json      = $self->req->json;
    my $terminate = ref $json eq 'HASH' && $json->{'terminate'} ? 1 : 0;
    return if $terminate && !$self->require_permission('monitor.terminate');
    my $database = $self->_database or return;

    return $self->reply->json_error(422, 'Cannot signal the monitor connection itself') if $pid == $database->pid;

    $self->render_later;
    my $function = $terminate ? 'pg_terminate_backend' : 'pg_cancel_backend';
    return $self->_visible_backend_p($database, $pid)->then(sub ($backend) {
        return $backend ? $self->signal_p($database, $backend, $terminate) : 0;
    })->then(sub ($signalled) {
        Gagnastjori::Exception->throw(404, 'Backend not found', 'detail' => "No PostgreSQL backend with pid $pid")
            unless $signalled;
        $self->app->log->info(
            sprintf 'User "%s" called %s(%d) on server %d',
            $self->current_user->{'username'}, $function, $pid, $self->param('conn_id'),
        );
        $self->audit('monitor.terminate', {'server_id' => $self->param('conn_id'), 'pid' => $pid + 0}, 'monitor.terminate') if $terminate;
        $self->render('json' => {'pid' => $pid + 0, 'terminated' => $terminate ? \1 : \0, 'signalled' => \1});
    })->catch(sub ($err) {
        $self->_render_signal_error($err, $database);
    });
}

# GET /api/connections/:conn_id/wraparound
# → { limit, settings, level, databases: [{datname, is_template, allow_connections,
#     xid_age, mxid_age, xid: state, mxid: state, level}],
#     transactions, prepared, slots, vacuums (each undef without privilege) }
sub wraparound ($self) {
    my $database = $self->_database or return;
    my $visible  = $self->_visible_rows;
    my %answer   = ('limit' => $WRAP_LIMIT);
    $self->render_later;

    my $chain = query_checked_p($database, $SQL_WRAPAROUND_SETTINGS, [@WRAPAROUND_SETTINGS])->then(sub ($results) {
        $answer{'settings'} = $results->expand->hash->{'settings'} // {};
        return query_checked_p($database, $SQL_WRAPAROUND_DATABASES);
    })->then(sub ($results) {
        $answer{'databases'} =
            [map { _wraparound_database($_, $answer{'settings'}) } grep { $visible->($_) } @{$results->hashes->to_array}];
        $answer{'level'} = worst_level(map { $_->{'level'} } @{$answer{'databases'}});
        return;
    });
    for my $name (@BLOCKERS) {
        $chain = $chain->then(sub (@ignored) {
            return query_checked_p($database, $SQL_BLOCKERS{$name})->then(
                sub ($results) {
                    my @rows = grep { $visible->($_) } @{$results->hashes->to_array};
                    $answer{$name} = _numbers([@rows > $MAX_BLOCKERS ? @rows[0 .. $MAX_BLOCKERS - 1] : @rows]);
                    return;
                },
                sub ($err) {
                    my $info = Gagnastjori::Plugin::Errors::pg_error_info($err, $database);
                    return Mojo::Promise->reject($err) if ($info->{'sqlstate'} // '') ne '42501';
                    $answer{$name} = undef; # no privilege: left out
                    return;
                },
            );
        });
    }
    return $chain->then(sub (@ignored) {
        $self->render('json' => \%answer);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# GET /api/connections/:conn_id/settings/autovacuum
# → [{name, setting, unit, source, description, context}]
sub autovacuum_settings ($self) {
    my $database = $self->_database or return;
    $self->render_later;
    return query_checked_p($database, $SQL_AUTOVACUUM_SETTINGS, [@AUTOVACUUM_SETTINGS])->then(sub ($results) {
        $self->render('json' => $results->hashes->to_array);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# POST /api/connections/:conn_id/replication-slots/drop   { slot, preview? }
sub drop_slot ($self) {
    my $json = $self->req->json;
    my $slot = ref $json eq 'HASH' ? $json->{'slot'} : undef;
    return $self->reply->json_error(
        422, 'Invalid input', 'detail' => 'slot: is not a valid name',
        'fields' => {'slot' => 'is not a valid name'},
    ) if !defined $slot || ref $slot || $slot !~ m/\A[a-z0-9_]{1,63}\z/x; # names PostgreSQL allows for slots
    my $sql = "SELECT pg_catalog.pg_drop_replication_slot('$slot')";      # literal only for the preview
    return $self->render('json' => {'sql' => [$sql], 'executed' => \0}) if $json->{'preview'};
    my $database = $self->_database or return;
    $self->render_later;
    return query_checked_p($database, 'SELECT pg_catalog.pg_drop_replication_slot($1)', $slot)->then(sub (@ignored) {
        $self->audit('monitor.drop_slot', {'server_id' => $self->param('conn_id'), 'slot' => $slot}, 'monitor.repair');
        return $self->render('json' => {'sql' => [$sql], 'executed' => \1});
    })->catch(sub ($err) {
        $self->_render_signal_error($err, $database);
    });
}

# POST /api/connections/:conn_id/db/:dbname/prepared/rollback   { gid, preview? }
# ROLLBACK PREPARED takes no parameters: the gid is quoted as literal. It has
# to run in the database of the prepared transaction, outside a transaction.
sub rollback_prepared ($self) {
    my $json = $self->req->json;
    my $gid  = ref $json eq 'HASH' ? $json->{'gid'} : undef;
    return $self->reply->json_error(422, 'Invalid input', 'detail' => 'gid: 1-200 characters', 'fields' => {'gid' => '1-200 characters'})
        if !defined $gid || ref $gid || $gid eq '' || length $gid > 200 || $gid =~ m/[\x00-\x1f\x7f]/x; ## no critic (ProhibitMagicNumbers) - GIDSIZE
    my $database =
        eval { $self->connmgr->database($self->session_id, $self->current_user->{'id'}, $self->param('conn_id'), $self->param('dbname')) }
        or
        return $self->reply->pg_error($@);
    my $sql = 'ROLLBACK PREPARED ' . $database->dbh->quote($gid);
    return $self->render('json' => {'sql' => [$sql], 'executed' => \0}) if $json->{'preview'};
    return $self->reply->json_error(
        409, 'A transaction is open on the connection',
        'detail' => 'ROLLBACK PREPARED cannot run inside a transaction',
    ) if $database->dbh->pg_ping != $TXN_IDLE;
    $self->render_later;
    return query_checked_p($database, $sql)->then(sub (@ignored) {
        $self->audit(
            'monitor.rollback_prepared', {'server_id' => $self->param('conn_id'), 'dbname' => $self->param('dbname'), 'gid' => $gid},
            'monitor.repair',
        );
        return $self->render('json' => {'sql' => [$sql], 'executed' => \1});
    })->catch(sub ($err) {
        $self->_render_signal_error($err, $database);
    });
}

# Filter for rows about sessions, statistics and maintenance: only those of
# the databases the user may see (rows without a database, such as background
# processes, stay), and no table the user may not see - named by the row
# (Service::Progress) or by the query of an autovacuum worker. What users
# write in their queries is not looked at.
sub _visible_rows ($self) {
    my $visible = $self->visible_places;
    return sub ($row) {
        my $dbname = $row->{'datname'} // ($row->{'progress'} // {})->{'datname'} // return 1;
        return 0 if !$visible->({'dbname' => $dbname});
        my @places = autovacuum_places($row->{'query'});
        push @places, {'schema' => $row->{'relation_schema'}, 'object' => $row->{'relation_name'}} if defined $row->{'relation_name'};
        return !grep { !$visible->({'dbname' => $dbname, %{$_}}) } @places;
    };
}

sub _wraparound_database ($row, $settings) {
    my $xid  = wraparound_state($row->{'xid_age'},  $settings, 'xid');
    my $mxid = wraparound_state($row->{'mxid_age'}, $settings, 'mxid');
    return {
        %{$row},
        'is_template'       => $row->{'is_template'}       ? \1 : \0,
        'allow_connections' => $row->{'allow_connections'} ? \1 : \0,
        'xid'               => $xid,
        'mxid'              => $mxid,
        'level'             => worst_level($xid->{'level'}, $mxid->{'level'}),
    };
}

# Rows with numbers as numbers and booleans as JSON booleans
sub _numbers ($rows) {
    for my $row (@{$rows}) {
        for my $key (grep { m/(?:_age|_seconds|seconds|pid)\z/x } keys %{$row}) {
            $row->{$key} += 0 if defined $row->{$key};
        }
        $row->{'active'} = $row->{'active'} ? \1 : \0 if exists $row->{'active'};
    }
    return $rows;
}

# Promise of the backend {pid, datname, query} if the monitor lists it to the
# user, otherwise undef: another one is not to be signalled either (#10)
sub _visible_backend_p ($self, $database, $pid) {
    my $visible = $self->_visible_rows;
    return query_checked_p($database, $SQL_BACKEND, $pid)->then(sub ($results) {
        my $backend = $results->hash;
        return $backend && $visible->($backend) ? $backend : undef;
    });
}

# Resolves true if the backend was signalled; rejects on missing privileges.
# The pid can belong to another backend by now: still the same database?
sub signal_p ($self, $database, $backend, $terminate) {
    my $function = $terminate ? 'pg_terminate_backend' : 'pg_cancel_backend';
    my $sql =
        "SELECT pg_catalog.$function(a.pid) FROM pg_catalog.pg_stat_activity a" . ' WHERE a.pid = $1 AND a.datname IS NOT DISTINCT FROM $2';
    return query_checked_p($database, $sql, @{$backend}{qw(pid datname)})->then(sub ($results) {
        return ($results->array // [])->[0] ? 1 : 0;
    });
}

# Missing privileges (42501) are reported as 403.
sub _render_signal_error ($self, $err, $database) {
    my $info = Gagnastjori::Plugin::Errors::pg_error_info($err, $database);
    $info->{'status'} = 403 if ($info->{'sqlstate'} // '') eq '42501';
    my $status = delete $info->{'status'};
    my $error  = delete $info->{'error'};
    return $self->reply->json_error($status, $error, %{$info});
}

# Pooled connection to the server's maintenance database
sub _database ($self) {
    my $database = eval { $self->connmgr->database($self->session_id, $self->current_user->{'id'}, $self->param('conn_id')) };
    return $database if $database;
    $self->reply->pg_error($@);
    return;
}

sub _activity_json ($row) {
    my %activity = %{$row};
    $activity{'pid'} += 0;
    $activity{$_}               = defined $activity{$_} ? $activity{$_} + 0 : undef for qw(query_seconds xact_seconds);
    $activity{'blocked_by'}     = [map { $_ + 0 } @{$activity{'blocked_by'} // []}];
    $activity{'is_gagnastjori'} = ($activity{'application_name'} // '') eq 'Gagnastjori' ? \1 : \0;
    return \%activity;
}

sub _database_json ($row) {
    my %database = %{$row};
    for my $key (keys %database) {
        $database{$key} += 0 if $INT_FIELDS{$key} && defined $database{$key};
    }
    $database{'cache_hit_ratio'} += 0 if defined $database{'cache_hit_ratio'};
    return \%database;
}

# Server-wide sums; rates are computed by the client from two samples.
sub _totals ($databases, $activity) {
    my %totals = map { $_ => 0 } qw(xact_commit xact_rollback blks_read blks_hit deadlocks);
    for my $database (@{$databases}) {
        $totals{$_} += $database->{$_} // 0 for keys %totals;
    }
    my $blocks = $totals{'blks_hit'} + $totals{'blks_read'};
    $totals{'cache_hit_ratio'} = $blocks ? sprintf('%.2f', 100 * $totals{'blks_hit'} / $blocks) + 0 : undef;

    my %states;
    for my $session (grep { ($_->{'backend_type'} // '') eq 'client backend' } @{$activity}) {
        $states{$session->{'state'} // 'unknown'}++;
    }
    $totals{'sessions_by_state'} = \%states;
    $totals{'waiting'}           = scalar grep { @{$_->{'blocked_by'}} } @{$activity};
    return \%totals;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::Monitor - Live server statistics and backend signals

=head1 DESCRIPTION

C<stats> combines C<pg_stat_activity> (without the monitor's own
connection), C<pg_stat_database> (with cache hit ratio) and server facts.
C<cancel> calls C<pg_cancel_backend> or, with C<terminate>,
C<pg_terminate_backend>; missing privileges answer 403, unknown pids and
sessions C<stats> does not list to the user 404.

=cut

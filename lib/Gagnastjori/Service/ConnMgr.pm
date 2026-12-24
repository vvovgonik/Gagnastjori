package Gagnastjori::Service::ConnMgr;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojo::EventEmitter';
use Mojo::IOLoop;
use Mojo::Pg;
use Mojo::Promise;
use Mojo::Util qw(steady_time);

use Gagnastjori::Exception;
use Gagnastjori::Plugin::Errors;

has 'servers'; # Gagnastjori::Model::Servers
has 'users';   # Gagnastjori::Model::Users
has 'crypto';  # Gagnastjori::Service::Crypto
has 'log';

has 'application_name'   => 'Gagnastjori';
has 'connect_timeout'    => 10;           # seconds, libpq connect_timeout
has 'max_idle_handles'   => 2;            # cached idle connections per pool (Mojo::Pg max_connections)
has 'max_active'         => 5;            # concurrent database handles per pool
has 'max_pools'          => 20;           # pools per session, least recently used evicted
has 'idle_timeout'       => 600;          # seconds without use until a pool is closed
has 'sweep_interval'     => 60;
has 'allow_unix_sockets' => 0;            # local socket auth runs as the app's OS user
has 'allow_pgpass'       => 0;            # ~/.pgpass of the app's OS user

my %SSL_MODES = map { $_ => 1 } qw(disable allow prefer require verify-ca verify-full);

# Environment variables libpq would otherwise use to fill in credentials or
# connection targets for profiles that do not set them.
my @LIBPQ_ENV = qw(PGPASSWORD PGPASSFILE PGSERVICE PGSERVICEFILE PGHOST PGHOSTADDR PGPORT PGUSER PGDATABASE);

# Mojo::Pg instance for a session, server profile and database. Created
# lazily; the user must be allowed to use the profile, the pool uses the
# credential the user is assigned (Model::Servers::connection_for).
sub pool ($self, $session_id, $user_id, $server_id, $dbname = undef) {
    return $self->_pool_entry($session_id, $user_id, $server_id, $dbname)->{'pg'};
}

sub _pool_entry ($self, $session_id, $user_id, $server_id, $dbname) {
    Gagnastjori::Exception->throw(401, 'No session') unless defined $session_id && length $session_id;

    # Looked up on every request: changed assignments apply at once
    my $connection = $self->connection($user_id, $server_id);
    my $pools      = $self->{'pools'}{$session_id} //= {};
    my $key        = join "\0", $server_id, $connection->{'credential_id'}, $dbname // '';
    if (my $entry = $pools->{$key}) {
        Gagnastjori::Exception->throw(404, 'Server not found') unless $entry->{'user_id'} == $user_id;
        $entry->{'last_used'} = steady_time;
        return $entry;
    }

    my $pool = $self->build_pg($connection, $dbname);
    $self->_evict_lru($pools) while keys %{$pools} >= $self->max_pools;
    my $entry = $pools->{$key} = {
        'pg'            => $pool,
        'user_id'       => $user_id,
        'server_id'     => $connection->{'id'},
        'credential_id' => $connection->{'credential_id'},
        'dbname'        => $dbname // $connection->{'maintenance_db'},
        'last_used'     => steady_time,
        'active'        => [],
    };
    $self->_start_sweeper;
    return $entry;
}

# Profile and credential (with encrypted password) a user connects with;
# throws 404 if the user may not use the profile, 400 without a login.
sub connection ($self, $user_id, $server_id) {
    my $user       = $self->users->find($user_id);
    my $connection = $user && !$user->{'disabled'} ? $self->servers->connection_for($user, $server_id) : undef;
    Gagnastjori::Exception->throw(404, 'Server not found') unless $connection;
    Gagnastjori::Exception->throw(
        400, 'No login for this server', 'detail' => 'An administrator has to add a credential to the server profile',
    ) unless defined $connection->{'credential_id'};
    return $connection;
}

# connection() with the password decrypted (password: undef without one)
sub resolve ($self, $user_id, $server_id) {
    my $connection = $self->connection($user_id, $server_id);
    my %resolved   = %{$connection};
    $resolved{'password'} = $self->_password(delete $resolved{'encrypted_password'}, $connection->{'credential_id'});
    return \%resolved;
}

# Connected Mojo::Pg::Database. Throws Gagnastjori::Exception on connection
# failure (400) or when too many handles of this pool are in use (429).
#
# Note: DBD::Pg connects synchronously; connect_timeout bounds how long the
# event loop can be blocked. Cached idle handles avoid reconnects.
sub database ($self, $session_id, $user_id, $server_id, $dbname = undef) {
    my $entry = $self->_pool_entry($session_id, $user_id, $server_id, $dbname);
    my $pool  = $entry->{'pg'};

    my $active = _prune_active($entry);
    Gagnastjori::Exception->throw(
        429, 'Too many concurrent queries on this connection',
        'detail' => 'Limit is ' . $self->max_active . '; wait for running queries to finish',
    ) if @{$active} >= $self->max_active;

    my $database = $self->_connect($pool);
    push @{$active}, $database;
    weaken $active->[-1];
    return $database;
}

# Build (but do not connect) a Mojo::Pg instance for a profile with its
# credential (connection()).
sub build_pg ($self, $connection, $dbname = undef) {
    my $password = $self->_password($connection->{'encrypted_password'}, $connection->{'credential_id'});
    return $self->_new_pg($connection, $password, $dbname)->max_connections($self->max_idle_handles);
}

sub _password ($self, $encrypted, $credential_id) {
    return if !defined $encrypted;
    my $password = eval { $self->crypto->decrypt($encrypted, "credential:$credential_id") };
    return $password if defined $password;
    return Gagnastjori::Exception->throw(
        500, 'Stored password cannot be decrypted',
        'detail' => 'Was GAGNASTJORI_MASTER_KEY changed? An administrator has to enter the password again.',
    );
}

# Test connection parameters without creating a pool. $profile holds host,
# port, maintenance_db, username, ssl_mode; $password is plain text (or undef).
# Resolves with {version, server_version_num}; rejects with
# Gagnastjori::Exception (400 for connection problems).
sub test_connection_p ($self, $profile, $password) {
    my $database = eval {
        my $pool = $self->_new_pg($profile, $password)->max_connections(0);
        $self->_connect($pool);
    } or return Mojo::Promise->reject($@);

    return $database->query_p(q{SELECT version() AS version, current_setting('server_version_num')::int AS server_version_num})
        ->then(sub ($results) {
        return $results->hash;
        })->catch(sub ($err) {
        my $info = Gagnastjori::Plugin::Errors::pg_error_info($err, $database);
        Gagnastjori::Exception->throw(
            $info->{'status'},             $info->{'error'},
            'detail' => $info->{'detail'}, 'sqlstate' => $info->{'sqlstate'},
        );
        })->finally(sub { undef $database; });
}

sub _new_pg ($self, $server, $password, $dbname = undef) {
    my $pool = Mojo::Pg->new;
    $pool->dsn($self->dsn_for($server, $dbname));
    $pool->username($server->{'username'} // '');
    $pool->password($password // '');
    return $pool;
}

# Connect without inheriting credentials from the app's environment;
# connection failures become Gagnastjori::Exception (400).
sub _connect ($self, $pool) {
    my $database = eval {
        local @ENV{@LIBPQ_ENV} = ();
        delete @ENV{@LIBPQ_ENV};
        my $connected = $pool->db;
        $self->read_sql_as_checked($connected->dbh);
        $connected;
    };
    return $database if $database;
    my $info = Gagnastjori::Plugin::Errors::pg_error_info($@);
    return Gagnastjori::Exception->throw(400, $info->{'error'}, 'detail' => $info->{'detail'});
}

# Make the server read SQL the way Gagnastjori::Service::SQLScript does, which
# the checks of user SQL rely on. Done for every handle, new or from the pool;
# DDL repeats it before each statement, as one before may change the setting.
sub read_sql_as_checked ($self, $dbh) {

    # DBD::Pg removes the backslash of \?, \: and \$ where its own, simpler
    # parser sees no quotes: PostgreSQL would get other SQL than was checked
    $dbh->{'pg_placeholder_escaped'} = 0;

    # Off (role, database, set_config): a backslash escapes quotes in '...'
    $dbh->do('SET standard_conforming_strings = on') if ($dbh->{'pg_standard_conforming_strings'} // '') ne 'on';
    return;
}

# DBD::Pg DSN with every value quoted libpq-style, so names containing
# spaces or semicolons cannot inject further parameters. A DSN that
# DBD::Pg would rewrite (see dbd_rewrites) is refused.
sub dsn_for ($self, $server, $dbname = undef) {
    my $host = $server->{'host'} // '';
    Gagnastjori::Exception->throw(400, 'Invalid server profile', 'detail' => 'host is required')
        unless length $host;
    Gagnastjori::Exception->throw(400, 'Invalid server profile', 'detail' => 'Unix socket connections are disabled')
        if !$self->allow_unix_sockets && $host =~ m{\A/}x;

    my $port = $server->{'port'} // 5432;
    Gagnastjori::Exception->throw(400, 'Invalid server profile', 'detail' => 'port must be 1-65535')
        if $port !~ m/\A\d{1,5}\z/x || $port < 1 || $port > 65_535;

    my $ssl_mode = $server->{'ssl_mode'} // 'prefer';
    Gagnastjori::Exception->throw(400, 'Invalid server profile', 'detail' => "unknown ssl_mode '$ssl_mode'")
        unless $SSL_MODES{$ssl_mode};

    my @params = (
        'host'             => $host,
        'port'             => $port,
        'dbname'           => $dbname // $server->{'maintenance_db'} // 'postgres',
        'sslmode'          => $ssl_mode,
        'application_name' => $self->application_name,
        'connect_timeout'  => $self->connect_timeout,
    );

    # A path that cannot exist (libpq warns about /dev/null not being a file)
    push @params, 'passfile' => '/nonexistent/gagnastjori-no-pgpass' unless $self->allow_pgpass;

    my @pairs;
    while (my ($name, $value) = splice @params, 0, 2) {
        push @pairs, "$name=" . _conninfo_quote($value);
    }
    my $dsn = join ';', @pairs;
    Gagnastjori::Exception->throw(
        400, 'Invalid server profile', 'detail' => 'name or host contains text that DBD::Pg would rewrite',
    ) if dbd_rewrites($dsn);
    return "dbi:Pg:$dsn";
}

# True if DBD::Pg would rewrite this text in a DSN before libpq parses it
# (DBD/Pg.pm, connect): "db=" and "database=" become "dbname=", and
# dbname="..." becomes dbname='...'. Matched without \b, so this is a
# superset of what DBD::Pg matches whatever the string's Unicode flag.
sub dbd_rewrites ($text) {
    return $text =~ m/(?:db|database)\s*=|dbname\s*=\s*"/x ? 1 : 0;
}

# Running queries of a session (server and run id chosen by the client ->
# backend pid), so a session can cancel its own queries and nothing else. A
# pid means nothing on another server.
sub register_run ($self, $session_id, $server_id, $run_id, $pid) {
    $self->{'runs'}{$session_id}{"$server_id/$run_id"} = $pid;
    return;
}

sub unregister_run ($self, $session_id, $server_id, $run_id) {
    my $runs = $self->{'runs'}{$session_id} or return;
    delete $runs->{"$server_id/$run_id"};
    delete $self->{'runs'}{$session_id} unless %{$runs};
    return;
}

sub run_pid ($self, $session_id, $server_id, $run_id) {
    return ($self->{'runs'}{$session_id // ''} // {})->{"$server_id/$run_id"};
}

# Close all pools of a session (logout).
sub release_session ($self, $session_id) {
    delete $self->{'runs'}{$session_id // ''};
    my $pools = delete $self->{'pools'}{$session_id // ''} or return 0;
    $self->_close($_) for values %{$pools};
    return scalar keys %{$pools};
}

# Close all pools for a server profile in every session (profile, its
# credentials or assignments changed, or deleted).
sub invalidate_server ($self, $server_id) {
    return $self->_close_matching(sub ($entry) {
        $entry->{'server_id'} == $server_id;
    });
}

# Close all pools of a user (groups, administrator role changed)
sub invalidate_user ($self, $user_id) {
    return $self->_close_matching(sub ($entry) {
        $entry->{'user_id'} == $user_id;
    });
}

sub _close_matching ($self, $matches) {
    my $closed = 0;
    for my $pools (values %{$self->{'pools'}}) {
        for my $key (keys %{$pools}) {
            next unless $matches->($pools->{$key});
            $self->_close(delete $pools->{$key});
            $closed++;
        }
    }
    $self->_cleanup_empty;
    return $closed;
}

# Close all pools of a user for one database of a server in every session
# (before the database is renamed, moved or dropped: PostgreSQL refuses
# while connections to it exist).
sub release_database ($self, $user_id, $server_id, $dbname) {
    my $closed = 0;
    for my $pools (values %{$self->{'pools'}}) {
        for my $key (keys %{$pools}) {
            my $entry = $pools->{$key};
            next unless $entry->{'user_id'} == $user_id && $entry->{'server_id'} == $server_id && $entry->{'dbname'} eq $dbname;
            $self->_close(delete $pools->{$key});
            $closed++;
        }
    }
    $self->_cleanup_empty;
    return $closed;
}

# Close pools unused for longer than idle_timeout.
sub sweep ($self, $now = steady_time) {
    my $closed = 0;
    for my $pools (values %{$self->{'pools'}}) {
        for my $key (keys %{$pools}) {
            my $entry = $pools->{$key};
            next if $entry->{'last_used'} + $self->idle_timeout > $now;
            next if @{_prune_active($entry)};                          # query still running
            $self->_close(delete $pools->{$key});
            $closed++;
        }
    }
    $self->_cleanup_empty;
    return $closed;
}

# Overview for diagnostics: [{session_id, server_id, dbname, active, idle_seconds}]
sub stats ($self) {
    my $now = steady_time;
    my @stats;
    for my $session_id (sort keys %{$self->{'pools'}}) {
        for my $entry (values %{$self->{'pools'}{$session_id}}) {
            push @stats, {
                'session_id'   => $session_id,
                'server_id'    => $entry->{'server_id'},
                'dbname'       => $entry->{'dbname'},
                'active'       => scalar @{_prune_active($entry)},
                'idle_seconds' => $now - $entry->{'last_used'},
            };
        }
    }
    return \@stats;
}

# Drop handles that are gone. Copying a weak reference yields a strong one,
# so the survivors are weakened again.
sub _prune_active ($entry) {
    my $active = $entry->{'active'} = [grep { defined } @{$entry->{'active'}}];
    weaken $_ for @{$active};
    return $active;
}

# Quoted libpq value; the DSN is checked as a whole in dsn_for
sub _conninfo_quote ($value) {
    Gagnastjori::Exception->throw(400, 'Invalid server profile', 'detail' => 'NUL character in connection parameter')
        if $value =~ m/\0/x;
    return q{'} . ($value =~ s/([\\'])/\\$1/gxr) . q{'};
}

sub _evict_lru ($self, $pools) {
    my ($oldest) = sort { $pools->{$a}{'last_used'} <=> $pools->{$b}{'last_used'}; } keys %{$pools};
    $self->_close(delete $pools->{$oldest});
    return;
}

# Drop cached idle handles; handles still in use by running queries are
# disconnected when their Mojo::Pg::Database objects go away.
sub _close ($self, $entry) {
    $entry->{'pg'}->max_connections(0)->reset;
    $self->emit('close' => $entry);
    return;
}

sub _cleanup_empty ($self) {
    for my $session_id (keys %{$self->{'pools'}}) {
        delete $self->{'pools'}{$session_id} unless %{$self->{'pools'}{$session_id}};
    }
    return;
}

sub _start_sweeper ($self) {
    return if $self->{'sweeper'};
    weaken(my $weak = $self);
    $self->{'sweeper'} = Mojo::IOLoop->recurring(
        $self->sweep_interval => sub ($loop) {
            return unless $weak;
            $weak->sweep;
            unless (%{$weak->{'pools'} // {}}) {
                $loop->remove(delete $weak->{'sweeper'});
            }
        },
    );
    return;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::ConnMgr - Session-scoped Mojo::Pg pools for target servers

=head1 SYNOPSIS

  my $database = eval { $c->connmgr->database($c->session_id, $user->{id}, $server_id, $dbname) }
    or return $c->reply->pg_error($@);
  $database->query_p($sql)->then(...)->catch(sub ($err) { $c->reply->pg_error($err, $database) });

=head1 DESCRIPTION

Keeps one L<Mojo::Pg> instance per C<session_id + server_id + database>.
Sessions never share pools. The server profile is loaded (and its password
decrypted with associated data C<user:$user_id>) only when a pool is created.

=over

=item * Connection parameters are quoted libpq-style in the DSN; user name
and password are passed separately to DBI.

=item * Every handle reads SQL as L<Gagnastjori::Service::SQLScript> does
(C<read_sql_as_checked>): C<standard_conforming_strings> is on, and DBD::Pg
does not remove backslashes.

=item * C<application_name> identifies Gagnastjori connections in
C<pg_stat_activity>.

=item * Credentials from the app's environment (C<PGPASSWORD>, ...) and
C<~/.pgpass> are never used, and Unix socket hosts are rejected unless
C<allow_pgpass> / C<allow_unix_sockets> are set: otherwise any app user could
connect with the app server's own database privileges.

=item * Pools are closed on logout (C<release_session>), on profile change
or deletion (C<invalidate_server>) and after C<idle_timeout>.

=back

=cut

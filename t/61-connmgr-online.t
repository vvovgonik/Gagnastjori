# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::URL;
use Mojo::Pg;
use Time::HiRes qw(sleep);
use Gagnastjori::Service::ConnMgr;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;

my $url      = Mojo::URL->new($ENV{'TEST_ONLINE'});
my $password = $url->password;

# Without a password in TEST_ONLINE the test relies on ~/.pgpass
my $test = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'connections' => {'allow_pgpass' => defined $password ? 0 : 1, 'max_active' => 2},
    },
);
my $app     = $test->app;
my $connmgr = $app->connmgr;

# A per-run application_name keeps this test's backends apart from other
# Gagnastjori instances (e.g. a running dev server) on the same PostgreSQL
is $connmgr->application_name, 'Gagnastjori', 'default application_name';
my $app_name = "Gagnastjori test $$";
$connmgr->application_name($app_name);

my $user   = $app->users->add('alice', 'x', 'is_admin' => 1);
my %server = (
    'name'           => 'test',
    'host'           => $url->host || 'localhost',
    'port'           => $url->port || 5432,
    'maintenance_db' => ($url->path->parts->[0] // 'postgres'),
    'ssl_mode'       => 'prefer',
);
my %login = ('username' => $url->username // $ENV{'USER'}, 'password' => $password);
my $srv   = $app->add_server(\%server, \%login);

my $admin = Mojo::Pg->new($ENV{'TEST_ONLINE'});

sub backends ($admin) {
    return $admin->db->query('SELECT count(*) FROM pg_stat_activity WHERE application_name = ?', $app_name)->array->[0];
}

subtest 'connect and query' => sub {
    my $database = $connmgr->database('sess-1', $user, $srv);
    isa_ok $database, 'Mojo::Pg::Database';
    is $database->query('SELECT current_setting(?)', 'application_name')->array->[0], $app_name,                 'application_name';
    is $database->query('SELECT current_database()')->array->[0],                     $server{'maintenance_db'}, 'maintenance db';

    my $done;
    $database->query_p('SELECT 42 AS answer')->then(sub ($res) {
        $done = $res->hash->{'answer'};
    })->wait;
    is $done, 42, 'non-blocking query works';
};

subtest 'sessions do not share connections' => sub {
    my $db1 = $connmgr->database('sess-1', $user, $srv);
    my $db2 = $connmgr->database('sess-2', $user, $srv);
    isnt $db1->pid,                             $db2->pid,                             'different backends';
    isnt $connmgr->pool('sess-1', $user, $srv), $connmgr->pool('sess-2', $user, $srv), 'different pools';
};

subtest 'concurrency limit' => sub {
    my @held = map { $connmgr->database('sess-3', $user, $srv) } 1 .. 2;
    my $ok   = eval { $connmgr->database('sess-3', $user, $srv); 1 };
    ok !$ok, 'third handle refused';
    is $@->status, 429, 'status 429' if ref $@;
    @held = ();
    ok $connmgr->database('sess-3', $user, $srv), 'available again after release';
};

subtest 'release closes backends' => sub {
    my $database = $connmgr->database('sess-4', $user, $srv);
    undef $database; # back to idle cache
    ok backends($admin) >= 1, 'idle connection cached';
    $connmgr->release_session($_) for qw(sess-1 sess-2 sess-3 sess-4);
    my $count;
    for (1 .. 20) {  # backend exit is asynchronous
        $count = backends($admin);
        last unless $count;
        sleep 0.1;
    }
    is $count, 0, 'no Gagnastjori backends left';
};

subtest 'connection errors are structured' => sub {
    my $bad   = $app->add_server({%server, 'name' => 'bad'}, {'username' => 'gagnastjori_no_such_role', 'password' => 'wrong'});
    my $ok    = eval { $connmgr->database('sess-5', $user, $bad); 1 };
    my $error = $@;
    ok !$ok, 'failed';
    isa_ok $error, 'Gagnastjori::Exception';
    is $error->status, 400,                                    'status 400';
    is $error->error,  'Could not connect to database server', 'error';
    like $error->detail,   qr/gagnastjori_no_such_role/, 'detail from libpq';
    unlike $error->detail, qr/wrong/,                    'password not in detail';

    my $missing = $app->add_server({%server, 'name' => 'nodb'}, \%login);
    ok !(eval { $connmgr->database('sess-5', $user, $missing, 'gagnastjori_no_such_db'); 1 } // 0), 'dies';
    is $@->status, 400, 'unknown database → 400' if ref $@;
};

subtest 'pgpass and environment are not used without permission' => sub {
    plan 'skip_all' => 'needs a password-less TEST_ONLINE (credentials from ~/.pgpass)' if defined $password;

    my $strict = Gagnastjori::Service::ConnMgr->new('servers' => $app->servers, 'users' => $app->users, 'crypto' => $app->crypto);
    my $nopw   = $app->add_server({%server, 'name' => 'nopw'}, {'username' => $login{'username'}});
    my $ok     = eval { $strict->database('sess-6', $user, $nopw); 1 };
    if ($ok) {
        plan 'skip_all' => 'server does not require a password (trust auth); nothing to verify';
    }
    is $@->status, 400, '~/.pgpass ignored by default';

    local $ENV{'PGPASSFILE'} = "$ENV{'HOME'}/.pgpass";
    $ok = eval { $strict->database('sess-6', $user, $nopw); 1 };
    ok !$ok, 'PGPASSFILE from environment ignored';
};

done_testing;

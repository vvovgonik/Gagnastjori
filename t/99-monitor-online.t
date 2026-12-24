# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;
use Mojo::Promise;
use Mojo::URL;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url  = Mojo::URL->new($ENV{'TEST_ONLINE'});
my $role = "gagnastjori_test_role_$$";

my $admin = Mojo::Pg->new($ENV{'TEST_ONLINE'});
$admin->db->query(qq{CREATE ROLE "$role" LOGIN PASSWORD 'pw'});

my $test = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
        'connections' => {'allow_pgpass' => defined $url->password ? 0 : 1},
    },
);
my $app = $test->app;
$app->users->add('alice', $app->passwords->hash('alice-password-123'), 'is_admin' => 1);

# bob may use everything but the profiles of this test are not assigned to him
$app->groups->add_member($app->groups->find_by_name('DBA')->{'id'}, $app->users->add('bob', $app->passwords->hash('bob-password-123')));

sub login ($name) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => "$name-password-123"})->status_is(200);
    return ($client, {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')});
}
my ($alice, $alice_headers) = login('alice');
my ($bob,   $bob_headers)   = login('bob');

my %profile = (
    'ssl_mode'       => 'prefer', # the test server may have no TLS
    'host'           => $url->host || 'localhost',
    'port'           => $url->port || 5432,
    'maintenance_db' => $url->path->parts->[0] // 'postgres',
    'username'       => $url->username         // $ENV{'USER'},
    'password'       => $url->password,
);
$alice->post_ok('/api/admin/servers' => $alice_headers => 'json' => {%profile, 'name' => 'admin'})->status_is(201);
my $conn = $alice->tx->res->json('/id');
$alice->post_ok(
    '/api/admin/servers' => $alice_headers => 'json' => {
        %profile, 'name' => 'limited', 'username' => $role,
        'password' => 'pw',
    },
)->status_is(201);
my $limited = $alice->tx->res->json('/id');

# A long-running query in a separate (non-Gagnastjori) session
sub sleeper ($seconds) {
    my $postgres = Mojo::Pg->new($ENV{'TEST_ONLINE'});
    my $database = $postgres->db;
    my $pid      = $database->pid;
    my $promise  = $database->query_p("SELECT pg_sleep($seconds) /* gagnastjori-sleeper */");
    return ($pid, $promise, $database, $postgres);
}

sub stats ($client = $alice, $id = $conn) {
    $client->get_ok("/api/connections/$id/stats")->status_is(200);
    return $client->tx->res->json;
}

subtest 'statistics' => sub {
    my ($pid, $promise, @keep) = sleeper(2);
    Mojo::Promise->timer(0.3)->wait;
    my $stats = stats();

    like $stats->{'server'}{'version'}, qr/\APostgreSQL/x, 'version';
    ok $stats->{'server'}{'max_connections'} > 0, 'max_connections';
    ok $stats->{'server'}{'connections'} >= 2,    'connection count';
    my $monitor_pid = $stats->{'server'}{'monitor_pid'};
    ok !grep({ $_->{'pid'} == $monitor_pid; } @{$stats->{'activity'}}), 'own monitor connection hidden';

    my ($sleeping) = grep { $_->{'pid'} == $pid } @{$stats->{'activity'}};
    ok $sleeping, 'sleeping session listed';
    is $sleeping->{'state'}, 'active', 'state';
    like $sleeping->{'query'}, qr/gagnastjori-sleeper/x, 'query text';
    is $sleeping->{'wait_event'}, 'PgSleep', 'wait event';
    ok $sleeping->{'query_seconds'} > 0, 'duration';
    is_deeply $sleeping->{'blocked_by'}, [], 'not blocked';
    is $sleeping->{'is_gagnastjori'}, 0, 'not a Gagnastjori connection';

    my ($database) = grep { $_->{'datname'} eq ($url->path->parts->[0] // 'postgres') } @{$stats->{'databases'}};
    ok $database,                                                                       'pg_stat_database row';
    ok defined $database->{'cache_hit_ratio'} && $database->{'cache_hit_ratio'} <= 100, 'cache hit ratio';
    ok $database->{'xact_commit'} > 0,                                                  'commits';
    ok $stats->{'totals'}{'sessions_by_state'}{'active'} >= 1,                          'active sessions counted';
    ok defined $stats->{'totals'}{'cache_hit_ratio'},                                   'total cache hit ratio';

    Mojo::Promise->all_settled($promise)->wait;
};

subtest 'cancel and terminate' => sub {
    my ($pid, $promise, $database) = sleeper(5);
    Mojo::Promise->timer(0.3)->wait;
    my $started = time;
    $alice->post_ok("/api/connections/$conn/pids/$pid/cancel" => $alice_headers => 'json' => {})
        ->status_is(200)
        ->json_is('/pid'        => $pid)
        ->json_is('/terminated' => 0);
    Mojo::Promise->all_settled($promise)->wait;
    ok time - $started < 4, 'query stopped early';
    is $database->dbh->state, '57014', 'session got query_canceled';
    ok $database->ping, 'session still alive after cancel';

    my ($pid2, $promise2, $db2) = sleeper(5);
    Mojo::Promise->timer(0.3)->wait;
    $alice->post_ok("/api/connections/$conn/pids/$pid2/cancel" => $alice_headers => 'json' => {'terminate' => \1})
        ->status_is(200)
        ->json_is('/terminated' => 1);
    Mojo::Promise->all_settled($promise2)->wait;
    Mojo::Promise->timer(0.3)->wait;
    ok !grep({ $_->{'pid'} == $pid2; } @{stats()->{'activity'}}), 'terminated session gone';
};

subtest 'validation and errors' => sub {
    $alice->post_ok("/api/connections/$conn/pids/abc/cancel"         => $alice_headers => 'json' => {})->status_is(400);
    $alice->post_ok("/api/connections/$conn/pids/0/cancel"           => $alice_headers => 'json' => {})->status_is(400);
    $alice->post_ok("/api/connections/$conn/pids/12345678901/cancel" => $alice_headers => 'json' => {})->status_is(400);
    $alice->post_ok("/api/connections/$conn/pids/999999/cancel"      => $alice_headers => 'json' => {})
        ->status_is(404)
        ->json_is('/error' => 'Backend not found');

    my $monitor_pid = stats()->{'server'}{'monitor_pid'};
    $alice->post_ok("/api/connections/$conn/pids/$monitor_pid/cancel" => $alice_headers => 'json' => {})
        ->status_is(422)
        ->json_is('/error' => 'Cannot signal the monitor connection itself');

    $alice->post_ok("/api/connections/$conn/pids/1/cancel" => 'json' => {})->status_is(403, 'CSRF');
    $bob->post_ok("/api/connections/$conn/pids/1/cancel" => $bob_headers => 'json' => {})->status_is(404, 'foreign server');
    $bob->get_ok("/api/connections/$conn/stats")->status_is(404);
    Test::Mojo->new($app)->get_ok("/api/connections/$conn/stats")->status_is(401);
};

subtest 'missing privileges' => sub {
    my ($pid, $promise) = sleeper(3);
    Mojo::Promise->timer(0.3)->wait;
    my $stats = stats($alice, $limited);
    my ($other) = grep { $_->{'pid'} == $pid } @{$stats->{'activity'}};
    is $other->{'query'}, '<insufficient privilege>', 'query of other role hidden by PostgreSQL';

    $alice->post_ok("/api/connections/$limited/pids/$pid/cancel" => $alice_headers => 'json' => {})
        ->status_is(403)
        ->json_is('/sqlstate' => '42501');
    Mojo::Promise->all_settled($promise)->wait;
};

subtest 'cancel own query from the query tool' => sub {
    my $database = "/api/connections/$conn/db/" . ($url->path->parts->[0] // 'postgres');
    my ($result, $started) = (undef, time);
    my $running = $alice->ua->post_p("$database/query" => $alice_headers => 'json' => {'sql' => 'SELECT pg_sleep(5)', 'run_id' => 'tab-1'})
        ->then(sub ($transaction) {
        $result = $transaction->res;
        });

    Mojo::Promise->timer(0.4)->wait;
    $bob->post_ok("$database/query/cancel" => $bob_headers => 'json' => {'run_id' => 'tab-1'})->status_is(404, 'other user cannot cancel');
    $alice->post_ok(($database =~ s{/$conn/}{/$limited/}xr) . '/query/cancel' => $alice_headers => 'json' => {'run_id' => 'tab-1'})
        ->status_is(404, 'the process id belongs to another server');
    $alice->post_ok("$database/query/cancel" => $alice_headers => 'json' => {'run_id' => 'tab-1'})
        ->status_is(200)
        ->json_is('/cancelled' => 1);
    $running->wait;
    is $result->code,              422,     'query answered 422';
    is $result->json('/sqlstate'), '57014', 'query_canceled';
    ok time - $started < 4, 'stopped early';

    $alice->post_ok("$database/query/cancel" => $alice_headers => 'json' => {'run_id' => 'tab-1'})->status_is(404, 'run finished');
    $alice->post_ok("$database/query/cancel" => $alice_headers => 'json' => {})->status_is(400);
    $alice->post_ok("$database/query"        => $alice_headers => 'json' => {'sql' => 'SELECT 1', 'run_id' => 'bad id!'})->status_is(400);
    $alice->post_ok("$database/query"        => $alice_headers => 'json' => {'sql' => 'SELECT 1', 'run_id' => 'tab-2'})->status_is(
        200,
        'connection usable after cancel',
    );
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
Mojo::Promise->timer(0.3)->wait;
$admin->db->query(qq{DROP ROLE IF EXISTS "$role"});

done_testing;

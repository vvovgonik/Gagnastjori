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
use Mojo::URL;
use Mojo::Util qw(url_escape);

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url = Mojo::URL->new($ENV{'TEST_ONLINE'});

my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb = "gagnastjori_test_$$";
$admin->db->query(qq{CREATE DATABASE "$testdb"});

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

$alice->post_ok(
    '/api/admin/servers' => $alice_headers => 'json' => {
        'ssl_mode'       => 'prefer', # the test server may have no TLS
        'name'           => 'local',
        'host'           => $url->host || 'localhost',
        'port'           => $url->port || 5432,
        'maintenance_db' => $url->path->parts->[0] // 'postgres',
        'username'       => $url->username         // $ENV{'USER'},
        'password'       => $url->password,
    },
)->status_is(201);
my $db_url   = '/api/connections/' . $alice->tx->res->json('/id') . "/db/$testdb";
my $url_role = $url->username // $ENV{'USER'};
$alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => <<~'SQL'})->status_is(200);
  CREATE SCHEMA filled;
  CREATE TABLE filled.t (id int PRIMARY KEY);
  CREATE VIEW filled.v AS SELECT * FROM filled.t;
  CREATE SEQUENCE filled.s;
  CREATE FUNCTION filled.f() RETURNS int LANGUAGE sql AS 'SELECT 1';
  CREATE TYPE filled.mood AS ENUM ('ok');
  CREATE TABLE public.ref (id int REFERENCES filled.t (id));
  SQL

sub schema_exists ($name) {
    return $alice->post_ok(
        "$db_url/query" => $alice_headers => 'json' => {'sql' => "SELECT count(*) FROM pg_namespace WHERE nspname = '$name'"},)
        ->tx->res->json('/rows/0/0');
}

subtest 'roles' => sub {
    $alice->get_ok("$db_url/roles")->status_is(200);
    my @names = map { $_->{'name'} } @{$alice->tx->res->json};
    ok scalar(grep { $_ eq $url_role } @names), 'connected role listed';
    ok !grep({ m/\Apg_/x; } @names),            'no predefined pg_ roles';
};

subtest 'create' => sub {
    $alice->post_ok(
        "$db_url/ddl/schema" => $alice_headers => 'json' => {'values' => {'name' => 'Neu "1"', 'comment' => q{it's}}, 'preview' => 1},)
        ->status_is(200)
        ->json_is('/executed' => 0)
        ->json_is('/sql'      => ['CREATE SCHEMA "Neu ""1"""', q{COMMENT ON SCHEMA "Neu ""1""" IS 'it''s'}]);
    is schema_exists('Neu "1"'), 0, 'preview does not execute';

    $alice->post_ok(
        "$db_url/ddl/schema" => $alice_headers => 'json' => {'values' => {'name' => 'Neu "1"', 'owner' => $url_role, 'comment' => q{it's}}},
    )->status_is(200)->json_is('/executed' => 1)->json_has('/duration_ms');
    $alice->get_ok("$db_url/ddl/schema?name=" . url_escape('Neu "1"'))
        ->status_is(200)
        ->json_is('/name'           => 'Neu "1"')
        ->json_is('/owner'          => $url_role)
        ->json_is('/comment'        => q{it's})
        ->json_is('/is_system'      => 0)
        ->json_is('/objects/tables' => 0);

    $alice->post_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'values' => {'name' => 'Neu "1"'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42P06')
        ->json_is('/sql'      => ['CREATE SCHEMA "Neu ""1"""']);
    $alice->post_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'values' => {'name' => 'x', 'owner' => 'no_such_role_42'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42704');
    is schema_exists('x'), 0, 'failed statement leaves nothing behind';
    $alice->post_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'values' => {}})
        ->status_is(422)
        ->json_is('/fields/name' => 'is required');
};

subtest 'invalid comment' => sub {
    $alice->post_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'values' => {'name' => 'tx_test', 'comment' => "a\x{0}b"}})
        ->status_is(422);
    is schema_exists('tx_test'), 0, 'rejected before anything runs';
};

subtest 'alter' => sub {
    $alice->patch_ok("$db_url/ddl/schema" => $alice_headers => 'json' =>
            {'target' => {'name' => 'Neu "1"'}, 'changes' => {'name' => 'renamed', 'comment' => undef}},)
        ->status_is(200)
        ->json_is('/sql' => ['COMMENT ON SCHEMA "Neu ""1""" IS NULL', 'ALTER SCHEMA "Neu ""1""" RENAME TO "renamed"']);
    $alice->get_ok("$db_url/ddl/schema?name=renamed")->status_is(200)->json_is('/comment' => undef);
    $alice->patch_ok(
        "$db_url/ddl/schema" => $alice_headers => 'json' => {'target' => {'name' => 'renamed'}, 'changes' => {'name' => 'filled'}},)
        ->status_is(422)
        ->json_is('/sqlstate' => '42P06');
    $alice->patch_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'target' => {'name' => 'gone'}, 'changes' => {'name' => 'x'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '3F000');
    $alice->patch_ok(
        "$db_url/ddl/schema" => $alice_headers => 'json' => {'target' => {'name' => 'pg_catalog'}, 'changes' => {'name' => 'x'}},)
        ->status_is(422)
        ->json_is('/error' => 'System schemas cannot be changed');
    $alice->patch_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'target' => {'name' => 'renamed'}})->status_is(400);
};

subtest 'atomic changes' => sub {

    # The rename fails after the comment succeeded: nothing may change
    $alice->patch_ok("$db_url/ddl/schema" => $alice_headers => 'json' =>
            {'target' => {'name' => 'renamed'}, 'changes' => {'comment' => 'kept?', 'name' => 'filled'}},)->status_is(422);
    $alice->get_ok("$db_url/ddl/schema?name=renamed")->json_is('/comment' => undef, 'comment rolled back');
};

subtest 'drop' => sub {
    $alice->get_ok("$db_url/ddl/schema?name=filled")
        ->status_is(200)
        ->json_is('/objects' => {'tables' => 1, 'views' => 1, 'materialized_views' => 0, 'sequences' => 1, 'functions' => 1, 'types' => 1});
    $alice->delete_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'target' => {'name' => 'filled'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01')
        ->json_has('/detail');
    is schema_exists('filled'), 1, 'still there without CASCADE';
    $alice->delete_ok(
        "$db_url/ddl/schema" => $alice_headers => 'json' => {'target' => {'name' => 'filled'}, 'cascade' => 1, 'preview' => 1},)
        ->status_is(200)
        ->json_is('/sql' => ['DROP SCHEMA "filled" CASCADE']);
    $alice->delete_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'target' => {'name' => 'filled'}, 'cascade' => 1})
        ->status_is(200);
    is schema_exists('filled'), 0, 'dropped with CASCADE';
    $alice->delete_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'target' => {'name' => 'renamed'}})->status_is(200);
    $alice->get_ok("$db_url/ddl/schema?name=renamed")->status_is(404);
};

subtest 'history' => sub {
    $alice->get_ok("$db_url/history")->status_is(200);
    my @sql = map { $_->{'sql'} } @{$alice->tx->res->json};
    ok scalar(grep { $_ eq 'DROP SCHEMA "renamed";' } @sql),     'executed DDL in the query history';
    ok scalar(grep { $_ eq 'CREATE SCHEMA "Neu ""1""";' } @sql), 'failed DDL too';
};

subtest 'request validation and access' => sub {
    $alice->post_ok("$db_url/ddl/nope" => $alice_headers => 'json' => {'values' => {}})
        ->status_is(404)
        ->json_is('/error' => 'Unknown object kind');
    $alice->post_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'values' => 'x'})->status_is(400);
    $alice->post_ok("$db_url/ddl/schema" => $alice_headers => 'json' => [1])->status_is(400);
    $alice->delete_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {})->status_is(400);
    $alice->post_ok("$db_url/ddl/schema" => 'json' => {'values' => {'name' => 'csrf'}})->status_is(403, 'CSRF token required');
    $bob->post_ok("$db_url/ddl/schema" => $bob_headers => 'json' => {'values' => {'name' => 'bobs'}})->status_is(404, 'foreign server');
    Test::Mojo->new($app)->get_ok("$db_url/roles")->status_is(401);
    is schema_exists('csrf') + schema_exists('bobs'), 0, 'nothing created';
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

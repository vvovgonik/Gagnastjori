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
my $db_url = '/api/connections/' . $alice->tx->res->json('/id') . "/db/$testdb";
$alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => <<~'SQL'})->status_is(200);
  CREATE SCHEMA other;
  CREATE TABLE item (id bigint PRIMARY KEY, name text);
  CREATE TABLE auto (id int GENERATED ALWAYS AS IDENTITY, name text);
  SQL

sub rows_of ($sql) {
    return $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => $sql})->tx->res->json('/rows');
}
my $sequence = "$db_url/ddl/sequence";

subtest 'create' => sub {
    my %values = (
        'schema'   => 'public',              'name'  => 'item "ids"', 'data_type' => 'bigint', 'increment' => '10', 'minvalue' => '5',
        'maxvalue' => '9223372036854775807', 'start' => '5',          'cache'     => '1',      'cycle'     => \0,
        'owned_by' => {'table' => 'item', 'column' => 'id'}, 'comment' => q{item's ids},
    );
    $alice->post_ok($sequence => $alice_headers => 'json' => {'values' => \%values, 'preview' => 1})->status_is(200)->json_is(
        '/sql/0' =>
'CREATE SEQUENCE "public"."item ""ids""" AS bigint INCREMENT BY 10 MINVALUE 5 MAXVALUE 9223372036854775807 START WITH 5 CACHE 1 OWNED BY "public"."item"."id"',
    );
    $alice->post_ok($sequence => $alice_headers => 'json' => {'values' => \%values})->status_is(200);

    my $props = "$sequence?schema=public&name=" . url_escape('item "ids"');
    $alice->get_ok($props)
        ->status_is(200)
        ->json_is('/data_type'  => 'bigint')
        ->json_is('/increment'  => '10')
        ->json_is('/start'      => '5')
        ->json_is('/maxvalue'   => '9223372036854775807')
        ->json_is('/cycle'      => 0)
        ->json_is('/owned_by'   => {'table' => 'item', 'column' => 'id'})
        ->json_is('/identity'   => 0)
        ->json_is('/comment'    => q{item's ids})
        ->json_is('/last_value' => undef);
    is rows_of(q{SELECT nextval('public."item ""ids"""'), nextval('public."item ""ids"""')})->[0][1], 15, 'increment 10';
    $alice->get_ok($props)->json_is('/last_value' => '15');

    for my $bad (
        ['increment' => '0'], ['start'    => '1e5'], ['minvalue' => '9223372036854775808'], ['data_type' => 'numeric'],
        ['cache'     => '0'], ['owned_by' => 'item.id'],
        )
    {
        $alice->post_ok($sequence => $alice_headers => 'json' => {'values' => {%values, 'name' => 'bad', @{$bad}}})
            ->status_is(422)
            ->json_has("/fields/$bad->[0]");
    }
    $alice->post_ok($sequence => $alice_headers => 'json' => {'values' => {'schema' => 'public', 'name' => 'plain'}})
        ->status_is(200)
        ->json_is('/sql' => ['CREATE SEQUENCE "public"."plain"']);
    $alice->post_ok($sequence => $alice_headers => 'json' =>
            {'values' => {'schema' => 'public', 'name' => 'small', 'data_type' => 'smallint', 'maxvalue' => '100000'}},)
        ->status_is(422)
        ->json_is('/sqlstate' => '22023', 'MAXVALUE out of range for smallint');
};

subtest 'alter and actions' => sub {
    my $target = {'schema' => 'public', 'name' => 'item "ids"'};
    $alice->patch_ok($sequence => $alice_headers => 'json' =>
            {'target' => $target, 'changes' => {'increment' => '1', 'minvalue' => undef, 'cycle' => \1, 'owned_by' => undef}},)
        ->status_is(200)
        ->json_is('/sql' => ['ALTER SEQUENCE "public"."item ""ids""" INCREMENT BY 1 NO MINVALUE CYCLE OWNED BY NONE']);
    my $props = "$sequence?schema=public&name=" . url_escape('item "ids"');
    $alice->get_ok($props)->json_is('/minvalue' => '1')->json_is('/cycle' => 1)->json_is('/owned_by' => undef);

    $alice->post_ok("$sequence/action/setval" => $alice_headers => 'json' => {'target' => $target, 'options' => {'value' => '100'}})
        ->status_is(200)
        ->json_is('/sql' => [q{SELECT pg_catalog.setval('"public"."item ""ids"""'::pg_catalog.regclass, 100, true)}]);
    is rows_of(q{SELECT nextval('public."item ""ids"""')})->[0][0], 101, 'setval is_called';
    $alice->post_ok(
        "$sequence/action/setval" => $alice_headers => 'json' => {'target' => $target, 'options' => {'value' => '7', 'is_called' => \0}},)
        ->status_is(200);
    is rows_of(q{SELECT nextval('public."item ""ids"""')})->[0][0], 7, 'setval not called';
    $alice->post_ok("$sequence/action/restart" => $alice_headers => 'json' => {'target' => $target})
        ->status_is(200)
        ->json_is('/sql' => ['ALTER SEQUENCE "public"."item ""ids""" RESTART']);
    is rows_of(q{SELECT nextval('public."item ""ids"""')})->[0][0], 5, 'restart at start value';
    $alice->post_ok("$sequence/action/restart" => $alice_headers => 'json' => {'target' => $target, 'options' => {'value' => '42'}})
        ->status_is(200);
    is rows_of(q{SELECT nextval('public."item ""ids"""')})->[0][0], 42, 'restart with value';
    $alice->post_ok("$sequence/action/setval" => $alice_headers => 'json' => {'target' => $target, 'options' => {}})
        ->status_is(422)
        ->json_has('/fields/value');
    $alice->post_ok("$sequence/action/nope" => $alice_headers => 'json' => {'target' => $target})->status_is(404);

    $alice->patch_ok($sequence => $alice_headers => 'json' =>
            {'target' => $target, 'changes' => {'name' => 'ids', 'schema' => 'other', 'comment' => undef}},)
        ->status_is(200)
        ->json_is('/sql/1' => 'ALTER SEQUENCE "public"."item ""ids""" RENAME TO "ids"')
        ->json_is('/sql/2' => 'ALTER SEQUENCE "public"."ids" SET SCHEMA "other"');
    $alice->get_ok("$sequence?schema=other&name=ids")->status_is(200)->json_is('/comment' => undef);
    $alice->patch_ok($sequence => $alice_headers => 'json' => {'target' => {'schema' => 'other', 'name' => 'ids'}, 'changes' => {}})
        ->status_is(422);
};

subtest 'identity sequence' => sub {
    $alice->get_ok("$sequence?schema=public&name=auto_id_seq")
        ->status_is(200)
        ->json_is('/identity'  => 1)
        ->json_is('/owned_by'  => {'table' => 'auto', 'column' => 'id'})
        ->json_is('/data_type' => 'integer');
    $alice->patch_ok($sequence => $alice_headers => 'json' =>
            {'target' => {'schema' => 'public', 'name' => 'auto_id_seq'}, 'changes' => {'increment' => '2'}},)->status_is(200);
    $alice->delete_ok($sequence => $alice_headers => 'json' => {'target' => {'schema' => 'public', 'name' => 'auto_id_seq'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01', 'identity sequence belongs to its column');
};

subtest 'drop and options' => sub {
    rows_of(q{CREATE TABLE other.uses (n bigint DEFAULT nextval('other.ids'))});
    $alice->delete_ok($sequence => $alice_headers => 'json' => {'target' => {'schema' => 'other', 'name' => 'ids'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01');
    $alice->delete_ok($sequence => $alice_headers => 'json' => {'target' => {'schema' => 'other', 'name' => 'ids'}, 'cascade' => 1})
        ->status_is(200)
        ->json_is('/sql' => ['DROP SEQUENCE "other"."ids" CASCADE']);
    $alice->get_ok("$sequence?schema=other&name=ids")->status_is(404);
    $alice->get_ok("$sequence?schema=public&name=item")->status_is(404, 'a table is no sequence');

    $alice->get_ok("$sequence/options")->status_is(200)->json_is('/data_types' => [qw(smallint integer bigint)])->json_hasnt('/columns');
    $alice->get_ok("$sequence/options?schema=public")->status_is(200)->json_is('/columns/0' => {'table' => 'auto', 'column' => 'id'});
    ok grep({ $_ eq 'other'; } @{$alice->tx->res->json('/schemas')}), 'schemas';
};

subtest 'access' => sub {
    $alice->post_ok($sequence => 'json' => {'values' => {'schema' => 'public', 'name' => 'x'}})->status_is(403);
    $bob->post_ok($sequence => $bob_headers => 'json' => {'values' => {'schema' => 'public', 'name' => 'x'}})->status_is(404);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

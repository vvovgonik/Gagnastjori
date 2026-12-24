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

sub rows_of ($sql) {
    return $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => $sql})->tx->res->json('/rows');
}

# Contrib extensions used below; skip when the server lacks them
my %available =
    map { $_->[0] => 1 } @{rows_of(q{SELECT name FROM pg_available_extensions WHERE name IN ('citext', 'cube', 'earthdistance')})};
if (keys %available < 3) {
    $admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});
    plan 'skip_all' => 'needs the contrib extensions citext, cube and earthdistance';
}
rows_of('CREATE SCHEMA other');
my $extension = "$db_url/ddl/extension";

subtest 'tree and options' => sub {
    $alice->get_ok("$db_url/extensions")
        ->status_is(200)
        ->json_is('/0/label'           => 'plpgsql')
        ->json_is('/0/type'            => 'extension')
        ->json_is('/0/has_children'    => 0)
        ->json_is('/0/metadata/schema' => 'pg_catalog');
    $alice->get_ok("$extension/options")->status_is(200)->json_is('/is_superuser' => 1)->json_is('/can_create' => 1);
    my %by_label = map { $_->{'name'} => $_ } @{$alice->tx->res->json('/available')};
    is $by_label{'citext'}{'trusted'}, 1, 'citext is trusted';
    is_deeply $by_label{'earthdistance'}{'requires'}, ['cube'], 'earthdistance requires cube';
    ok scalar(grep { $_ eq '1.4' } @{$by_label{'citext'}{'versions'}}), 'versions';
    is $by_label{'plpgsql'}{'installed_version'}, '1.0', 'installed version';
};

subtest 'install, update, move' => sub {
    $alice->post_ok($extension => $alice_headers => 'json' =>
            {'values' => {'name' => 'citext', 'schema' => 'other', 'version' => '1.4', 'comment' => 'case'}, 'preview' => 1},)
        ->status_is(200)
        ->json_is('/sql' => [q{CREATE EXTENSION "citext" SCHEMA "other" VERSION '1.4'}, q{COMMENT ON EXTENSION "citext" IS 'case'}]);
    $alice->post_ok($extension => $alice_headers => 'json' =>
            {'values' => {'name' => 'citext', 'schema' => 'other', 'version' => '1.4', 'comment' => 'case'}},)->status_is(200);
    $alice->get_ok("$extension?name=citext")
        ->status_is(200)
        ->json_is('/version'     => '1.4')
        ->json_is('/schema'      => 'other')
        ->json_is('/comment'     => 'case')
        ->json_is('/relocatable' => 1)
        ->json_is('/dependents'  => []);
    ok scalar(grep { $_ eq '1.8' } @{$alice->tx->res->json('/update_versions')}), 'update to 1.8 possible';
    ok $alice->tx->res->json('/members') > 0,                                     'members';

    $alice->patch_ok($extension => $alice_headers => 'json' =>
            {'target' => {'name' => 'citext'}, 'changes' => {'version' => '1.8', 'schema' => 'public', 'comment' => undef}},)
        ->status_is(200)
        ->json_is(
        '/sql' => [
            q{ALTER EXTENSION "citext" UPDATE TO '1.8'}, 'ALTER EXTENSION "citext" SET SCHEMA "public"',
            'COMMENT ON EXTENSION "citext" IS NULL',
        ],
        );
    $alice->get_ok("$extension?name=citext")
        ->json_is('/version'         => '1.8')
        ->json_is('/schema'          => 'public')
        ->json_is('/comment'         => undef)
        ->json_is('/update_versions' => []);
    $alice->get_ok("$db_url/extensions")->json_is('/0/label' => 'citext')->json_is('/0/metadata/version' => '1.8');

    $alice->post_ok($extension => $alice_headers => 'json' => {'values' => {'name' => 'citext'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42710', 'already installed');
    $alice->post_ok($extension => $alice_headers => 'json' => {'values' => {'name' => 'no_such_extension'}})
        ->status_is(422)
        ->json_has('/sqlstate');
    $alice->post_ok($extension => $alice_headers => 'json' => {'values' => {'name' => 'citext', 'version' => q{1.4'; DROP}}})
        ->status_is(422)
        ->json_has('/fields/version');
    $alice->patch_ok($extension => $alice_headers => 'json' => {'target' => {'name' => 'citext'}, 'changes' => {'name' => 'other'}})
        ->status_is(422)
        ->json_has('/fields/name');
    $alice->patch_ok($extension => $alice_headers => 'json' => {'target' => {'name' => 'citext'}, 'changes' => {}})->status_is(422);
};

subtest 'cascade and dependents' => sub {
    $alice->post_ok($extension => $alice_headers => 'json' => {'values' => {'name' => 'earthdistance'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42704', 'required extension cube missing');
    $alice->post_ok($extension => $alice_headers => 'json' => {'values' => {'name' => 'earthdistance', 'cascade' => \1}})
        ->status_is(200)
        ->json_is('/sql' => ['CREATE EXTENSION "earthdistance" CASCADE']);
    $alice->get_ok("$extension?name=cube")->json_is('/required_by' => ['earthdistance']);
    $alice->get_ok("$extension?name=earthdistance")->json_is('/requires' => ['cube']);
    $alice->delete_ok($extension => $alice_headers => 'json' => {'target' => {'name' => 'cube'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01');

    rows_of('CREATE TABLE person (email public.citext)');
    $alice->get_ok("$extension?name=citext")->json_like('/dependents/0' => qr/email.*person/x)->json_hasnt('/dependents/1');
    $alice->delete_ok($extension => $alice_headers => 'json' => {'target' => {'name' => 'citext'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01');
    $alice->delete_ok($extension => $alice_headers => 'json' => {'target' => {'name' => 'citext'}, 'cascade' => 1})
        ->status_is(200)
        ->json_is('/sql' => ['DROP EXTENSION "citext" CASCADE']);
    is rows_of(q{SELECT count(*) FROM information_schema.columns WHERE table_name = 'person'})->[0][0], 0, 'column dropped';
    $alice->delete_ok($extension => $alice_headers => 'json' => {'target' => {'name' => 'cube'}, 'cascade' => 1})->status_is(200);
    $alice->get_ok("$extension?name=earthdistance")->status_is(404);
};

subtest 'access' => sub {
    $alice->post_ok($extension => 'json' => {'values' => {'name' => 'citext'}})->status_is(403);
    $bob->post_ok($extension => $bob_headers => 'json' => {'values' => {'name' => 'citext'}})->status_is(404);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

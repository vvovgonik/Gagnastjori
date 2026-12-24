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
  CREATE TABLE item (id int PRIMARY KEY, name text, price numeric);
  INSERT INTO item VALUES (1, 'a', 10), (2, 'b', 20);
  SQL

sub rows_of ($sql) {
    return $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => $sql})->tx->res->json('/rows');
}
my $view    = "$db_url/ddl/view";
my $matview = "$db_url/ddl/matview";

subtest 'views' => sub {
    my %values = (
        'schema'           => 'public', 'name'         => 'cheap "items"', 'definition' => "SELECT id, name FROM item WHERE price < 15;\n",
        'security_barrier' => \1,       'check_option' => 'local',         'comment'    => q{it's cheap},
    );
    $alice->post_ok($view => $alice_headers => 'json' => {'values' => \%values, 'preview' => 1})->status_is(200)->json_is(
        '/sql/0' =>
qq{CREATE VIEW "public"."cheap ""items""" WITH (check_option = local, security_barrier = true) AS\nSELECT id, name FROM item WHERE price < 15},
    );
    $alice->post_ok($view => $alice_headers => 'json' => {'values' => \%values})->status_is(200);
    my $props = "$view?schema=public&name=" . url_escape('cheap "items"');
    $alice->get_ok($props)
        ->status_is(200)
        ->json_is('/security_barrier' => 1)
        ->json_is('/check_option'     => 'local')
        ->json_is('/comment'          => q{it's cheap})
        ->json_like('/definition' => qr/WHERE\ price\ <\ 15::numeric\z/x);

    for my $bad ('SELECT 1; DROP TABLE item', 'DELETE FROM item', '') {
        $alice->post_ok($view => $alice_headers => 'json' => {'values' => {%values, 'name' => 'bad', 'definition' => $bad}})
            ->status_is(422)
            ->json_has('/fields/definition');
    }

    # New definition keeps the options (CREATE OR REPLACE would reset them)
    my $target = {'schema' => 'public', 'name' => 'cheap "items"'};
    $alice->patch_ok($view => $alice_headers => 'json' =>
            {'target' => $target, 'changes' => {'definition' => 'SELECT id, name FROM item WHERE price < 25'}},)
        ->status_is(200)
        ->json_like('/sql/0' => qr/\ACREATE\ OR\ REPLACE\ VIEW\ /x)
        ->json_like('/sql/0' => qr/WITH\ \(check_option\ =\ local,\ security_barrier\ =\ true\)/x);
    $alice->get_ok($props)->json_is('/security_barrier' => 1)->json_is('/check_option' => 'local');
    is scalar @{rows_of('SELECT * FROM "cheap ""items"""')}, 2, 'new definition active';

    $alice->patch_ok($view => $alice_headers => 'json' => {'target' => $target, 'changes' => {'definition' => 'SELECT name FROM item'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42P16', 'columns cannot be dropped by CREATE OR REPLACE');
    $alice->patch_ok(
        $view => $alice_headers => 'json' => {'target' => $target, 'changes' => {'security_barrier' => \0, 'check_option' => undef}},)
        ->status_is(200)
        ->json_is('/sql' => [q{ALTER VIEW "public"."cheap ""items""" RESET (check_option, security_barrier)}]);
    $alice->patch_ok($view => $alice_headers => 'json' =>
            {'target' => $target, 'changes' => {'name' => 'cheap', 'schema' => 'other', 'comment' => undef}},)->status_is(200);
    $alice->get_ok("$view?schema=other&name=cheap")->status_is(200)->json_is('/security_barrier' => 0)->json_is('/comment' => undef);

    rows_of('CREATE VIEW other.cheaper AS SELECT * FROM other.cheap');
    $alice->get_ok("$view?schema=other&name=cheap")->json_is('/dependent_views' => ['other.cheaper']);
    $alice->delete_ok($view => $alice_headers => 'json' => {'target' => {'schema' => 'other', 'name' => 'cheap'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01');
    $alice->delete_ok($view => $alice_headers => 'json' => {'target' => {'schema' => 'other', 'name' => 'cheap'}, 'cascade' => 1})
        ->status_is(200);
    $alice->get_ok("$view?schema=public&name=item")->status_is(404, 'a table is no view');
};

subtest 'materialized views' => sub {
    $alice->post_ok(
        $matview => $alice_headers => 'json' => {
            'values' => {
                'schema'    => 'public', 'name'    => 'totals', 'definition' => 'SELECT name, sum(price) AS total FROM item GROUP BY name',
                'with_data' => \0,       'comment' => 'sums',
            },
        },
    )->status_is(200)->json_like('/sql/0' => qr/WITH\ NO\ DATA\z/x);
    my $props = "$matview?schema=public&name=totals";
    $alice->get_ok($props)->status_is(200)->json_is('/populated' => 0)->json_is('/has_unique_index' => 0)->json_is('/comment' => 'sums');

    my $target = {'schema' => 'public', 'name' => 'totals'};
    $alice->post_ok("$matview/action/refresh" => $alice_headers => 'json' => {'target' => $target, 'options' => {'concurrently' => \1}})
        ->status_is(422)
        ->json_is('/sqlstate' => '0A000', 'CONCURRENTLY needs a populated view with a unique index');
    $alice->post_ok("$matview/action/refresh" => $alice_headers => 'json' => {'target' => $target})->status_is(200);
    $alice->get_ok($props)->json_is('/populated' => 1);

    rows_of('CREATE UNIQUE INDEX totals_name ON public.totals (name); COMMENT ON INDEX public.totals_name IS $$by name$$');
    $alice->post_ok("$matview/action/refresh" => $alice_headers => 'json' => {'target' => $target, 'options' => {'concurrently' => \1}})
        ->status_is(200)
        ->json_is('/sql' => ['REFRESH MATERIALIZED VIEW CONCURRENTLY "public"."totals"']);

    # New definition: recreated with comment and index
    $alice->patch_ok($matview => $alice_headers => 'json' =>
            {'target' => $target, 'changes' => {'definition' => 'SELECT name, sum(price) * 2 AS total FROM item GROUP BY name'}},)
        ->status_is(200)
        ->json_is('/sql/0' => 'DROP MATERIALIZED VIEW "public"."totals"');
    is rows_of(q{SELECT total FROM public.totals WHERE name = 'a'})->[0][0], '20', 'new definition';
    $alice->get_ok($props)->json_is('/comment' => 'sums')->json_is('/has_unique_index' => 1);
    is rows_of(q{SELECT obj_description('public.totals_name'::regclass)})->[0][0], 'by name', 'index comment kept';

    rows_of('CREATE VIEW public.on_totals AS SELECT * FROM public.totals');
    $alice->patch_ok($matview => $alice_headers => 'json' => {'target' => $target, 'changes' => {'definition' => 'SELECT 1 AS x'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01', 'dependent view blocks recreating');
    is rows_of('SELECT count(*) FROM public.totals')->[0][0], 2, 'unchanged after rollback';

    $alice->patch_ok($matview => $alice_headers => 'json' => {'target' => $target, 'changes' => {'name' => 'sums', 'comment' => undef}})
        ->status_is(200);
    $alice->delete_ok($matview => $alice_headers => 'json' => {'target' => {'schema' => 'public', 'name' => 'sums'}, 'cascade' => 1})
        ->status_is(200);
    is rows_of(q{SELECT to_regclass('public.on_totals') IS NULL})->[0][0], 1, 'dependent view dropped';
    $alice->get_ok("$matview/options")->status_is(200)->json_has('/server_version_num')->json_has('/check_options');
    $alice->patch_ok($matview => $alice_headers => 'json' =>
            {'target' => {'schema' => 'public', 'name' => 'sums'}, 'changes' => {'definition' => 'SELECT 1'}},)
        ->status_is(404, 'new definition of a missing view');
};

subtest 'access' => sub {
    $alice->post_ok($view => 'json' => {'values' => {'schema' => 'public', 'name' => 'x', 'definition' => 'SELECT 1'}})->status_is(403);
    $bob->post_ok($view => $bob_headers => 'json' => {'values' => {'schema' => 'public', 'name' => 'x', 'definition' => 'SELECT 1'}})
        ->status_is(404);
    $alice->get_ok("$view/options")->status_is(200)->json_is('/check_options' => ['local', 'cascaded']);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

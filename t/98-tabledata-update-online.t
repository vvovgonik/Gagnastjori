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
  CREATE TABLE customer (id int PRIMARY KEY, email text UNIQUE);
  INSERT INTO customer VALUES (1, 'a@x.org'), (2, 'b@x.org');
  CREATE TABLE product (
    id int PRIMARY KEY,
    name text NOT NULL,
    price numeric(8,2) CHECK (price >= 0),
    active boolean,
    doc jsonb,
    tags text[],
    img bytea,
    owner int REFERENCES customer (id),
    gross numeric GENERATED ALWAYS AS (price * 1.19) STORED
  );
  INSERT INTO product (id, name, price, active) VALUES (1, 'eins', 1.00, true), (2, 'zwei', 2.00, false);
  CREATE TABLE line (order_id int, line_no int, qty int, PRIMARY KEY (line_no, order_id));
  INSERT INTO line VALUES (1, 1, 10), (1, 2, 20), (2, 1, 30);
  CREATE TABLE log (msg text);
  INSERT INTO log VALUES ('x');
  CREATE VIEW product_view AS SELECT * FROM product;
  CREATE SCHEMA "Odd";
  CREATE TABLE "Odd"."T ""1""" ("Key" int PRIMARY KEY, "Wert" text);
  INSERT INTO "Odd"."T ""1""" VALUES (7, 'sieben');
  SQL

sub patch_ok ($path, $body, $client = $alice, $headers = $alice_headers) {
    return $client->patch_ok("$db_url/tables/$path/data" => $headers => 'json' => $body);
}

sub value ($sql) {
    $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => $sql})->status_is(200);
    return $alice->tx->res->json('/rows/0/0');
}

subtest 'simple primary key' => sub {
    patch_ok('public/product', {'pk' => {'id' => 1}, 'changes' => {'name' => 'Eins neu', 'price' => '9.50'}})
        ->status_is(200)
        ->json_is('/row/0' => 1)
        ->json_is('/row/1' => 'Eins neu')
        ->json_is('/row/2' => '9.50')
        ->json_is('/row/8' => '11.3050', 'generated column recomputed and returned');
    is value('SELECT name FROM product WHERE id = 1'), 'Eins neu', 'stored';
    is value('SELECT name FROM product WHERE id = 2'), 'zwei',     'other row untouched';
};

subtest 'value types' => sub {
    patch_ok(
        'public/product', {
            'pk'      => {'id' => 2},
            'changes' => {
                'active' => \1,
                'doc'    => {'a' => [1, 2], 'ü' => 'ä'},
                'tags'   => ['x', 'y z'],
                'img'    => '\xcafe',
                'owner'  => 2,
                'price'  => undef,
            },
        },
        )
        ->status_is(200)
        ->json_is('/row/3' => 1,                         'boolean')
        ->json_is('/row/4' => '{"a": [1, 2], "ü": "ä"}', 'jsonb from object')
        ->json_is('/row/5' => ['x', 'y z'],              'array')
        ->json_is('/row/6' => '\xcafe',                  'bytea hex')
        ->json_is('/row/7' => 2)
        ->json_is('/row/2' => undef, 'NULL');
    patch_ok('public/product', {'pk' => {'id' => '2'}, 'changes' => {'active' => \0}})
        ->status_is(200)
        ->json_is('/row/3' => 0, 'false; key as string');
};

subtest 'constraint violations' => sub {
    patch_ok('public/product',  {'pk' => {'id' => 1}, 'changes' => {'name'  => undef}})->status_is(422)->json_is('/sqlstate' => '23502');
    patch_ok('public/product',  {'pk' => {'id' => 1}, 'changes' => {'price' => -1}})->status_is(422)->json_is('/sqlstate' => '23514');
    patch_ok('public/customer', {'pk' => {'id' => 2}, 'changes' => {'email' => 'a@x.org'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '23505')
        ->json_like('/detail' => qr/a\@x\.org/x);
    patch_ok('public/product', {'pk' => {'id' => 1}, 'changes' => {'owner' => 99}})->status_is(422)->json_is('/sqlstate' => '23503');
    patch_ok('public/product', {'pk' => {'id' => 1}, 'changes' => {'price' => 'teuer'}})->status_is(422)->json_is('/sqlstate' => '22P02');
    is value('SELECT price FROM product WHERE id = 1'), '9.50', 'nothing changed';
    is value('SELECT 1'),                               1,      'connection usable (transaction rolled back)';
};

subtest 'composite primary key' => sub {
    patch_ok('public/line', {'pk' => {'order_id' => 1, 'line_no' => 2}, 'changes' => {'qty' => 21}})
        ->status_is(200)
        ->json_is('/row' => [1, 2, 21]);
    is value('SELECT string_agg(qty::text, \',\' ORDER BY order_id, line_no) FROM line'), '10,21,30', 'only that row';

    patch_ok('public/line', {'pk' => {'order_id' => 1}, 'changes' => {'qty' => 0}})
        ->status_is(422)
        ->json_is('/error'  => 'Incomplete or invalid primary key')
        ->json_is('/detail' => 'Expected exactly: line_no, order_id');
    patch_ok('public/line', {'pk' => {'order_id' => 1, 'line_no' => 1, 'qty' => 10}, 'changes' => {'qty' => 0}})
        ->status_is(422, 'extra key column');
    patch_ok('public/line', {'pk' => {'order_id' => 1, 'line_no' => undef}, 'changes' => {'qty' => 0}})->status_is(422, 'NULL key value');
};

subtest 'changing the primary key' => sub {
    patch_ok('public/line', {'pk' => {'order_id' => 2, 'line_no' => 1}, 'changes' => {'line_no' => 5}})
        ->status_is(200)
        ->json_is('/row' => [2, 5, 30]);
    patch_ok('public/line', {'pk' => {'order_id' => 2, 'line_no' => 1}, 'changes' => {'qty' => 1}})
        ->status_is(409)
        ->json_is('/error' => 'Row not found');
};

subtest 'not editable' => sub {
    patch_ok('public/log', {'pk' => {'msg' => 'x'}, 'changes' => {'msg' => 'y'}})
        ->status_is(422)
        ->json_is('/error' => 'Table cannot be edited');
    patch_ok('public/product_view', {'pk' => {'id' => 1}, 'changes' => {'name' => 'v'}})
        ->status_is(422)
        ->json_is('/error' => 'Table cannot be edited');
    patch_ok('public/product', {'pk' => {'id' => 1}, 'changes' => {'gross' => 1}})
        ->status_is(422)
        ->json_is('/error' => 'Generated columns cannot be changed');
    patch_ok('public/product', {'pk' => {'id' => 1}, 'changes' => {'nope' => 1}})->status_is(422)->json_is('/error' => 'Unknown column');
    patch_ok('public/product', {'pk' => {'id' => 1}, 'changes' => {q{name" = 'x'; --} => 1}})
        ->status_is(422)
        ->json_is('/error' => 'Unknown column', 'injection attempt in column name');
    patch_ok('public/product', {'pk' => {q{id" OR 1=1 --} => 1}, 'changes' => {'name' => 'all'}})
        ->status_is(422, 'injection attempt in key column');
    is value(q{SELECT count(*) FROM product WHERE name = 'all' OR name = 'x'}), 0, 'nothing changed';
};

subtest 'special identifiers' => sub {
    my $path = url_escape('Odd') . '/' . url_escape('T "1"');
    patch_ok($path, {'pk' => {'Key' => 7}, 'changes' => {'Wert' => q{it's "quoted"}}})
        ->status_is(200)
        ->json_is('/row' => [7, q{it's "quoted"}]);
};

subtest 'request validation and access' => sub {
    patch_ok('public/product', {})->status_is(400);
    patch_ok('public/product', {'pk' => {'id' => 1}, 'changes' => {}})->status_is(400);
    patch_ok('public/product', {'pk' => [1], 'changes' => {'name' => 'x'}})->status_is(400);
    patch_ok('public/missing', {'pk' => {'id' => 1}, 'changes' => {'name' => 'x'}})->status_is(404);
    patch_ok('public/product', {'pk' => {'id' => 1}, 'changes' => {'name' => 'x'}}, $alice, {})->status_is(403, 'CSRF token required');
    patch_ok('public/product', {'pk' => {'id' => 1}, 'changes' => {'name' => 'x'}}, $bob,   $bob_headers)->status_is(404, 'foreign server');
    Test::Mojo->new($app)->patch_ok("$db_url/tables/public/product/data" => 'json' => {})->status_is(401);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

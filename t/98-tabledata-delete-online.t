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
  CREATE TABLE customer (id int PRIMARY KEY, name text);
  INSERT INTO customer SELECT g, 'c' || g FROM generate_series(1, 10) g;
  CREATE TABLE orders (id int PRIMARY KEY, customer_id int REFERENCES customer (id));
  INSERT INTO orders VALUES (1, 1);
  CREATE TABLE line (order_id int, line_no int, qty int, PRIMARY KEY (line_no, order_id));
  INSERT INTO line VALUES (1, 1, 10), (1, 2, 20), (2, 1, 30);
  CREATE TABLE log (msg text);
  INSERT INTO log VALUES ('x');
  CREATE VIEW customer_view AS SELECT * FROM customer;
  CREATE VIEW renamed AS SELECT name AS id, id AS name FROM customer;
  CREATE TABLE parent (id int PRIMARY KEY);
  CREATE TABLE child () INHERITS (parent);
  CREATE SCHEMA "Odd";
  CREATE TABLE "Odd"."T ""1""" ("Key" int PRIMARY KEY, "Wert" text);
  INSERT INTO "Odd"."T ""1""" VALUES (7, 'sieben'), (8, 'acht');
  SQL

sub delete_ok ($path, $body, $client = $alice, $headers = $alice_headers) {
    return $client->delete_ok("$db_url/tables/$path/data" => $headers => 'json' => $body);
}

sub count_rows ($table) {
    return $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => "SELECT count(*) FROM $table"})
        ->status_is(200)
        ->tx->res->json('/rows/0/0');
}

subtest 'delete rows' => sub {
    delete_ok('public/customer', {'pks' => [{'id' => 9}, {'id' => '10'}, {'id' => 9}]})->status_is(200)->json_is('/deleted' => 2);
    is count_rows('customer'), 8, 'two rows gone';

    delete_ok('public/customer', {'pks' => [{'id' => 8}, {'id' => 99}]})
        ->status_is(409)
        ->json_is('/error' => 'Row not found')
        ->json_like('/detail' => qr/1 of 2/);
    is count_rows('customer'), 8, 'nothing deleted when a row is missing';

    delete_ok('public/line', {'pks' => [{'order_id' => 1, 'line_no' => 2}, {'line_no' => 1, 'order_id' => 2}]})
        ->status_is(200)
        ->json_is('/deleted' => 2);
    is count_rows('line'), 1, 'composite keys';

    delete_ok(url_escape('Odd') . '/' . url_escape('T "1"'), {'pks' => [{'Key' => 7}]})->status_is(200)->json_is('/deleted' => 1);
};

subtest 'errors' => sub {
    delete_ok('public/customer', {'pks' => [{'id' => 1}]})->status_is(422)->json_is('/sqlstate' => '23503')->json_has('/detail');
    is count_rows('customer'), 8, 'foreign key violation rolls back';

    delete_ok('public/customer', {'pks' => [{'id' => 2, 'name' => 'c2'}]})
        ->status_is(422)
        ->json_is('/error' => 'Incomplete or invalid primary key');
    delete_ok('public/line',          {'pks' => [{'order_id' => 1}]})->status_is(422);
    delete_ok('public/customer',      {'pks' => [{'id'       => undef}]})->status_is(422);
    delete_ok('public/log',           {'pks' => [{'msg'      => 'x'}]})->status_is(422)->json_is('/error' => 'Table cannot be edited');
    delete_ok('public/customer_view', {'pks' => [{'id'       => 2}]})->status_is(422);
    delete_ok('public/missing',       {'pks' => [{'id'       => 2}]})->status_is(404);
    delete_ok('public/customer',      {})->status_is(400);
    delete_ok('public/customer',      {'pks' => []})->status_is(400);
    delete_ok('public/customer',      {'pks' => [1]})->status_is(400);
    delete_ok('public/customer',      {'pks' => [map { +{'id' => $_} } 1 .. 1001]})->status_is(422);
    delete_ok('public/customer',      {'pks' => [{'id' => 2}]}, $alice, {})->status_is(403, 'CSRF token required');
    delete_ok('public/customer',      {'pks' => [{'id' => 2}]}, $bob,   $bob_headers)->status_is(404, 'foreign server');
    is count_rows('customer'), 8, 'nothing deleted';
};

subtest 'editable query results' => sub {
    my sub edit_of ($sql) {
        return $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => $sql})->status_is(200)->tx->res->json('/edit');
    }

    my $edit = edit_of('SELECT * FROM customer ORDER BY id');
    is_deeply [@{$edit}{qw(schema table pk_columns)}],      ['public', 'customer', ['id']], 'plain table';
    is_deeply [map { $_->{'name'} } @{$edit->{'columns'}}], [qw(id name)],                  'table columns';

    ok edit_of('SELECT name, id FROM customer c WHERE id > 2 LIMIT 3'), 'subset, alias, filter, limit';
    ok edit_of('TABLE customer'),                                       'TABLE';
    ok edit_of(q{SELECT * FROM "Odd"."T ""1"""}),                       'quoted identifiers';
    ok edit_of("SELECT 1;\nSELECT * FROM line"),                        'last statement of a script';
    is edit_of('SELECT * FROM customer_view')->{'table'}, 'customer', 'simple view edits its table';
    ok edit_of('SELECT * FROM (SELECT * FROM customer LIMIT 2) customer'),         'flattened subquery';
    ok edit_of('WITH c AS (SELECT * FROM customer) SELECT * FROM c WHERE id > 1'), 'inlined CTE';

    for my $sql (
        'SELECT name FROM customer',
        'SELECT id, id FROM customer',
        'SELECT id AS name, name AS id FROM customer',
        'SELECT * FROM renamed',
        'SELECT id, upper(name) AS name FROM customer',
        'SELECT count(*) AS id FROM customer',
        'SELECT c.id, c.name FROM customer c JOIN orders o ON o.customer_id = c.id',
        'SELECT * FROM customer WHERE id IN (SELECT customer_id FROM orders)',
        'SELECT * FROM (SELECT name AS id, id AS name FROM customer LIMIT 2) customer',
        'WITH c AS MATERIALIZED (SELECT * FROM customer) SELECT * FROM c',
        'SELECT * FROM customer UNION ALL SELECT * FROM customer',
        'SELECT * FROM log',
        'SELECT id FROM customer FOR UPDATE',
        'SELECT * FROM parent',
        'VALUES (1)',
        )
    {
        is edit_of($sql), undef, "not editable: $sql";
    }
    $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => 'UPDATE customer SET name = name WHERE false'})
        ->status_is(200)
        ->json_is('/edit' => undef);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

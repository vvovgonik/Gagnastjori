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
my ($bob) = login('bob');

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
my $conn   = $alice->tx->res->json('/id');
my $db_url = "/api/connections/$conn/db/$testdb";

$alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => <<~'SQL'})->status_is(200);
  CREATE SCHEMA shop;
  CREATE TABLE shop.product (id int PRIMARY KEY, name text NOT NULL, price numeric(8,2), active boolean, img bytea, tags text[]);
  INSERT INTO shop.product SELECT g, 'Produkt ' || lpad(g::text, 3, '0'), g * 1.5, g % 2 = 0, CASE WHEN g = 1 THEN '\xcafe'::bytea END, ARRAY['t' || g] FROM generate_series(1, 250) g;
  UPDATE shop.product SET price = NULL WHERE id IN (5, 6);
  ANALYZE shop.product;
  CREATE TABLE shop.line (order_id int, line_no int, qty int, PRIMARY KEY (line_no, order_id));
  INSERT INTO shop.line SELECT o, l, o * l FROM generate_series(1, 3) o, generate_series(1, 2) l;
  CREATE TABLE shop.log (at timestamptz DEFAULT now(), msg text);
  INSERT INTO shop.log (msg) VALUES ('a'), ('b');
  CREATE VIEW shop.cheap AS SELECT id, name FROM shop.product WHERE price < 10;
  CREATE MATERIALIZED VIEW shop.stats AS SELECT count(*) AS n FROM shop.product;
  CREATE TABLE shop.events (id int, at date NOT NULL, PRIMARY KEY (id, at)) PARTITION BY RANGE (at);
  CREATE TABLE shop.events_2026 PARTITION OF shop.events FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');
  INSERT INTO shop.events SELECT g, '2026-01-01'::date + g FROM generate_series(1, 40) g;
  ANALYZE shop.events;
  CREATE SCHEMA "Odd Schema";
  CREATE TABLE "Odd Schema"."Täble ""x""; y" ("Col A" int PRIMARY KEY, "select" text);
  INSERT INTO "Odd Schema"."Täble ""x""; y" VALUES (1, 'eins'), (2, 'zwei');
  SQL

sub data_ok ($path, %query) {
    my $query_string = join '&', map { "$_=" . url_escape($query{$_}) } sort keys %query;
    return $alice->get_ok("$db_url/tables/$path/data" . ($query_string ? "?$query_string" : ''));
}

subtest 'first page with metadata' => sub {
    data_ok('shop/product')
        ->status_is(200)
        ->json_is('/row_count'         => 100, 'default limit')
        ->json_is('/offset'            => 0)
        ->json_is('/limit'             => 100)
        ->json_is('/total'             => 250)
        ->json_is('/total_is_estimate' => 1)
        ->json_is('/pk_columns'        => ['id'])
        ->json_is('/editable'          => 1)
        ->json_is('/relkind'           => 'r')
        ->json_is(
        '/columns/0' => {
            'name'        => 'id', 'type'        => 'int4', 'data_type'    => 'integer', 'position'       => 1,
            'nullable'    => 0,    'is_identity' => 0,      'is_generated' => 0,         'is_primary_key' => 1,
            'has_default' => 0,    'can_insert'  => 1,      'can_update'   => 1,
        },
        )
        ->json_is('/columns/2/data_type' => 'numeric(8,2)')
        ->json_is('/rows/0'    => [1, 'Produkt 001', '1.50', 0, '\xcafe', ['t1']], 'converted values')
        ->json_is('/rows/1/3'  => 1,                                               'boolean')
        ->json_is('/rows/99/0' => 100,                                             'ordered by primary key');
    is ref $alice->tx->res->json('/rows/1/3'), 'JSON::PP::Boolean', 'JSON boolean';
};

subtest 'pagination' => sub {
    data_ok('shop/product', 'limit' => 100, 'offset' => 200)
        ->status_is(200)
        ->json_is('/row_count' => 50)
        ->json_is('/rows/0/0'  => 201)
        ->json_is('/rows/49/0' => 250);
    data_ok('shop/product', 'offset' => 1000)->status_is(200)->json_is('/rows' => [])->json_is('/row_count' => 0);
    data_ok('shop/product', 'limit'  => 1000)->json_is('/row_count' => 250);
};

subtest 'sorting' => sub {
    data_ok('shop/product', 'sort_col' => 'name', 'sort_dir' => 'desc', 'limit' => 3)
        ->status_is(200)
        ->json_is('/sort_col' => 'name')
        ->json_is('/sort_dir' => 'desc')
        ->json_is('/rows/0/1' => 'Produkt 250');
    data_ok('shop/product', 'sort_col' => 'price', 'sort_dir' => 'ASC', 'limit' => 250)->status_is(200);
    my @prices = map { $_->[2] } @{$alice->tx->res->json('/rows')};
    is_deeply [@prices[-2, -1]], [undef, undef], 'NULLs last ascending (PostgreSQL default)';

    # Ties broken by primary key: pages over a non-unique column do not overlap
    my %seen;
    for my $offset (0, 10, 20) {
        data_ok('shop/product', 'sort_col' => 'active', 'limit' => 10, 'offset' => $offset);
        $seen{$_->[0]}++ for @{$alice->tx->res->json('/rows')};
    }
    is scalar(grep { $_ > 1 } values %seen), 0,  'no row on two pages';
    is scalar keys %seen,                    30, '30 distinct rows';
};

subtest 'parameter validation' => sub {
    my @bad = (
        ['limit'    => 0],
        ['limit'    => 1001],
        ['limit'    => 'x'],
        ['limit'    => '10;DROP TABLE x'],
        ['offset'   => -1],
        ['offset'   => '1.5'],
        ['sort_dir' => 'sideways'],
        ['sort_dir' => 'asc; DROP TABLE shop.product'],
        ['count'    => 'maybe'],
    );
    for my $case (@bad) {
        data_ok('shop/product', @{$case})->status_is(400, "@{$case}")->json_is('/error' => 'Invalid parameter');
    }
    for my $col ('nope', 'name; DROP TABLE shop.product', 'name" DESC, "id', '1', 'ID', '"id"') {
        data_ok('shop/product', 'sort_col' => $col)->status_is(400, "sort_col $col")->json_like('/detail' => qr/Unknown sort column/);
    }
    data_ok('shop/product', 'limit' => 1)->status_is(200)->json_is('/total' => 250, 'table still there');
};

subtest 'counts' => sub {
    data_ok('shop/log')->status_is(200)->json_is('/total' => undef, 'never analyzed: unknown')->json_is('/total_is_estimate' => 1);
    data_ok('shop/log', 'count' => 'exact')->status_is(200)->json_is('/total' => 2)->json_is('/total_is_estimate' => 0);
    data_ok('shop/events')->status_is(200)->json_is('/relkind' => 'p')->json_is('/total' => 40, 'partition estimate summed');
};

subtest 'relations without editing' => sub {
    data_ok('shop/log')->json_is('/pk_columns' => [])->json_is('/editable' => 0, 'no primary key');
    data_ok('shop/cheap')
        ->status_is(200)
        ->json_is('/relkind'   => 'v')
        ->json_is('/editable'  => 0)
        ->json_is('/row_count' => 4, 'price < 10 without NULL prices')
        ->json_is('/total'     => undef);
    data_ok('shop/stats')->status_is(200)->json_is('/relkind' => 'm')->json_is('/rows' => [[250]]);
    data_ok('shop/events')->json_is('/editable' => 1, 'partitioned table with PK is editable')->json_is('/pk_columns' => ['id', 'at']);
};

subtest 'composite primary key order' => sub {
    data_ok('shop/line')
        ->status_is(200)
        ->json_is('/pk_columns' => ['line_no', 'order_id'], 'index order, not column order')
        ->json_is('/rows/0'     => [1,         1, 1])
        ->json_is('/rows/1'     => [2,         1, 2], 'ordered by line_no, order_id');
};

subtest 'special identifiers' => sub {
    my $path = url_escape('Odd Schema') . '/' . url_escape('Täble "x"; y');
    $alice->get_ok("$db_url/tables/$path/data?sort_col=" . url_escape('select') . '&sort_dir=desc')
        ->status_is(200)
        ->json_is('/rows/0'         => [2, 'zwei'])
        ->json_is('/columns/0/name' => 'Col A')
        ->json_is('/table'          => 'Täble "x"; y');
    $alice->get_ok("$db_url/tables/$path/data?count=exact")->status_is(200)->json_is('/total' => 2);
};

subtest 'errors and access' => sub {
    data_ok('shop/missing')->status_is(404)->json_is('/error' => 'Relation not found');
    data_ok('nope/product')->status_is(404);
    $bob->get_ok("$db_url/tables/shop/product/data")->status_is(404)->json_is('/error' => 'Server not found');
    Test::Mojo->new($app)->get_ok("$db_url/tables/shop/product/data")->status_is(401);

};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

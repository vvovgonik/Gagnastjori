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

# Fixture database (needs CREATEDB)
my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb = "gagnastjori_test_$$";
$admin->db->query(qq{CREATE DATABASE "$testdb"});
my $fixture = Mojo::Pg->new($ENV{'TEST_ONLINE'})->dsn($admin->dsn =~ s/dbname=[^;]+/dbname=$testdb/rx);
$fixture->dsn('dbi:Pg:dbname=' . $testdb . ($url->host ? ';host=' . $url->host : '') . ($url->port ? ';port=' . $url->port : ''));
$fixture->username($admin->username)->password($admin->password);
$fixture->db->query($_) for split m/;\n/x, <<~'SQL';
  CREATE SCHEMA shop;
  COMMENT ON SCHEMA shop IS 'Webshop';
  CREATE SCHEMA "Mixed Case.Schema";
  CREATE TABLE shop.customer (id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY, email text NOT NULL UNIQUE, name varchar(100), created timestamptz DEFAULT now());
  COMMENT ON TABLE shop.customer IS 'Kunden';
  COMMENT ON COLUMN shop.customer.email IS 'Login';
  CREATE TABLE shop.orders (id bigint, customer_id integer REFERENCES shop.customer (id), amount numeric(10,2) CHECK (amount >= 0), total numeric GENERATED ALWAYS AS (amount * 1.19) STORED, PRIMARY KEY (id, customer_id));
  CREATE INDEX orders_amount_idx ON shop.orders (amount);
  INSERT INTO shop.customer (email) SELECT 'u' || g || '@example.org' FROM generate_series(1, 50) g;
  ANALYZE shop.customer;
  CREATE VIEW shop.customer_emails AS SELECT id, email FROM shop.customer;
  CREATE MATERIALIZED VIEW shop.customer_count AS SELECT count(*) AS n FROM shop.customer;
  CREATE TABLE shop.events (id bigint, at date NOT NULL) PARTITION BY RANGE (at);
  CREATE TABLE shop.events_2026 PARTITION OF shop.events FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');
  CREATE TABLE shop.events_2027 PARTITION OF shop.events FOR VALUES FROM ('2027-01-01') TO ('2028-01-01');
  CREATE TABLE "Mixed Case.Schema"."Strange; ""Table"" ä" ("Col With Space" int PRIMARY KEY)
  SQL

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
my $base   = "/api/connections/$conn";
my $db_url = "$base/db/$testdb";

sub by_label ($nodes) {
    return {map { $_->{'label'} => $_ } @{$nodes}};
}

subtest 'databases' => sub {
    $alice->get_ok("$base/databases")->status_is(200);
    my $nodes = by_label($alice->tx->res->json);
    my $node  = $nodes->{$testdb} or return fail 'test database listed';
    is $node->{'type'}, 'database', 'type';
    ok $node->{'has_children'}, 'has children';
    is $node->{'id'}, "conn/$conn/db/$testdb", 'id';
    ok $node->{'metadata'}{'size_bytes'} > 0,         'size';
    ok !grep({ m/^template[01]$/x; } keys %{$nodes}), 'templates excluded';

    $bob->get_ok("$base/databases")->status_is(404, 'foreign connection');
    Test::Mojo->new($app)->get_ok("$base/databases")->status_is(401, 'unauthenticated');
};

subtest 'schemas' => sub {
    $alice->get_ok("$db_url/schemas")->status_is(200);
    my $nodes    = $alice->tx->res->json;
    my %by_label = %{by_label($nodes)};
    ok $by_label{'public'} && $by_label{'shop'} && $by_label{'Mixed Case.Schema'}, 'user schemas';
    is $by_label{'shop'}{'metadata'}{'comment'}, 'Webshop', 'comment';
    ok !$by_label{'pg_toast'},                            'pg_toast excluded';
    ok !grep({ m/^pg_(toast_)?temp_/x; } keys %by_label), 'temp schemas excluded';
    ok $by_label{'pg_catalog'}{'metadata'}{'is_system'},  'pg_catalog flagged as system';
    ok !$by_label{'shop'}{'metadata'}{'is_system'},       'shop not system';
    is $nodes->[-1]{'metadata'}{'is_system'}, 1, 'system schemas last';
};

subtest 'relations' => sub {
    $alice->get_ok("$db_url/schemas/shop/relations")->status_is(200);
    my %by_label = %{by_label($alice->tx->res->json)};
    is $by_label{'customer'}{'type'},        'table',             'table';
    is $by_label{'customer_emails'}{'type'}, 'view',              'view';
    is $by_label{'customer_count'}{'type'},  'materialized_view', 'materialized view';
    is $by_label{'events'}{'type'},          'partitioned_table', 'partitioned table';
    ok !$by_label{'events_2026'}, 'partitions not listed in schema';
    is $by_label{'customer_id_seq'}{'type'},                       'sequence', 'identity sequence';
    is $by_label{'customer_id_seq'}{'has_children'},               0,          'sequence has no children';
    is $by_label{'customer_id_seq'}{'metadata'}{'estimated_rows'}, undef,      'no row estimate for sequences';
    is $by_label{'customer'}{'metadata'}{'estimated_rows'},        50,         'reltuples';
    ok $by_label{'customer'}{'metadata'}{'total_bytes'} > 0, 'total size';
    is $by_label{'customer'}{'metadata'}{'comment'},      'Kunden',   'comment';
    is $by_label{'customer'}{'metadata'}{'table'},        'customer', 'table name in metadata';
    is $by_label{'orders'}{'metadata'}{'estimated_rows'}, undef,      'never analyzed → null';

    $alice->get_ok("$db_url/schemas/nope/relations")->status_is(200)->json_is([]);
};

subtest 'partitions' => sub {
    $alice->get_ok("$db_url/tables/shop/events/partitions")->status_is(200);
    my $nodes = $alice->tx->res->json;
    is_deeply [map { $_->{'label'} } @{$nodes}], ['events_2026', 'events_2027'], 'partitions';
    like $nodes->[0]{'metadata'}{'partition_bound'}, qr/FOR\ VALUES\ FROM\ \('2026-01-01'\)/x, 'bound';
};

subtest 'columns' => sub {
    $alice->get_ok("$db_url/tables/shop/customer/columns")->status_is(200);
    my $nodes = $alice->tx->res->json;
    is_deeply [map { $_->{'label'} } @{$nodes}], [qw(id email name created)], 'ordered by position';
    my %by_label = %{by_label($nodes)};
    ok $by_label{'id'}{'metadata'}{'is_primary_key'}, 'pk';
    ok $by_label{'id'}{'metadata'}{'is_identity'},    'identity';
    ok !$by_label{'id'}{'metadata'}{'nullable'},      'not null';
    is $by_label{'name'}{'metadata'}{'data_type'}, 'character varying(100)', 'format_type';
    is $by_label{'email'}{'metadata'}{'comment'},  'Login',                  'column comment';
    like $by_label{'created'}{'metadata'}{'default_value'}, qr/now\(\)/x, 'default';
    is $by_label{'id'}{'id'}, "conn/$conn/db/$testdb/rel/shop/customer/column/id", 'id';

    $alice->get_ok("$db_url/tables/shop/orders/columns")->status_is(200);
    %by_label = %{by_label($alice->tx->res->json)};
    ok $by_label{'id'}{'metadata'}{'is_primary_key'} && $by_label{'customer_id'}{'metadata'}{'is_primary_key'}, 'composite pk';
    ok $by_label{'total'}{'metadata'}{'is_generated'},                                                          'generated column';

    $alice->get_ok("$db_url/tables/shop/customer_emails/columns")->status_is(200)->json_is('/0/label' => 'id', 'view');
    $alice->get_ok("$db_url/tables/shop/missing/columns")->status_is(404)->json_is('/error' => 'Relation not found');
};

subtest 'indexes' => sub {
    $alice->get_ok("$db_url/tables/shop/orders/indexes")->status_is(200);
    my $nodes = $alice->tx->res->json;
    is $nodes->[0]{'label'}, 'orders_pkey', 'primary key first';
    ok $nodes->[0]{'metadata'}{'is_primary'}, 'is_primary';
    my %by_label = %{by_label($nodes)};
    like $by_label{'orders_amount_idx'}{'metadata'}{'definition'}, qr/CREATE INDEX orders_amount_idx/, 'definition';
    is $by_label{'orders_amount_idx'}{'metadata'}{'method'}, 'btree', 'method';
};

subtest 'constraints' => sub {
    $alice->get_ok("$db_url/tables/shop/orders/constraints")->status_is(200);
    my $nodes = $alice->tx->res->json;
    is_deeply [grep { $_ ne 'not_null' } map { $_->{'metadata'}{'kind'} } @{$nodes}], [qw(primary_key foreign_key check)],
        'kinds ordered (not_null only on PostgreSQL 18+)';
    my ($foreign_key) = grep { $_->{'metadata'}{'kind'} eq 'foreign_key' } @{$nodes};
    is $foreign_key->{'metadata'}{'references_table'}, 'shop.customer', 'fk target';
    like $foreign_key->{'metadata'}{'definition'}, qr/REFERENCES\ shop\.customer\(id\)/x, 'definition';
};

subtest 'special characters in names' => sub {
    my $schema = url_escape('Mixed Case.Schema');
    my $table  = url_escape('Strange; "Table" ä');
    $alice->get_ok("$db_url/schemas/$schema/relations")->status_is(200)->json_is('/0/label' => 'Strange; "Table" ä');
    $alice->get_ok("$db_url/tables/$schema/$table/columns")->status_is(200)->json_is('/0/label'               => 'Col With Space');
    $alice->get_ok("$db_url/tables/$schema/$table/indexes")->status_is(200)->json_is('/0/metadata/is_primary' => 1);
    $alice->get_ok("$db_url/tables/shop/customer%22%3B%20DROP%20TABLE%20x%3B--/columns")->status_is(404, 'no injection');
};

subtest 'unknown database' => sub {
    $alice->get_ok("$base/db/gagnastjori_no_such_db/schemas")->status_is(400)->json_is('/error' => 'Could not connect to database server');
};

# Close our pools before dropping the fixture database
$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
undef $fixture;
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

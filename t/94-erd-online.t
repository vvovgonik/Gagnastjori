# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Mojo::JSON;
use Mojo::Pg;
use Mojo::URL;
use Test::Mojo;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url = Mojo::URL->new($ENV{'TEST_ONLINE'});

my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb = "gagnastjori_test_$$";
$admin->db->query(qq{CREATE DATABASE "$testdb"});
my $target = Mojo::Pg->new($ENV{'TEST_ONLINE'})->dsn($admin->dsn =~ s/dbname=[^;]+/dbname=$testdb/rx);
$target->db->query($_) for split m/;\n/x, <<~'SQL';
  CREATE SCHEMA shop;
  CREATE SCHEMA ref;
  CREATE TABLE ref.country (code char(2) PRIMARY KEY, name text NOT NULL);
  CREATE TABLE shop.customer (id serial PRIMARY KEY, name text NOT NULL, country char(2) REFERENCES ref.country, manager int REFERENCES shop.customer);
  CREATE TABLE shop.orders (id bigserial PRIMARY KEY, customer int NOT NULL REFERENCES shop.customer ON DELETE CASCADE, created date DEFAULT current_date);
  CREATE TABLE shop.item (order_id bigint, pos int, sku text, PRIMARY KEY (order_id, pos), FOREIGN KEY (order_id) REFERENCES shop.orders);
  CREATE TABLE shop.profile (customer int PRIMARY KEY REFERENCES shop.customer, bio text);
  CREATE TABLE shop.note (order_id bigint, pos int, txt text, FOREIGN KEY (order_id, pos) REFERENCES shop.item ON UPDATE SET NULL);
  CREATE TABLE shop.tag (id serial PRIMARY KEY, name text NOT NULL);
  CREATE TABLE shop.customer_tag (customer int REFERENCES shop.customer, tag int REFERENCES shop.tag, PRIMARY KEY (customer, tag));
  CREATE TABLE shop.events (id int, at date) PARTITION BY RANGE (at);
  CREATE TABLE shop.events_2026 PARTITION OF shop.events FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');
  CREATE VIEW shop.v AS SELECT 1 AS x;
  COMMENT ON TABLE shop.orders IS 'Bestellungen';
  COMMENT ON COLUMN shop.orders.created IS 'Datum';
  CREATE SCHEMA many;
  DO $$ BEGIN FOR i IN 1..301 LOOP EXECUTE format('CREATE TABLE many.t%s ()', i); END LOOP; END $$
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
my $erd    = "$db_url/erd";

sub tables ($client) {
    return {map { ("$_->{'schema'}.$_->{'name'}" => $_) } @{$client->tx->res->json('/tables')}};
}

sub fks ($client) {
    return {map { ($_->{'name'} => $_) } @{$client->tx->res->json('/foreign_keys')}};
}

subtest 'schema' => sub {
    $alice->get_ok("$erd?schema=shop")->status_is(200)->json_is('/truncated' => 0)->json_is('/max_tables' => 300);
    my $tables = tables($alice);
    is_deeply [sort keys %{$tables}],
        [qw(ref.country shop.customer shop.customer_tag shop.events shop.item shop.note shop.orders shop.profile shop.tag)],
        'tables of the schema plus referenced ones; no partitions or views';
    is $tables->{'ref.country'}{'external'}, 1,                   'referenced table of another schema';
    is $tables->{'shop.orders'}{'external'}, 0,                   'own table';
    is $tables->{'shop.events'}{'kind'},     'partitioned_table', 'partitioned table';
    is $tables->{'shop.orders'}{'comment'},  'Bestellungen',      'table comment';
    is_deeply $tables->{'shop.orders'}{'columns'}[2],
        {
        'name'        => 'created', 'type'   => 'date', 'not_null'    => 0, 'default' => 'CURRENT_DATE', 'comment' => 'Datum',
        'primary_key' => 0,         'unique' => 0,      'foreign_key' => 0,
        },
        'column details';
    is_deeply [map { [$_->{'name'}, $_->{'primary_key'}, $_->{'foreign_key'}] } @{$tables->{'shop.item'}{'columns'}}],
        [['order_id', 1, 1], ['pos', 1, 0], ['sku', 0, 0]], 'composite primary key, key column that is also a foreign key';

    my $fks = fks($alice);
    is scalar(keys %{$fks}), 8, 'foreign keys';
    is_deeply $fks->{'note_order_id_pos_fkey'},
        {
        'name'          => 'note_order_id_pos_fkey', 'schema' => 'shop', 'table' => 'note', 'columns' => [qw(order_id pos)],
        'target_schema' => 'shop',     'target_table' => 'item',      'target_columns' => [qw(order_id pos)],
        'on_update'     => 'SET NULL', 'on_delete'    => 'NO ACTION', 'one_to_one'     => 0, 'optional' => 1,
        'many_to_many'  => 0,
        },
        'composite foreign key';
    is $fks->{'customer_country_fkey'}{'target_schema'}, 'ref',      'across schemas';
    is $fks->{'customer_manager_fkey'}{'target_table'},  'customer', 'self reference';
    is $fks->{'profile_customer_fkey'}{'one_to_one'},    1,          'unique key column: 1:1';
    is $fks->{'orders_customer_fkey'}{'optional'},       0,          'NOT NULL: required';
    is $fks->{'orders_customer_fkey'}{'on_delete'},      'CASCADE',  'ON DELETE';

    is $tables->{'shop.customer_tag'}{'junction'}, 1, 'primary key of two foreign keys: junction table';
    is $tables->{'shop.item'}{'junction'},         0, 'primary key with one foreign key: no junction table';
    is $tables->{'shop.profile'}{'junction'},      0, 'primary key that is one foreign key: no junction table';
    is_deeply [map { $fks->{$_}{'many_to_many'} } qw(customer_tag_customer_fkey customer_tag_tag_fkey orders_customer_fkey)],
        [1, 1, 0], 'the keys of the junction table are n:m';
};

subtest 'around a table' => sub {
    $alice->get_ok("$erd?schema=shop&table=item")->status_is(200);
    is_deeply [sort keys %{tables($alice)}], [qw(shop.item shop.note shop.orders)],           'the table and its neighbours';
    is_deeply [sort keys %{fks($alice)}],    [qw(item_order_id_fkey note_order_id_pos_fkey)], 'keys between them';
    $alice->get_ok("$erd?schema=shop&table=missing")->status_is(404);
    $alice->get_ok("$erd?table=item")->status_is(422)->json_has('/fields/schema');
};

subtest 'database and limit' => sub {
    $alice->get_ok($erd)->status_is(200)->json_is('/truncated' => 1);
    is scalar @{$alice->tx->res->json('/tables')}, 300, 'at most 300 tables (plus referenced ones)';
    $alice->get_ok("$erd?schema=many")->status_is(200)->json_is('/truncated' => 1);
    $alice->get_ok("$erd?schema=ref")->status_is(200)->json_is('/foreign_keys' => [])->json_is('/tables/0/name' => 'country');
    $alice->get_ok("$erd?schema=" . ('x' x 64))->status_is(422);
};

subtest 'layout' => sub {
    my $scope = 'schema:shop';
    $alice->get_ok("$erd/layout?scope=$scope")->status_is(200)->json_is('/positions' => undef)->json_is('/details' => 1);
    my @positions = (
        {'schema' => 'shop', 'name' => 'orders',  'x' => 10.26, 'y' => -20},
        {'schema' => 'ref',  'name' => 'country', 'x' => 300,   'y' =>  0},
    );
    $alice->put_ok("$erd/layout" => $alice_headers => 'json' => {'scope' => $scope, 'positions' => \@positions})
        ->status_is(200)
        ->json_is('/saved' => 2);
    $alice->get_ok("$erd/layout?scope=$scope")
        ->json_is('/positions/0'      => {'schema' => 'shop', 'name' => 'orders', 'x' => 10.3, 'y' => -20})
        ->json_is('/positions/1/name' => 'country');
    $alice->put_ok("$erd/layout" => $alice_headers => 'json' => {'scope' => $scope, 'positions' => [$positions[1]]})->status_is(200);
    $alice->get_ok("$erd/layout?scope=$scope")->json_is('/positions' => [$positions[1]], 'replaced');
    $alice->get_ok("$erd/layout?scope=database")->json_is('/positions' => undef, 'per scope');

    # Column details: for the diagram, per table only where they differ
    $alice->put_ok(
        "$erd/layout" => $alice_headers => 'json' => {
            'scope'     => $scope,
            'details'   => \0,
            'positions' => [
                +{%{$positions[0]}, 'details' => \1}, +{%{$positions[1]}, 'details' => \0},
            ],
        },
    )->status_is(200);
    $alice->get_ok("$erd/layout?scope=$scope")
        ->json_is('/details'             => 0)
        ->json_is('/positions/0/details' => 1)
        ->json_hasnt('/positions/1/details');
    $alice->put_ok("$erd/layout" => $alice_headers => 'json' => {'scope' => $scope, 'positions' => [+{%{$positions[1]}, 'details' => \0}]})
        ->status_is(200);
    $alice->get_ok("$erd/layout?scope=$scope")->json_is('/details' => 1)->json_is('/positions/0/details' => 0);
    $alice->put_ok("$erd/layout" => $alice_headers => 'json' => {'scope' => $scope, 'details' => 'yes', 'positions' => []})
        ->status_is(422)
        ->json_has('/fields/details');
    $alice->put_ok(
        "$erd/layout" => $alice_headers => 'json' => {'scope' => $scope, 'positions' => [+{%{$positions[1]}, 'details' => 'no'}]},)
        ->status_is(422)
        ->json_has('/fields/positions.0');
    $alice->put_ok("$erd/layout" => $alice_headers => 'json' => {'scope' => $scope, 'positions' => [$positions[1]]})->status_is(200);

    $alice->put_ok("$erd/layout" => $alice_headers => 'json' => {'scope' => 'nonsense', 'positions' => []})
        ->status_is(422)
        ->json_has('/fields/scope');
    $alice->put_ok("$erd/layout" => $alice_headers => 'json' =>
            {'scope' => $scope, 'positions' => [{'schema' => 'a', 'name' => 'b', 'x' => 'x', 'y' => 1}]},)
        ->status_is(422)
        ->json_has('/fields/positions.0');
    $alice->put_ok("$erd/layout" => $alice_headers => 'json' =>
            {'scope' => $scope, 'positions' => [({'schema' => 'a', 'name' => 'b', 'x' => 1, 'y' => 1}) x 1001]},)
        ->status_is(422)
        ->json_has('/fields/positions');
    $alice->put_ok("$erd/layout" => 'json' => {'scope' => $scope, 'positions' => []})->status_is(403, 'CSRF token required');

    $bob->get_ok("$erd/layout?scope=$scope")->status_is(404, 'foreign server');
    $bob->put_ok("$erd/layout" => $bob_headers => 'json' => {'scope' => $scope, 'positions' => []})->status_is(404);

    $alice->delete_ok("$erd/layout?scope=$scope" => $alice_headers)->status_is(200)->json_is('/removed' => 1);
    $alice->get_ok("$erd/layout?scope=$scope")->json_is('/positions' => undef, 'back to the automatic layout');
};

subtest 'DDL script' => sub {

    # More kinds of columns and keys than the diagram needs
    $target->db->query($_) for split m/;\n/x, <<~'SQL';
      ALTER TABLE shop.customer ADD CONSTRAINT customer_name_key UNIQUE (name);
      CREATE TABLE shop.extra (id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, code text UNIQUE COLLATE "C",
        net numeric(10,2) CHECK (net >= 0), gross numeric(10,2) GENERATED ALWAYS AS (net * 2) STORED, sku text REFERENCES shop.customer (name))
      SQL
    $target->db->query('CREATE INDEX extra_net_idx ON shop.extra (net DESC)');
    $target->db->query(q{COMMENT ON COLUMN shop.extra.code IS 'it''s the code'});

    $alice->get_ok("$erd/script?schema=shop")->status_is(200)->json_is('/truncated' => 0)->json_is('/tables' => 9);
    my $sql   = $alice->tx->res->json('/sql');
    my %lines = map { $_ => 1 } split m/\n/x, $sql;
    my $has   = sub ($text) {
        return scalar grep { index($_, $text) >= 0 } keys %lines;
    };
    ok $lines{'CREATE SCHEMA IF NOT EXISTS "shop";'},                                           'schema';
    ok $lines{'    "id" serial,'},                                                              'serial column';
    ok $has->('"id" bigint GENERATED BY DEFAULT AS IDENTITY'),                                  'identity column';
    ok $has->('"gross" numeric(10,2) GENERATED ALWAYS AS ((net * '),                            'generated column';
    ok $has->('"code" text COLLATE "C"'),                                                       'collation';
    ok $lines{') PARTITION BY RANGE (at);'},                                                    'partition key';
    ok $has->('CREATE INDEX extra_net_idx '),                                                   'index';
    ok $lines{q{COMMENT ON COLUMN "shop"."extra"."code" IS 'it''s the code';}},                 'comment';
    ok $has->('ALTER TABLE "shop"."note" ADD CONSTRAINT "note_order_id_pos_fkey" FOREIGN KEY'), 'foreign keys at the end';
    unlike $sql, qr/many\./x, 'only the scope';

    # Round trip: the script recreates the schema as it was
    $alice->get_ok("$erd?schema=shop")->status_is(200);
    my $before = $alice->tx->res->json;
    $target->db->query('DROP SCHEMA shop CASCADE');
    my $handle = $target->db;
    $handle->query('BEGIN');
    $handle->dbh->do($sql);
    $handle->query('COMMIT');
    $app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
    $alice->get_ok("$erd?schema=shop")->status_is(200);
    is_deeply $alice->tx->res->json, $before, 'same diagram after running the script';

    $alice->get_ok("$erd/script?schema=shop&table=item")->status_is(200)->json_is('/tables' => 3);

    # Selected tables and options
    my $selected = Mojo::JSON::encode_json([['shop', 'orders'], ['shop', 'item'], ['shop', 'missing']]);
    $alice->get_ok("$erd/script" => 'form' => {'schema' => 'shop', 'tables' => $selected, 'drop' => 1, 'comments' => 0, 'indexes' => 0})
        ->status_is(200)
        ->json_is('/tables' => 2);
    my $part       = $alice->tx->res->json('/sql');
    my @part_lines = split m/\n/x, $part;
    my $starts     = sub ($text) {
        return scalar grep { index($_, $text) == 0 } @part_lines;
    };
    ok $starts->('DROP TABLE IF EXISTS "shop"."item", "shop"."orders" CASCADE;'),         'drop first';
    ok $starts->('ALTER TABLE "shop"."item" ADD CONSTRAINT "item_order_id_fkey"'),        'foreign key inside the selection';
    ok $starts->('-- ALTER TABLE "shop"."orders" ADD CONSTRAINT "orders_customer_fkey"'), 'outside: as comment';
    unlike $part, qr/COMMENT\ ON/x,            'without comments';
    unlike $part, qr/"shop"\."customer"\ \(/x, 'only the selection';
    $alice->get_ok("$erd/script" => 'form' => {'schema' => 'shop', 'tables' => '[["shop","missing"]]'})->status_is(404);
    $alice->get_ok("$erd/script" => 'form' => {'schema' => 'shop', 'tables' => '[["shop"]]'})->status_is(422)->json_has('/fields/tables');
    $alice->get_ok("$erd/script" => 'form' => {'schema' => 'shop', 'tables' => 'shop.orders'})->status_is(422)->json_has('/fields/tables');
    $alice->get_ok("$erd/script" => 'form' => {'schema' => 'shop', 'drop'   => 'yes'})->status_is(422)->json_has('/fields/drop');
    $alice->get_ok("$erd/script?schema=shop&table=missing")->status_is(404);
    $bob->get_ok("$erd/script?schema=shop")->status_is(404, 'foreign server');
};

subtest 'access' => sub {
    $bob->get_ok("$erd?schema=shop")->status_is(404, 'foreign server');
    Test::Mojo->new($app)->get_ok("$erd?schema=shop")->status_is(401);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
undef $target;
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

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
  CREATE TABLE customer (id int PRIMARY KEY, email text);
  CREATE TABLE orders (id int PRIMARY KEY, customer_id int, price text, note text);
  INSERT INTO customer VALUES (1, 'a@x.org'), (2, 'b@x.org');
  INSERT INTO orders VALUES (1, 1, '10', 'n'), (2, 99, '20', 'm');
  SQL

sub rows_of ($sql) {
    return $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => $sql})->tx->res->json('/rows');
}
my %orders = ('schema' => 'public', 'table' => 'orders');

subtest 'columns' => sub {
    $alice->post_ok(
        "$db_url/ddl/column" => $alice_headers => 'json' => {
            'values' =>
                {%orders, 'name' => 'Created At', 'type' => 'timestamptz', 'not_null' => \1, 'default' => 'now()', 'comment' => 'when'},
        },
        )
        ->status_is(200)
        ->json_is('/sql/0' => 'ALTER TABLE "public"."orders" ADD COLUMN "Created At" timestamp with time zone NOT NULL DEFAULT (now())');
    $alice->get_ok("$db_url/ddl/column?schema=public&table=orders&name=" . url_escape('Created At'))
        ->status_is(200)
        ->json_is('/type'     => 'timestamp with time zone')
        ->json_is('/not_null' => 1)
        ->json_is('/default'  => 'now()')
        ->json_is('/comment'  => 'when');

    $alice->post_ok("$db_url/ddl/column" => $alice_headers => 'json' => {'values' => {%orders, 'name' => 'x', 'type' => 'nope'}})
        ->status_is(422)
        ->json_is('/fields/type' => 'is not a known type');

    # Type change with USING, failing conversion leaves everything unchanged
    my %price = (%orders, 'name' => 'price');
    $alice->patch_ok("$db_url/ddl/column" => $alice_headers => 'json' =>
            {'target' => \%price, 'changes' => {'type' => 'numeric(8,2)', 'using' => 'price::numeric', 'comment' => 'EUR'}},)
        ->status_is(200);
    $alice->get_ok("$db_url/ddl/column?schema=public&table=orders&name=price")
        ->json_is('/type'    => 'numeric(8,2)')
        ->json_is('/comment' => 'EUR');
    $alice->patch_ok("$db_url/ddl/column" => $alice_headers => 'json' =>
            {'target' => {%orders, 'name' => 'note'}, 'changes' => {'comment' => 'kept?', 'type' => 'integer'}},)
        ->status_is(422)
        ->json_is('/sqlstate' => '42804')
        ->json_has('/hint');
    $alice->get_ok("$db_url/ddl/column?schema=public&table=orders&name=note")->json_is('/comment' => undef, 'rolled back');

    $alice->patch_ok("$db_url/ddl/column" => $alice_headers => 'json' =>
            {'target' => {%orders, 'name' => 'note'}, 'changes' => {'not_null' => \1, 'default' => q{'-'}, 'name' => 'remark'}},)
        ->status_is(200);
    $alice->get_ok("$db_url/ddl/column?schema=public&table=orders&name=remark")
        ->json_is('/not_null' => 1)
        ->json_is(q{/default} => q{'-'::text});
    $alice->delete_ok("$db_url/ddl/column" => $alice_headers => 'json' => {'target' => {%orders, 'name' => 'remark'}})->status_is(200);
    $alice->get_ok("$db_url/ddl/column?schema=public&table=orders&name=remark")->status_is(404);
};

subtest 'constraints' => sub {
    my %foreign_key = (
        'values' => {
            %orders, 'name' => 'orders_customer_fk', 'type' => 'foreign_key', 'columns' => ['customer_id'], 'ref_table' => 'customer',
            'on_delete' => 'cascade',
        },
    );
    $alice->post_ok("$db_url/ddl/constraint" => $alice_headers => 'json' => \%foreign_key)
        ->status_is(422)
        ->json_is('/sqlstate' => '23503', 'existing row violates');
    $foreign_key{'values'}{'not_valid'} = \1;
    $alice->post_ok("$db_url/ddl/constraint" => $alice_headers => 'json' => \%foreign_key)->status_is(200);
    my %target = (%orders, 'name' => 'orders_customer_fk');
    $alice->get_ok("$db_url/ddl/constraint?schema=public&table=orders&name=nope")
        ->status_is(404)
        ->json_is('/error' => 'Constraint not found');
    $alice->get_ok("$db_url/ddl/constraint/options")->status_is(200)->json_has('/types/0');
    $alice->get_ok("$db_url/ddl/constraint?schema=public&table=orders&name=orders_customer_fk")
        ->status_is(200)
        ->json_is('/type'             => 'foreign_key')
        ->json_is('/validated'        => 0)
        ->json_is('/references_table' => 'customer');
    $alice->post_ok("$db_url/ddl/constraint/action/validate" => $alice_headers => 'json' => {'target' => \%target})
        ->status_is(422)
        ->json_is('/sqlstate' => '23503');
    rows_of('DELETE FROM orders WHERE customer_id = 99');
    $alice->post_ok("$db_url/ddl/constraint/action/validate" => $alice_headers => 'json' => {'target' => \%target})->status_is(200);
    $alice->get_ok("$db_url/ddl/constraint?schema=public&table=orders&name=orders_customer_fk")->json_is('/validated' => 1);

    $alice->post_ok("$db_url/ddl/constraint" => $alice_headers => 'json' =>
            {'values' => {%orders, 'name' => 'price_positive', 'type' => 'check', 'expression' => 'price > 0', 'comment' => 'no gifts'}},)
        ->status_is(200);
    $alice->post_ok(
        "$db_url/ddl/constraint" => $alice_headers => 'json' => {
            'values' => {
                'schema'     => 'public', 'table' => 'customer', 'name' => 'email_unique', 'type' => 'unique', 'columns' => ['email'],
                'deferrable' => \1,
            },
        },
    )->status_is(200);
    $alice->patch_ok("$db_url/ddl/constraint" => $alice_headers => 'json' =>
            {'target' => {%orders, 'name' => 'price_positive'}, 'changes' => {'name' => 'price_ok', 'comment' => undef}},)->status_is(200);
    $alice->get_ok("$db_url/ddl/constraint?schema=public&table=orders&name=price_ok")
        ->json_is('/definition' => 'CHECK (price > 0::numeric)')
        ->json_is('/comment'    => undef);
    $alice->delete_ok("$db_url/ddl/constraint" => $alice_headers => 'json' =>
            {'target' => {'schema' => 'public', 'table' => 'customer', 'name' => 'customer_pkey'}},)
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01', 'referenced by the foreign key');
    $alice->delete_ok("$db_url/ddl/constraint" => $alice_headers => 'json' => {'target' => \%target})->status_is(200);
};

subtest 'indexes' => sub {
    $alice->post_ok(
        "$db_url/ddl/index" => $alice_headers => 'json' => {
            'values' => {
                %orders, 'name' => 'orders_price',
                'keys'    => [{'column' => 'price', 'order' => 'desc'}, {'expression' => 'customer_id * 2'}], 'where' => 'price > 100',
                'comment' => 'expensive',
            },
        },
    )->status_is(200);
    $alice->get_ok("$db_url/ddl/index?schema=public&name=orders_price")
        ->status_is(200)
        ->json_is('/table' => 'orders')
        ->json_like('/definition' => qr/\(price\ DESC,\ \(\(customer_id\ \*\ 2\)\)/x)
        ->json_like('/definition' => qr/WHERE\ \(price\ >\ /x)
        ->json_is('/comment'    => 'expensive')
        ->json_is('/constraint' => undef);

    $alice->post_ok(
        "$db_url/ddl/index" => $alice_headers => 'json' => {
            'values' => {
                'schema' => 'public', 'table'        => 'customer', 'name' => 'customer_email_c', 'keys' => [{'column' => 'email'}],
                'unique' => \1,       'concurrently' => \1,
            },
        },
        )
        ->status_is(200)
        ->json_is('/sql' => ['CREATE UNIQUE INDEX CONCURRENTLY "customer_email_c" ON "public"."customer" USING btree ("email")']);
    $alice->post_ok(
        "$db_url/ddl/index" => $alice_headers => 'json' => {
            'values' => {
                'schema'       => 'public', 'table'   => 'customer', 'name' => 'customer_email_c2', 'keys' => [{'column' => 'email'}],
                'concurrently' => \1,       'comment' => 'c',
            },
        },
    )->status_is(200, 'CONCURRENTLY plus comment runs without transaction');

    $alice->patch_ok("$db_url/ddl/index" => $alice_headers => 'json' =>
            {'target' => {'schema' => 'public', 'name' => 'orders_price'}, 'changes' => {'name' => 'orders_price_desc'}},)->status_is(200);
    $alice->post_ok("$db_url/ddl/index/action/reindex" => $alice_headers => 'json' =>
            {'target' => {'schema' => 'public', 'name' => 'orders_price_desc'}, 'options' => {'concurrently' => \1}},)
        ->status_is(200)
        ->json_is('/sql' => ['REINDEX INDEX CONCURRENTLY "public"."orders_price_desc"']);
    $alice->get_ok("$db_url/ddl/index?schema=public&name=customer_pkey")
        ->json_is('/constraint' => 'customer_pkey')
        ->json_is('/is_primary' => 1);
    $alice->delete_ok("$db_url/ddl/index" => $alice_headers => 'json' => {'target' => {'schema' => 'public', 'name' => 'customer_pkey'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01', 'index of a constraint');
    $alice->delete_ok("$db_url/ddl/index" => $alice_headers => 'json' =>
            {'target' => {'schema' => 'public', 'name' => 'customer_email_c'}, 'concurrently' => 1},)
        ->status_is(200)
        ->json_is('/sql' => ['DROP INDEX CONCURRENTLY "public"."customer_email_c"']);
    $alice->delete_ok("$db_url/ddl/index" => $alice_headers => 'json' =>
            {'target' => {'schema' => 'public', 'name' => 'customer_pkey'}, 'concurrently' => 1, 'cascade' => 1},)
        ->status_is(422)
        ->json_has('/fields/concurrently');
    $alice->get_ok("$db_url/ddl/index/options")->status_is(200)->json_is('/methods/0' => 'btree');
};

subtest 'access' => sub {
    $alice->post_ok("$db_url/ddl/column" => 'json' => {'values' => {%orders, 'name' => 'y', 'type' => 'int'}})->status_is(403);
    $bob->post_ok("$db_url/ddl/index" => $bob_headers => 'json' => {'values' => {%orders, 'keys' => [{'column' => 'id'}]}})->status_is(404);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

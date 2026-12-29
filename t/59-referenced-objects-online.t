# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# Objects a DDL statement refers to besides its target, as far as only the
# server knows them: the tables the foreign keys of a copied table refer to and
# the table of an index (#9). And no way around the check of a foreign key:
# a default cannot add one (#18).

use v5.40;
use utf8;

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;
use Mojo::URL;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url    = Mojo::URL->new($ENV{'TEST_ONLINE'});
my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb = "gagnastjori_test_$$";
my $role   = "gagnastjori_test_role_$$";
$admin->db->query(qq{CREATE ROLE "$role" LOGIN PASSWORD 'pw'});
$admin->db->query(qq{CREATE DATABASE "$testdb" OWNER "$role"});

# The PostgreSQL role owns everything: only the application's rules stop it
my $fixture = Mojo::Pg->new($ENV{'TEST_ONLINE'});
$fixture->dsn($fixture->dsn =~ s/dbname=[^;]+/dbname=$testdb/rx)->username($role)->password('pw');
$fixture->db->query($_) for split m/;\n/x, <<~'SQL';
  CREATE SCHEMA sales;
  CREATE SCHEMA hr;
  CREATE TABLE hr.secret (id integer PRIMARY KEY);
  INSERT INTO hr.secret VALUES (7);
  CREATE TABLE sales.customer (id integer PRIMARY KEY);
  CREATE TABLE sales.price (id integer PRIMARY KEY);
  CREATE TABLE sales.orders (id integer PRIMARY KEY, up integer REFERENCES sales.orders, customer integer REFERENCES sales.customer);
  INSERT INTO sales.orders VALUES (1);
  CREATE TABLE sales.to_hidden (id integer REFERENCES hr.secret);
  CREATE TABLE sales.to_unreadable (id integer REFERENCES sales.price);
  CREATE TABLE sales.secret_pay (id integer);
  CREATE INDEX pay_idx ON sales.secret_pay (id);
  CREATE TABLE sales.kept (id integer);
  CREATE INDEX kept_idx ON sales.kept (id);
  CREATE INDEX orders_idx ON sales.orders (customer)
  SQL

my $app = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
        'connections' => {'allow_pgpass' => 0},
    },
)->app;
my $server = $app->add_server(
    {'name'     => 'local', 'host'     => $url->host || 'localhost', 'port' => $url->port || 5432, 'maintenance_db' => $testdb},
    {'username' => $role,   'password' => 'pw'},
);

# carol: works in schema sales, but does not see schema hr and sales.secret_*,
# may not read sales.price and not change sales.kept
my $group = $app->groups->add('Sales');
$app->servers->assign($server, $group, $app->server_credentials->default_of($server)->{'id'});
$app->groups->add_member($group, $app->users->add('carol', $app->passwords->hash('carol-password-123')));
my %sales = ('server_id' => $server, 'dbname' => $testdb, 'schema' => 'sales');
my @ddl   = qw(ddl.create ddl.alter ddl.drop ddl.action);
$app->groups->set_rule($group, 'tree.browse', 'allow', {'server_id' => $server});
$app->groups->set_rule($group, 'tree.browse', 'deny',  {%sales, 'schema' => 'hr'});
$app->groups->set_rule($group, 'tree.browse', 'deny',  {%sales, 'object' => 'secret_*'});
$app->groups->set_rule($group, $_,            'allow', \%sales) for 'data.read', @ddl;
$app->groups->set_rule($group, $_,            'deny',  {%sales, 'object' => 'kept'}) for @ddl;
$app->groups->set_rule($group, 'data.read',   'deny',  {%sales, 'object' => 'price'});

my $carol = Test::Mojo->new($app);
$carol->post_ok('/api/login' => 'json' => {'username' => 'carol', 'password' => 'carol-password-123'})->status_is(200);
my %headers = ('X-CSRF-Token' => $carol->tx->res->json('/csrf_token'));
my $ddl     = "/api/connections/$server/db/$testdb/ddl";

sub value_of ($sql) { return $fixture->db->query($sql)->array->[0]; }

sub table_exists ($name) { return defined value_of("SELECT pg_catalog.to_regclass('sales.$name')"); }

subtest 'copy of a table with its foreign keys' => sub {
    my $copy = sub ($name, $options = {}, %more) {
        my %target = ('schema' => 'sales', 'name' => $name);
        return $carol->post_ok("$ddl/table/action/copy" => \%headers => 'json' =>
                {'target' => \%target, 'options' => {'name' => "${name}_copy", 'foreign_keys' => \1, %{$options}}, %more},);
    };
    for my $preview ({}, {'preview' => \1}) {
        $copy->('to_hidden', {}, %{$preview})
            ->status_is(404)
            ->json_is('/error' => 'Referenced table not found')
            ->content_unlike(qr/secret|hr/x, 'its name stays unknown');
        $copy->('to_unreadable', {}, %{$preview})
            ->status_is(403)
            ->json_is('/permission' => 'data.read')
            ->json_like('/detail' => qr/"sales"\."price"/x);
    }
    ok !table_exists('to_hidden_copy') && !table_exists('to_unreadable_copy'), 'nothing created';
    $copy->('to_hidden', {'foreign_keys' => \0})->status_is(200, 'without the foreign keys');
    $copy->('orders')->status_is(200, 'readable table and self reference');
    is value_of(q{SELECT count(*) FROM pg_constraint WHERE conrelid = 'sales.orders_copy'::regclass AND contype = 'f'}), 2,
        'both foreign keys copied';
};

subtest 'an index counts as part of its table' => sub {
    my %calls = (
        'properties' => sub ($name) { $carol->get_ok("$ddl/index?schema=sales&name=$name"); },
        'drop'       => sub ($name, %more) {
            $carol->delete_ok("$ddl/index" => \%headers => 'json' => {'target' => {'schema' => 'sales', 'name' => $name}, %more});
        },
        'alter' => sub ($name, %more) {
            $carol->patch_ok("$ddl/index" => \%headers => 'json' =>
                    {'target' => {'schema' => 'sales', 'name' => $name}, 'changes' => {'comment' => 'x'}, %more},);
        },
        'reindex' => sub ($name, %more) {
            $carol->post_ok("$ddl/index/action/reindex" => \%headers => 'json' =>
                    {'target' => {'schema' => 'sales', 'name' => $name}, 'options' => {}, %more},);
        },
    );
    for my $call (sort keys %calls) {

        # As if it did not exist: the same answer
        my @answers = map { $calls{$call}->($_)->status_is(404)->tx->res->body =~ s/$_/NAME/gxr } qw(pay_idx none_idx);
        is $answers[0], $answers[1], "$call: index of a hidden table";
        unlike $answers[0], qr/secret_pay/x, 'table not named';
        next if $call eq 'properties';
        $calls{$call}->('pay_idx', 'preview' => \1)->status_is(404, 'preview');
        $calls{$call}->('kept_idx')->status_is(403)->json_like('/permission' => qr/\Addl[.]/x);
    }
    $calls{'properties'}->('kept_idx')->status_is(200, 'visible table');
    is value_of(q{SELECT count(*) FROM pg_class WHERE relname IN ('pay_idx', 'kept_idx')}), 2, 'both still there';
    ok !defined value_of(q{SELECT obj_description('sales.kept_idx'::regclass)}), 'unchanged';
    $calls{$_}->('orders_idx')->status_is(200, "$_ with rights on the table") for qw(properties alter reindex drop);
};

subtest 'a default is only an expression' => sub {
    my %column = ('schema' => 'sales', 'table' => 'orders', 'name' => 'c', 'type' => 'integer');
    for my $default ('7 REFERENCES hr.secret(id)', '8 REFERENCES hr.secret(id)', '1 NOT NULL', '1 UNIQUE', '1 CHECK (id > 0)') {
        $carol->post_ok("$ddl/column" => \%headers => 'json' => {'values' => {%column, 'default' => $default}})
            ->status_is(422)
            ->json_is('/sqlstate' => '42601', "new column: $default");
        $carol->post_ok(
            "$ddl/table" => \%headers => 'json' => {
                'values' => {
                    'schema'  => 'sales', 'name' => 'with_default',
                    'columns' => [{'name' => 'c', 'type' => 'integer', 'default' => $default}],
                },
            },
        )->status_is(422)->json_is('/sqlstate' => '42601', "new table: $default");
    }
    $carol->post_ok("$ddl/domain" => \%headers => 'json' =>
            {'values' => {'schema' => 'sales', 'name' => 'with_default', 'type' => 'integer', 'default' => '1 NOT NULL'}},)
        ->status_is(422)
        ->json_is('/sqlstate' => '42601', 'new domain');
    is value_of(q{SELECT count(*) FROM pg_constraint WHERE confrelid = 'hr.secret'::regclass}), 1, 'no foreign key added';

    $carol->post_ok("$ddl/column" => \%headers => 'json' => {'values' => {%column, 'default' => '1 + 2', 'not_null' => \1}})
        ->status_is(200);
    is value_of('SELECT c FROM sales.orders'), 3, 'expression with an operator';
};

undef $carol;
$app->connmgr->invalidate_server($server);
undef $fixture;
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});
$admin->db->query(qq{DROP ROLE "$role"});

done_testing;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# Permissions per schema and object against a real server, and the rights
# of the PostgreSQL role (column privileges, row-level security) that the
# application only reports (docs/berechtigungskonzept.md section 6.1).

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;
use Mojo::URL;
use Gagnastjori::Model::ServerCredentials;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url    = Mojo::URL->new($ENV{'TEST_ONLINE'});
my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb = "gagnastjori_test_$$";
my $role   = "gagnastjori_test_role_$$";
$admin->db->query(qq{CREATE DATABASE "$testdb"});
$admin->db->query(qq{CREATE ROLE "$role" LOGIN PASSWORD 'pw'});

my $fixture = Mojo::Pg->new($ENV{'TEST_ONLINE'});
$fixture->dsn($fixture->dsn =~ s/dbname=[^;]+/dbname=$testdb/rx);
$fixture->db->query($_) for split m/;\n/x, <<~"SQL";
  CREATE SCHEMA sales;
  CREATE SCHEMA hr;
  CREATE TABLE sales.customer (id integer PRIMARY KEY, name text, email text);
  INSERT INTO sales.customer SELECT g, 'n' || g, 'e' || g FROM generate_series(1, 5) g;
  CREATE TABLE sales.secret_pay (id integer PRIMARY KEY);
  CREATE TABLE sales.orders (id integer PRIMARY KEY, customer_id integer REFERENCES sales.secret_pay (id), amount numeric);
  CREATE TABLE hr.staff (id integer PRIMARY KEY);
  GRANT USAGE ON SCHEMA sales, hr TO "$role";
  GRANT SELECT (id, name), INSERT (id, name), UPDATE (name) ON sales.customer TO "$role";
  GRANT SELECT, INSERT ON sales.orders TO "$role";
  ALTER TABLE sales.customer ENABLE ROW LEVEL SECURITY;
  CREATE POLICY first_three ON sales.customer TO "$role" USING (id <= 3) WITH CHECK (id <= 3)
  SQL

my $app = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
        'connections' => {'allow_pgpass' => 0},
    },
)->app;
my $server = $app->add_server(
    {'name'     => 'local', 'host' => $url->host || 'localhost', 'port' => $url->port || 5432, 'maintenance_db' => $testdb},
    {'username' => $role},
);
my $credential = $app->server_credentials->default_of($server);
$app->server_credentials->set_password(
    $credential->{'id'},
    $app->crypto->encrypt('pw', Gagnastjori::Model::ServerCredentials->key_context($credential->{'id'})),
);

my $group = $app->groups->add('Sales');
$app->servers->assign($server, $group, $credential->{'id'});
$app->groups->add_member($group, $app->users->add('carol', $app->passwords->hash('carol-password-123')));
my %database = ('server_id' => $server, 'dbname' => $testdb);
$app->groups->set_rule($group, 'tree.browse', 'allow', {'server_id' => $server});
$app->groups->set_rule($group, 'tree.browse', 'deny',  {%database, 'schema' => 'hr'});
$app->groups->set_rule($group, 'tree.browse', 'deny',  {%database, 'schema' => 'sales', 'object' => 'secret_*'});
$app->groups->set_rule($group, $_,            'allow', {%database, 'schema' => 'sales'}) for qw(data.read data.write);
$app->groups->set_rule($group, $_,            'allow', \%database) for qw(query.run maintenance.view);

my $carol = Test::Mojo->new($app);
$carol->post_ok('/api/login' => 'json' => {'username' => 'carol', 'password' => 'carol-password-123'})->status_is(200);
my %headers = ('X-CSRF-Token' => $carol->tx->res->json('/csrf_token'));
my $base    = "/api/connections/$server/db/$testdb";

sub labels ($path) {
    $carol->get_ok($path)->status_is(200);
    return {map { $_->{'label'} => 1 } @{$carol->tx->res->json}};
}

subtest 'object tree' => sub {
    my $schemas = labels("$base/schemas");
    ok $schemas->{'sales'} && !$schemas->{'hr'}, 'hidden schema left out';
    my $relations = labels("$base/schemas/sales/relations");
    ok $relations->{'customer'} && !$relations->{'secret_pay'}, 'hidden table left out';
    $carol->get_ok("$base/schemas/hr/relations")->status_is(404)->json_is('/error' => 'Schema not found');
    $carol->get_ok("$base/tables/sales/secret_pay/columns")->status_is(404)->json_is('/error' => 'Object not found');
};

subtest 'ERD and maintenance status' => sub {
    $carol->get_ok("$base/erd?schema=sales")->status_is(200);
    my %tables = map { $_->{'name'} => 1 } @{$carol->tx->res->json('/tables')};
    ok $tables{'orders'} && !$tables{'secret_pay'}, 'diagram without the hidden table (also as foreign key target)';
    $carol->get_ok("$base/maintenance/status?schema=sales")->status_is(200);
    my %status = map { $_->{'name'} => 1 } @{$carol->tx->res->json('/tables')};
    ok $status{'customer'} && !$status{'secret_pay'}, 'status without the hidden table';
};

subtest 'column privileges' => sub {
    $carol->get_ok("$base/tables/sales/customer/data")->status_is(200)->json_is('/hidden_columns' => 1)->json_is('/editable' => 1);
    my $page = $carol->tx->res->json;
    is_deeply [map { $_->{'name'} } @{$page->{'columns'}}],               [qw(id name)], 'only readable columns';
    is_deeply [map { $_->{'can_update'} ? 1 : 0 } @{$page->{'columns'}}], [0, 1],        'UPDATE only on name';

    $carol->patch_ok("$base/tables/sales/customer/data" => \%headers => 'json' => {'pk' => {'id' => 1}, 'changes' => {'name' => 'x'}})
        ->status_is(200)
        ->json_is('/row' => [1, 'x']);
    $carol->patch_ok("$base/tables/sales/customer/data" => \%headers => 'json' => {'pk' => {'id' => 1}, 'changes' => {'email' => 'x'}})
        ->status_is(403)
        ->json_is('/error'    => 'Permission denied')
        ->json_is('/sqlstate' => '42501')
        ->json_has('/detail');
    $carol->post_ok("$base/query" => \%headers => 'json' => {'sql' => 'SELECT email FROM sales.customer'})
        ->status_is(403)
        ->json_is('/sqlstate' => '42501');
};

subtest 'row-level security' => sub {
    $carol->get_ok("$base/tables/sales/customer/data?count=exact")->status_is(200)->json_is('/total' => 3)->json_is('/row_count' => 3);
    $carol->post_ok("$base/tables/sales/customer/data" => \%headers => 'json' => {'values' => {'id' => 9, 'name' => 'n'}})
        ->status_is(403, 'WITH CHECK of the policy')
        ->json_is('/sqlstate' => '42501');
};

subtest 'DDL on objects' => sub {
    $carol->delete_ok("$base/ddl/table" => \%headers => 'json' => {'target' => {'schema' => 'sales', 'name' => 'orders'}})
        ->status_is(403)
        ->json_is('/permission' => 'ddl.drop');
    $app->groups->set_rule($group, 'ddl.drop', 'allow', {%database, 'schema' => 'sales', 'object' => 'orders'});
    $carol->delete_ok("$base/ddl/table" => \%headers => 'json' => {'target' => {'schema' => 'sales', 'name' => 'orders'}})
        ->status_is(403, 'app allows, PostgreSQL does not (not the owner)')
        ->json_is('/sqlstate' => '42501');
};

undef $carol;
$app->connmgr->invalidate_server($server);
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});
$admin->db->query(qq{DROP ROLE "$role"});

done_testing;

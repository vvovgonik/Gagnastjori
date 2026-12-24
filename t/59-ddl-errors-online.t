# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# PostgreSQL's messages for failed statements name other objects, e.g. those
# that depend on a dropped one or refer to a deleted row: none the user may not
# see (DDL #33, data grid and maintenance #39).

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;
use Mojo::Promise;
use Mojo::URL;
use Mojo::Util qw(monkey_patch);

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url      = Mojo::URL->new($ENV{'TEST_ONLINE'});
my $admin    = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb   = "gagnastjori_test_$$";
my $hiddendb = "gagnastjori_test_hidden_$$";
my $role     = "gagnastjori_test_role_$$";
my $reader   = "gagnastjori_test_reader_$$";
$admin->db->query($_)
    for qq{CREATE ROLE "$role" LOGIN CREATEROLE PASSWORD 'pw'}, map { qq{CREATE DATABASE "$_" OWNER "$role"} } $testdb, $hiddendb;

sub connect_to ($dbname) {
    my $connection = Mojo::Pg->new($ENV{'TEST_ONLINE'});
    return $connection->dsn($connection->dsn =~ s/dbname=[^;]+/dbname=$dbname/rx)->username($role)->password('pw');
}

# The PostgreSQL role owns everything: only the application's rules hide it.
# In the text, hr.wage and the statistics come without the domain or table.
my $fixture = connect_to($testdb);
$fixture->db->query($_) for split m/;\n/x, <<~"SQL";
  CREATE SCHEMA sales;
  CREATE SCHEMA hr;
  CREATE TABLE sales.customer (id integer PRIMARY KEY);
  CREATE TABLE sales.orders (customer integer REFERENCES sales.customer);
  CREATE TABLE sales.secret_pay (id integer REFERENCES sales.customer, day date);
  CREATE TABLE hr.bonus (id integer REFERENCES sales.customer);
  CREATE VIEW sales.names AS SELECT id FROM sales.customer;
  CREATE VIEW hr.names AS SELECT id FROM sales.customer;
  CREATE VIEW hr.names_hr AS SELECT id FROM sales.names;
  CREATE TABLE sales.region (id integer PRIMARY KEY);
  CREATE DOMAIN sales.amount AS integer;
  CREATE TABLE hr.staff (region integer REFERENCES sales.region, pay sales.amount);
  INSERT INTO hr.staff VALUES (NULL, 1);
  CREATE FUNCTION sales.tax(integer) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT true';
  CREATE DOMAIN hr.wage AS integer CONSTRAINT wage_rule CHECK (sales.tax(VALUE));
  CREATE STATISTICS sales.pay_stat ON (sales.tax(id)), day FROM sales.secret_pay;
  CREATE TABLE sales.parent (id integer);
  CREATE TABLE hr."odd ""child" (extra integer) INHERITS (sales.parent);
  INSERT INTO sales.customer VALUES (1), (2);
  INSERT INTO hr.bonus VALUES (1);
  INSERT INTO sales.orders VALUES (2);
  CREATE TABLE sales.note (id integer PRIMARY KEY, body text UNIQUE);
  INSERT INTO sales.note VALUES (1, 'hr'), (2, 'bonus'), (3, 'hr.bonus');
  CREATE FUNCTION hr.check_staff() RETURNS integer LANGUAGE plpgsql AS 'BEGIN RAISE EXCEPTION ''nothing in hr.staff''; END';
  CREATE VIEW sales.broken AS SELECT hr.check_staff() AS id;
  CREATE SCHEMA logs;
  CREATE FUNCTION logs.entry(integer) RETURNS integer LANGUAGE sql IMMUTABLE AS 'SELECT 1';
  CREATE TABLE logs.open_log (id integer PRIMARY KEY);
  CREATE TABLE logs.secret_letter (id integer PRIMARY KEY, body text);
  CREATE TABLE logs.secret_log (id integer);
  INSERT INTO logs.secret_log VALUES (1);
  CREATE INDEX ON logs.secret_log (logs.entry(id));
  CREATE OR REPLACE FUNCTION logs.entry(integer) RETURNS integer LANGUAGE plpgsql IMMUTABLE AS
    'BEGIN RAISE EXCEPTION ''wrong entry in "secret_log"'' USING DETAIL = ''The value is 4711''; END';
  CREATE ROLE "$reader";
  GRANT SELECT ON hr.bonus, sales.orders TO "$reader"
  SQL
connect_to($hiddendb)->db->query($_) for 'CREATE TABLE plain (id integer)', qq{GRANT SELECT ON plain TO "$reader"};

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

# carol sees neither schema hr nor sales.secret_* nor the second database;
# anna is an administrator
my $group = $app->groups->add('Sales');
$app->servers->assign($server, $group, $app->server_credentials->default_of($server)->{'id'});
my $carol_id = $app->users->add('carol', $app->passwords->hash('carol-password-123'));
$app->groups->add_member($group, $carol_id);
$app->users->add('anna', $app->passwords->hash('anna-password-123'), 'is_admin' => 1);
$app->groups->set_rule($group, $_, 'allow', {'server_id' => $server})
    for qw(tree.browse ddl.create ddl.alter ddl.drop ddl.action role.manage data.read data.write maintenance.run);
my @denied = (
    {'dbname' => $hiddendb}, {'dbname' => $testdb, 'schema' => 'hr'},
    map { +{'dbname' => $testdb, 'schema' => $_, 'object' => 'secret_*'} } qw(sales logs),
);
$app->groups->set_rule($group, 'tree.browse', 'deny', {'server_id' => $server, %{$_}}) for @denied;

my $base   = "/api/connections/$server";
my $db_url = "$base/db/$testdb/ddl";
my @HIDDEN = ('hr\b', $hiddendb, qw(secret bonus staff wage pay_stat child));
my $HIDDEN = join q{|}, @HIDDEN;

sub client ($name) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => "$name-password-123"})->status_is(200);
    my $token = $client->tx->res->json('/csrf_token');
    $client->ua->on('start' => sub ($agent, $request) { $request->req->headers->header('X-CSRF-Token' => $token) });
    return $client;
}
my $carol = client('carol');
my $anna  = client('anna');

# Error of a request that PostgreSQL refuses
sub error_of ($client, $method, $path, $json) {
    my $call  = "${method}_ok";
    my $error = $client->$call($path => 'json' => $json)->tx->res->json;
    ok $error->{'sqlstate'}, "$method $path fails in PostgreSQL";
    return $error;
}

# The same for carol, checked to name nothing hidden
sub refused ($method, $path, $json) {
    my $error = error_of($carol, $method, $path, $json);
    $carol->content_unlike(qr/$HIDDEN/x, 'nothing hidden is named');
    return $error;
}

sub target ($name) { return ('target' => {'schema' => 'sales', 'name' => $name}); }

# Names on the search_path come without a schema. With "sales", names is
# sales.names, but it counts as hidden: the text could also mean hr.names.
for my $case (['sales', 5, qr/orders/x], ['hr, sales', 4, qr/orders.*\n.*sales[.]names/x]) {
    my ($search_path, $hidden, $shown) = @{$case};
    subtest "search_path $search_path" => sub {
        $admin->db->query(qq{ALTER ROLE "$role" SET search_path = $search_path});
        $app->connmgr->invalidate_server($server);

        my $error = refused('delete', "$db_url/table", {target('customer')});
        is_deeply $error->{'hidden'}, {'detail' => $hidden}, 'hidden dependents are counted';
        is scalar(split m/\n/x, $error->{'detail'}), 6 - $hidden, 'the visible ones are left';
        like $error->{'detail'}, $shown,        'by name';
        like $error->{'error'},  qr/customer/x, 'the message names the table itself';
        ok $error->{'hint'}, 'the hint stays';

        $error = refused('post', "$db_url/table/action/truncate", {target('region')});
        is_deeply $error->{'hidden'}, {'detail' => 1}, 'truncate';
        is_deeply [@{$error}{qw(detail hint)}], [undef, undef], 'neither detail nor hint are left';

        $error = refused('delete', "$db_url/function", {'target' => {'schema' => 'sales', 'name' => 'tax', 'arguments' => 'integer'}});
        is_deeply $error->{'hidden'}, {'detail' => 2}, 'constraint of a domain, statistics';

        # The message itself names a hidden table
        $error = refused(
            'post', "$db_url/domain/action/add_constraint",
            {target('amount'), 'options' => {'name' => 'big', 'check' => 'VALUE > 5'}},
        );
        is_deeply $error->{'hidden'}, {'error' => 1}, 'the message is replaced';
        is $error->{'error'}, 'An object that is not visible to you prevents this', 'by a general one';
        $error = refused(
            'patch', "$db_url/column",
            {'target' => {'schema' => 'sales', 'table' => 'parent', 'name' => 'id'}, 'changes' => {'name' => 'extra'}},
        );
        is_deeply $error->{'hidden'}, {'error' => 1}, 'name with a quote';
    };
}

# Rights of a role: on objects of the connection's database, in other databases
subtest 'roles' => sub {
    my $error = refused('delete', "$base/ddl/role", {'target' => {'name' => $reader}});
    is_deeply $error->{'hidden'}, {'detail' => 2}, 'rights on a hidden table and in a hidden database';
    like $error->{'detail'}, qr/orders/x, 'the visible one is named';
};

subtest 'data grid' => sub {
    my $tables = "$base/db/$testdb/tables/sales";
    for my $request (['delete', {'pks' => [{'id' => 1}]}], ['patch', {'pk' => {'id' => 1}, 'changes' => {'id' => 5}}]) {
        my $error = refused($request->[0], "$tables/customer/data", $request->[1]);
        is_deeply [@{$error}{qw(sqlstate detail hidden)}], ['23503', undef, {'error' => 1}], 'a hidden table refers to the row';
    }
    my $error = refused('delete', "$tables/customer/data", {'pks' => [{'id' => 2}]});
    like $error->{$_}, qr/orders/x, "a visible one is named: $_" for qw(error detail);
    is_deeply refused('get', "$tables/broken/data", {})->{'hidden'}, {'error' => 1}, 'error of a view';

    # A schema and an object of the same name
    $fixture->db->query($_) for 'CREATE TABLE hr.hr (id integer)',
        q{CREATE OR REPLACE FUNCTION hr.check_staff() RETURNS integer LANGUAGE plpgsql AS 'BEGIN RAISE EXCEPTION ''see hr.hr''; END'};
    is_deeply refused('get', "$tables/broken/data", {})->{'hidden'}, {'error' => 1}, 'hr.hr';

    # Values of the user are no names: leaving them out would tell which exist
    for my $value (qw(hr bonus hr.bonus)) {
        my %row = ('id' => 9, 'body' => $value);
        $error = error_of($carol, 'post', "$tables/note/data", {'values' => \%row});
        is_deeply [@{$error}{qw(sqlstate hidden)}], ['23505', undef], "value $value";
        like $error->{'detail'}, qr/\Q($value)\E/x, 'is shown';
    }
};

subtest 'maintenance' => sub {
    my $error = refused('post', "$base/db/$testdb/maintenance/reindex", {'schema' => 'logs'});
    is_deeply $error->{'hidden'}, {'error' => 1}, 'the message names a hidden table';
    is $error->{'detail'}, undef, 'the detail tells its values';
};

# VERBOSE tells about every table, its indexes and its TOAST table (#41)
subtest 'notices of maintenance' => sub {
    my $maintenance = "$base/db/$testdb/maintenance";
    my $toast       = join q{|}, @{$fixture->db->query(<<~'SQL')->arrays->flatten};
      SELECT 'pg_toast_' || oid FROM pg_class WHERE reltoastrelid <> 0 AND relname IN ('bonus', 'secret_letter')
      SQL
    my $run = sub ($client, $command, %more) {
        return $client->post_ok("$maintenance/$command" => 'json' => {'options' => {'verbose' => \1}, %more})->tx->res->json;
    };

    # Notices of a run that fails in the end
    my $all    = $run->($anna,  'reindex', 'schema' => 'logs')->{'notices'};
    my $answer = $run->($carol, 'reindex', 'schema' => 'logs');
    $carol->status_is(422)->content_unlike(qr/$HIDDEN|$toast/x, 'nothing hidden is named');
    ok scalar(grep { m/open_log/x } @{$answer->{'notices'}}), 'visible ones are left';
    ok @{$answer->{'notices'}} < @{$all},                     'others are not';
    is_deeply $answer->{'hidden'}, {'error' => 1, 'notices' => @{$all} - @{$answer->{'notices'}}}, 'but counted';
    $fixture->db->query('DROP TABLE logs.secret_log'); # fails in ANALYZE, too

    for my $command (qw(vacuum analyze)) {
        $answer = $run->($carol, $command);
        $carol->status_is(200)->content_unlike(qr/$HIDDEN|$toast/x, "$command: nothing hidden is named");
        ok $answer->{'hidden'}{'notices'} > 0,                            'hidden notices are counted';
        ok scalar(grep { m/sales[.]customer/x } @{$answer->{'notices'}}), 'the visible ones are left';
        $answer = $run->($anna, $command);
        ok scalar(grep { m/hr[.]bonus/x } @{$answer->{'notices'}}), 'administrators see all';
        is $answer->{'hidden'}, undef, 'none is hidden';
    }
    $answer = $run->($carol, 'vacuum', 'tables' => [['sales', 'customer']]);
    is $answer->{'hidden'}, undef, 'one visible table';
    ok scalar(@{$answer->{'notices'}}), 'with its notices';
};

subtest 'unchanged errors' => sub {
    my $error = error_of($anna, 'delete', "$db_url/table", {target('customer')});
    is $error->{'hidden'}, undef, 'administrators see the text as it is';
    like $error->{'detail'}, qr/$_/x, "with $_" for qw(secret_pay bonus names_hr);
    my %orders = ('schema' => 'sales', 'name' => 'orders', 'columns' => [{'name' => 'id', 'type' => 'integer'}]);
    $error = refused('post', "$db_url/table", {'values' => \%orders});
    is $error->{'hidden'}, undef, 'nothing to hide';
    like $error->{'error'}, qr/orders/x, 'the message is shown';
};

subtest 'query history' => sub {
    my $errors = join "\n", map { $_->{'error'} // () } @{$app->query_history->list($carol_id, 'limit' => 100)};
    like $errors,   qr/customer/x, 'errors are stored';
    unlike $errors, qr/$HIDDEN/x,  'without hidden names';
};

# (last, as it replaces the check for the whole process)
subtest 'names that cannot be checked' => sub {
    my $lost = sub { return Mojo::Promise->reject('lost') };
    monkey_patch 'Gagnastjori::Plugin::Errors', 'hide_names_p' => $lost, 'hidden_notices_p' => $lost;
    my $error = refused('delete', "$db_url/table", {target('customer')});
    is_deeply [@{$error}{qw(detail hint hidden)}], [undef, undef, {'error' => 1}], 'nothing of the text is shown';
    $carol->post_ok(
        "$base/db/$testdb/maintenance/vacuum" => 'json' => {'options' => {'verbose' => \1}, 'tables' => [['sales', 'customer']]},);
    my $answer = $carol->status_is(200)->tx->res->json;
    is_deeply $answer->{'notices'}, [], 'and no notice';
    ok $answer->{'hidden'}{'notices'} > 0, 'they are counted';
};

undef $_ for $carol, $anna;
$app->connmgr->invalidate_server($server);
undef $fixture;
$admin->db->query(qq{DROP DATABASE "$_" WITH (FORCE)}) for $testdb, $hiddendb;
$admin->db->query(qq{DROP ROLE "$_"})                  for $reader, $role;

done_testing;

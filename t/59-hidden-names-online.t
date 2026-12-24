# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# Choices and dependency lists of the DDL dialogs, constraints and triggers in
# the object tree and the monitor do not name objects the user may not see (#8).

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;
use Mojo::URL;
use Time::HiRes qw(sleep);

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url      = Mojo::URL->new($ENV{'TEST_ONLINE'});
my $admin    = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb   = "gagnastjori_test_$$";
my $hiddendb = "gagnastjori_test_hidden_$$";
my $role     = "gagnastjori_test_role_$$";
$admin->db->query(qq{CREATE ROLE "$role" LOGIN PASSWORD 'pw'});
$admin->db->query(qq{CREATE DATABASE "$testdb" OWNER "$role"});
$admin->db->query(qq{CREATE DATABASE "$hiddendb" OWNER "$role" IS_TEMPLATE true});

sub connect_to ($dbname) {
    my $connection = Mojo::Pg->new($ENV{'TEST_ONLINE'});
    return $connection->dsn($connection->dsn =~ s/dbname=[^;]+/dbname=$dbname/rx)->username($role)->password('pw');
}

# The PostgreSQL role owns everything: only the application's rules hide it
my $fixture = connect_to($testdb);
$fixture->db->query($_) for split m/;\n/x, <<~'SQL';
  CREATE SCHEMA sales;
  CREATE SCHEMA hr;
  CREATE EXTENSION citext SCHEMA sales;
  CREATE EXTENSION pg_trgm SCHEMA hr;
  CREATE TYPE sales.mood AS ENUM ('good');
  CREATE TYPE sales.secret_type AS ENUM ('x');
  CREATE TYPE hr.rank AS ENUM ('x');
  CREATE FUNCTION sales.price(integer) RETURNS integer LANGUAGE sql IMMUTABLE AS 'SELECT $1';
  CREATE FUNCTION sales.cheer(sales.mood) RETURNS integer LANGUAGE sql AS 'SELECT 1';
  CREATE CAST (sales.mood AS integer) WITH FUNCTION sales.cheer(sales.mood);
  CREATE FUNCTION hr.cheer_hr(sales.mood) RETURNS integer LANGUAGE sql AS 'SELECT 1';
  CREATE FUNCTION sales.touch() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END';
  CREATE FUNCTION sales.secret_touch() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END';
  CREATE FUNCTION hr.audit() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END';
  CREATE TABLE hr.secret (id integer PRIMARY KEY);
  CREATE TABLE sales.customer (id integer PRIMARY KEY);
  CREATE TABLE sales.orders (id integer PRIMARY KEY DEFAULT sales.price(1), customer integer CONSTRAINT orders_customer REFERENCES sales.customer,
    staff integer CONSTRAINT orders_staff REFERENCES hr.secret, mood sales.mood, email sales.citext);
  CREATE TABLE sales.secret_pay (id integer CONSTRAINT pay_customer REFERENCES sales.customer, mood sales.mood);
  CREATE TABLE hr.bonus (id integer DEFAULT sales.price(2) CONSTRAINT bonus_customer REFERENCES sales.customer, mood sales.mood,
    email sales.citext, CONSTRAINT bonus_price CHECK (sales.price(id) > 0));
  CREATE INDEX bonus_idx ON hr.bonus (sales.price(id));
  CREATE POLICY bonus_policy ON hr.bonus USING (sales.price(id) > 0);
  CREATE STATISTICS hr.bonus_stat ON sales.price(id), mood FROM hr.bonus;
  CREATE DOMAIN hr.salary AS integer CONSTRAINT salary_price CHECK (sales.price(VALUE) > 0);
  CREATE OPERATOR hr.### (FUNCTION = sales.price, RIGHTARG = integer);
  CREATE VIEW sales.names AS SELECT id, sales.price(id) FROM sales.customer;
  CREATE VIEW hr.names_hr AS SELECT id, sales.price(id) FROM sales.customer;
  CREATE VIEW sales.names_of_names AS SELECT id FROM sales.names;
  CREATE VIEW hr.names_of_names_hr AS SELECT id FROM sales.names;
  CREATE MATERIALIZED VIEW sales.totals AS SELECT id FROM sales.customer;
  CREATE VIEW hr.totals_hr AS SELECT id FROM sales.totals;
  CREATE TRIGGER touched BEFORE INSERT ON sales.orders FOR EACH ROW EXECUTE FUNCTION sales.touch();
  CREATE TRIGGER logged BEFORE INSERT ON sales.orders FOR EACH ROW EXECUTE FUNCTION hr.audit();
  CREATE CONSTRAINT TRIGGER linked AFTER INSERT ON sales.orders FROM hr.secret FOR EACH ROW EXECUTE FUNCTION sales.touch();
  CREATE SEQUENCE sales.order_seq OWNED BY sales.orders.id;
  CREATE SEQUENCE sales.pay_seq OWNED BY sales.secret_pay.id
  SQL

connect_to($hiddendb)->db->query('CREATE TABLE kept (id integer)');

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
$app->groups->add_member($group, $app->users->add('carol', $app->passwords->hash('carol-password-123')));
$app->users->add('anna', $app->passwords->hash('anna-password-123'), 'is_admin' => 1);
my %database = ('server_id' => $server, 'dbname' => $testdb);
$app->groups->set_rule($group, $_,            'allow', {'server_id' => $server}) for qw(tree.browse monitor.view monitor.cancel monitor.terminate role.manage ddl.alter);
$app->groups->set_rule($group, 'tree.browse', 'deny',  {'server_id' => $server, 'dbname' => $hiddendb});
$app->groups->set_rule($group, 'tree.browse', 'deny',  {%database, 'schema' => 'hr'});
$app->groups->set_rule($group, 'tree.browse', 'deny',  {%database, 'schema' => 'sales', 'object' => 'secret_*'});

sub client ($name) {
    my $client = Test::Mojo->new($app);
    return $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => "$name-password-123"})->status_is(200);
}
my $carol  = client('carol');
my $anna   = client('anna');
my $base   = "/api/connections/$server";
my $db_url = "$base/db/$testdb";
my $HIDDEN = qr/hr\b|secret|bonus|salary|audit|$hiddendb/x; # (other tests run at the same time)

sub json_of ($client, $path) { return $client->get_ok($path)->status_is(200)->tx->res->json; }

# Answer for carol, checked to name nothing hidden
sub shown ($path) {
    my $json = json_of($carol, $path);
    $carol->content_unlike($HIDDEN, 'nothing hidden is named');
    return $json;
}

# Whether the monitor lists a running VACUUM of the table for anna and carol
sub vacuum_listed ($worker, $table) {
    $worker->query($_)
        for "INSERT INTO $table SELECT generate_series(1, 5000) ON CONFLICT DO NOTHING", 'SET vacuum_cost_limit = 1',
        'SET vacuum_cost_delay = 100';
    my $vacuum = $worker->query_p("VACUUM $table")->catch(sub { });
    my $listed = sub ($client) {
        return scalar grep { $_->{'pid'} == $worker->pid } @{json_of($client, "$base/stats")->{'maintenance'}};
    };
    my $tries = 50;
    sleep 0.1 while !$listed->($anna) && $tries--;
    my @listed = map { $listed->($_) } $anna, $carol;
    $admin->db->query('SELECT pg_catalog.pg_cancel_backend($1)', $worker->pid);
    $vacuum->wait;
    return @listed;
}

subtest 'choices of the dialogs' => sub {
    for my $kind (qw(table view matview function sequence type domain extension)) {
        my $options = shown("$db_url/ddl/$kind/options");
        ok scalar(grep { $_ eq 'sales' } @{$options->{'schemas'}}),                                 "$kind: visible schema";
        ok scalar(grep { $_ eq 'hr' } @{json_of($anna, "$db_url/ddl/$kind/options")->{'schemas'}}), "$kind: all for an administrator";
    }
    ok scalar(grep { $_ eq 'sales.mood' } @{shown("$db_url/ddl/$_/options")->{'types'}}),          "$_: visible type" for qw(table type);
    ok scalar(grep { $_ eq 'hr.rank' } @{json_of($anna, "$db_url/ddl/table/options")->{'types'}}), 'all types for an administrator';

    is_deeply shown("$db_url/ddl/trigger/options?schema=sales&table=orders")->{'functions'}, [{'schema' => 'sales', 'name' => 'touch'}],
        'visible trigger functions';
    is_deeply $carol->tx->res->json('/columns'), [qw(id customer staff mood email)], 'columns of a visible table';
    is scalar @{json_of($anna, "$db_url/ddl/trigger/options")->{'functions'}}, 3, 'all functions for an administrator';
    is_deeply json_of($carol, "$db_url/ddl/trigger/options?schema=$_->[0]&table=$_->[1]")->{'columns'}, [], "no columns of $_->[0].$_->[1]"
        for ['hr', 'secret'], ['sales', 'secret_pay'], ['sales', 'missing'];

    my %tables = map { $_->{'table'} => 1 } @{shown("$db_url/ddl/sequence/options?schema=sales")->{'columns'}};
    is_deeply \%tables, {'customer' => 1, 'orders' => 1}, 'columns for OWNED BY';
    is_deeply json_of($carol, "$db_url/ddl/sequence/options?schema=hr")->{'columns'}, [], 'none of a hidden schema';

    my $templates = shown("$base/ddl/database/options")->{'templates'};
    is_deeply $templates, [qw(template0 template1)], 'template databases';
    ok scalar(grep { $_ eq $hiddendb } @{json_of($anna, "$base/ddl/database/options")->{'templates'}}), 'all for an administrator';
};

subtest 'dependency lists' => sub {
    my $table = shown("$db_url/ddl/table?schema=sales&name=customer");
    is_deeply $table->{'dependent_views'},          [qw(sales.names sales.totals)],     'views';
    is_deeply $table->{'referencing_foreign_keys'}, ['sales.orders (orders_customer)'], 'foreign keys';
    is_deeply $table->{'hidden'}, {'dependent_views' => 1, 'referencing_foreign_keys' => 2}, 'hidden ones are counted';
    $table = json_of($anna, "$db_url/ddl/table?schema=sales&name=customer");
    is scalar @{$table->{'dependent_views'}},          3, 'administrator: all views';
    is scalar @{$table->{'referencing_foreign_keys'}}, 3, 'and foreign keys';
    is_deeply $table->{'hidden'}, {'dependent_views' => 0, 'referencing_foreign_keys' => 0}, 'nothing hidden';

    my $view = shown("$db_url/ddl/view?schema=sales&name=names");
    is_deeply [@{$view}{qw(dependent_views hidden)}], [['sales.names_of_names'], {'dependent_views' => 1}], 'view';
    $view = shown("$db_url/ddl/matview?schema=sales&name=totals");
    is_deeply [@{$view}{qw(dependent_views hidden)}], [[], {'dependent_views' => 1}], 'materialized view';

    my $function = shown("$db_url/ddl/function?schema=sales&name=price&arguments=integer");
    is scalar @{$function->{'dependents'}}, 2, 'function: view and default' or diag explain $function;
    my $all = json_of($anna, "$db_url/ddl/function?schema=sales&name=price&arguments=integer");
    is $all->{'hidden'}{'dependents'},      0,                           'administrator: nothing hidden';
    is $function->{'hidden'}{'dependents'}, @{$all->{'dependents'}} - 2, 'the others are counted';
    cmp_ok $function->{'hidden'}{'dependents'}, '>=', 7, 'view, default, check, index, policy, domain, operator';

    my $type = shown("$db_url/ddl/type?schema=sales&name=mood");
    is_deeply $type->{'columns'}, ['sales.orders.mood'], 'columns of a type';
    is scalar @{$type->{'dependents'}}, 1, 'function using it';
    is_deeply $type->{'hidden'}, {'columns' => 2, 'dependents' => 2}, 'hidden ones are counted, also a cast (no schema)';
    is json_of($anna, "$db_url/ddl/type?schema=sales&name=mood")->{'hidden'}{'dependents'}, 0, 'administrator: all of them';

    my $extension = shown("$db_url/ddl/extension?name=citext");
    is scalar @{$extension->{'dependents'}}, 1, 'extension: one column';
    is_deeply $extension->{'hidden'}, {'dependents' => 1}, 'the other one is counted';

    my @databases = map { $_->{'database'} // 'hidden' } @{shown("$base/ddl/role?name=$role")->{'dependencies'}};
    is_deeply [sort @databases], [sort q{}, $testdb, 'hidden'], 'databases with objects of a role';
};

subtest 'constraints and triggers naming hidden objects' => sub {
    my $orders = 'schema=sales&table=orders';
    my $key    = shown("$db_url/ddl/constraint?$orders&name=orders_staff");
    is_deeply [@{$key}{qw(type definition references_table hidden)}], ['foreign_key', undef, undef, {'definition' => 1}], 'hidden table';
    $key = shown("$db_url/ddl/constraint?$orders&name=orders_customer");
    is_deeply [@{$key}{qw(references_table hidden)}], ['sales.customer', {'definition' => 0}], 'visible table';
    like $key->{'definition'}, qr/REFERENCES\ sales[.]customer/x,                                                          'definition';
    like json_of($anna, "$db_url/ddl/constraint?$orders&name=orders_staff")->{'definition'}, qr/REFERENCES\ hr[.]secret/x, 'administrator';

    my $trigger = shown("$db_url/ddl/trigger?$orders&name=logged");
    is_deeply [@{$trigger}{qw(timing definition function hidden)}], ['before', undef, undef, {'definition' => 1}], 'hidden function';
    $trigger = shown("$db_url/ddl/trigger?$orders&name=linked");
    is_deeply [@{$trigger}{qw(definition hidden)}], [undef, {'definition' => 1}], 'hidden table of a constraint trigger';
    is_deeply $trigger->{'function'}, {'schema' => 'sales', 'name' => 'touch'}, 'its function is visible';
    $trigger = shown("$db_url/ddl/trigger?$orders&name=touched");
    like $trigger->{'definition'}, qr/sales[.]touch\(\)/x, 'visible function';
    is_deeply $trigger->{'hidden'}, {'definition' => 0}, 'nothing hidden';

    # The same in the object tree
    my %node = map { $_->{'label'} => $_->{'metadata'} } @{shown("$db_url/tables/sales/orders/constraints")};
    is_deeply [@{$node{'orders_staff'}}{qw(kind definition references_table)}], ['foreign_key', undef, undef], 'tree: hidden table';
    is $node{'orders_customer'}{'references_table'}, 'sales.customer', 'visible table';
    %node = map { $_->{'label'} => $_->{'metadata'} } @{shown("$db_url/tables/sales/orders/triggers")};
    is $node{$_}{'definition'}, undef, "tree: trigger $_" for qw(logged linked);
    like $node{'touched'}{'definition'}, qr/sales[.]touch\(\)/x, 'visible function';
};

subtest 'owners of sequences, schemas of extensions' => sub {
    my $sequence = shown("$db_url/ddl/sequence?schema=sales&name=pay_seq");
    is_deeply [@{$sequence}{qw(owned_by hidden)}], [undef, {'owned_by' => 1}], 'sequence of a hidden table';
    $sequence = shown("$db_url/ddl/sequence?schema=sales&name=order_seq");
    is_deeply [@{$sequence}{qw(owned_by hidden)}], [{'table' => 'orders', 'column' => 'id'}, {'owned_by' => 0}], 'of a visible table';

    is shown("$db_url/ddl/extension?name=pg_trgm")->{'schema'}, undef,   'extension in a hidden schema';
    is shown("$db_url/ddl/extension?name=citext")->{'schema'},  'sales', 'in a visible one';
    my %node = map { $_->{'label'} => $_->{'metadata'}{'schema'} } @{shown("$db_url/extensions")};
    is_deeply [@node{qw(pg_trgm citext)}], [undef, 'sales'], 'in the tree';
};

# The old schema of an extension is only in the catalog (#36)
subtest 'extension moved out of a hidden schema' => sub {
    $carol->get_ok('/api/me')->status_is(200);
    my %headers = ('X-CSRF-Token' => $carol->tx->res->json('/csrf_token'));
    my $move    = sub ($name, $schema, %more) {
        my %json = ('target' => {'name' => $name}, 'changes' => {'schema' => $schema}, %more);
        return $carol->patch_ok("$db_url/ddl/extension" => \%headers => 'json' => \%json);
    };
    for my $preview ({}, {'preview' => \1}) {
        $move->('pg_trgm', 'sales', %{$preview})
            ->status_is(403)
            ->json_is('/gained_permission' => 'tree.browse')
            ->content_unlike($HIDDEN, 'its schema is not named');
    }
    is $fixture->db->query(q{SELECT extnamespace::regnamespace FROM pg_extension WHERE extname = 'pg_trgm'})->array->[0], 'hr', 'not moved';
    $move->('missing', 'sales')->status_is(422);
    $fixture->db->query('CREATE SCHEMA extra');
    $fixture->db->query('CREATE SCHEMA other');
    $fixture->db->query('CREATE EXTENSION fuzzystrmatch SCHEMA extra');

    # (preview: PostgreSQL lets only a superuser move a trusted extension)
    $move->('fuzzystrmatch', 'other', 'preview' => \1)->status_is(200, 'same rights in both schemas');
    $carol->patch_ok("$db_url/ddl/schema" => \%headers => 'json' => {'target' => {'name' => 'sales'}, 'changes' => {'name' => 'shown'}})
        ->status_is(403, 'a schema with hidden objects keeps its name')
        ->content_unlike(qr/secret/x, 'which are not named');
    is $fixture->db->query(q{SELECT to_regnamespace('shown')})->array->[0], undef, 'not renamed';
};

subtest 'monitor' => sub {

    # Transactions holding back freezing in the visible and the hidden database
    my %holder;
    for my $dbname ($testdb, $hiddendb) {
        $holder{$dbname} = connect_to($dbname)->db;
        $holder{$dbname}->query('BEGIN');
        $holder{$dbname}->query('SELECT pg_catalog.pg_current_xact_id()');
    }
    my %databases = map { $_->{'datname'} => 1 } @{shown("$base/wraparound")->{'databases'}};
    ok $databases{$testdb}, 'visible database';
    my %pids = map { $_->{'pid'} => 1 } @{$carol->tx->res->json('/transactions')};
    ok $pids{$holder{$testdb}->pid},    'its transaction';
    ok !$pids{$holder{$hiddendb}->pid}, 'none of the hidden database';
    %pids = map { $_->{'pid'} => 1 } @{json_of($anna, "$base/wraparound")->{'transactions'}};
    ok $pids{$holder{$hiddendb}->pid}, 'all for an administrator';

    # What the monitor does not list cannot be signalled either (#10)
    my $signal = sub ($client, $dbname, $terminate) {
        my %csrf = ('X-CSRF-Token' => json_of($client, '/api/me')->{'csrf_token'});
        return $client->post_ok("$base/pids/" . $holder{$dbname}->pid . '/cancel' => \%csrf => 'json' => {'terminate' => $terminate});
    };
    for my $terminate (\0, \1) {
        $signal->($carol, $hiddendb, $terminate)->status_is(404)->json_is('/error' => 'Backend not found');
    }
    is $holder{$hiddendb}->query('SELECT 1')->array->[0], 1, 'the hidden backend was not terminated';
    $signal->($carol, $testdb,   \0)->status_is(200, 'visible database');
    $signal->($anna,  $hiddendb, \0)->status_is(200, 'administrator');
    $_->query('ROLLBACK') for values %holder;

    # A slow VACUUM of a visible and of a hidden table
    is_deeply [vacuum_listed($holder{$testdb}, 'sales.customer')],   [1, 1], 'visible table: listed for both';
    is_deeply [vacuum_listed($holder{$testdb}, 'sales.secret_pay')], [1, 0], 'hidden table: only for the administrator';
};

undef $_ for $carol, $anna;
$app->connmgr->invalidate_server($server);
undef $fixture;
$admin->db->query(qq{ALTER DATABASE "$hiddendb" IS_TEMPLATE false});
$admin->db->query(qq{DROP DATABASE "$_" WITH (FORCE)}) for $testdb, $hiddendb;
$admin->db->query(qq{DROP ROLE "$role"});

done_testing;

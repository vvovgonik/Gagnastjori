# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# The query of a view or materialized view must not read relations the user
# may not see (404) or whose rows the user may not read (data.read, 403):
# the view would show them (issue #149), nor call functions the user may not
# see (#150) or, without query.run, functions that run SQL given as text (#5).
# Rejected statements are rolled back.
# Expressions (defaults, CHECK, USING, ...) must not call such functions either
# (#20) nor functions in hidden schemas (#23); they are refused before a
# statement runs.

use v5.40;
use utf8;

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

# The PostgreSQL role may read everything: only the application's rules stop it
my $fixture = Mojo::Pg->new($ENV{'TEST_ONLINE'});
$fixture->dsn($fixture->dsn =~ s/dbname=[^;]+/dbname=$testdb/rx);
$fixture->db->query($_) for split m/;\n/x, <<~"SQL";
  CREATE SCHEMA sales;
  CREATE SCHEMA hr;
  CREATE SCHEMA pub;
  CREATE TABLE sales.customer (id integer PRIMARY KEY, name text);
  CREATE TABLE sales.secret_pay (id integer PRIMARY KEY, amount numeric);
  CREATE TABLE hr.staff (id integer PRIMARY KEY, salary numeric);
  CREATE TABLE pub.notice (id integer PRIMARY KEY);
  CREATE VIEW sales.staff_count AS SELECT count(*) AS staff FROM hr.staff;
  CREATE FUNCTION hr.staff_rows() RETURNS TABLE (id integer, salary numeric) LANGUAGE sql AS 'SELECT id, salary FROM hr.staff';
  CREATE FUNCTION sales.answer() RETURNS integer LANGUAGE sql AS 'SELECT 42';
  GRANT USAGE ON SCHEMA sales, hr, pub TO "$role";
  GRANT CREATE ON SCHEMA sales TO "$role";
  GRANT SELECT ON ALL TABLES IN SCHEMA sales, hr, pub TO "$role"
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

# carol: sees everything but schema hr and sales.secret_*, reads rows and
# creates or changes objects only in schema sales
my $group = $app->groups->add('Sales');
$app->servers->assign($server, $group, $credential->{'id'});
$app->groups->add_member($group, $app->users->add('carol', $app->passwords->hash('carol-password-123')));
my %database = ('server_id' => $server, 'dbname' => $testdb);
$app->groups->set_rule($group, 'tree.browse', 'allow', {'server_id' => $server});
$app->groups->set_rule($group, 'tree.browse', 'deny',  {%database, 'schema' => 'hr'});
$app->groups->set_rule($group, 'tree.browse', 'deny',  {%database, 'schema' => 'sales', 'object' => 'secret_*'});
$app->groups->set_rule($group, $_,            'allow', {%database, 'schema' => 'sales'}) for qw(data.read ddl.create ddl.alter);

my $carol = Test::Mojo->new($app);
$carol->post_ok('/api/login' => 'json' => {'username' => 'carol', 'password' => 'carol-password-123'})->status_is(200);
my %headers = ('X-CSRF-Token' => $carol->tx->res->json('/csrf_token'));
my $base    = "/api/connections/$server/db/$testdb";

sub exists_in_sales ($name) {
    return defined $fixture->db->query('SELECT pg_catalog.to_regclass($1) AS oid', qq{sales."$name"})->hash->{'oid'};
}

sub definition_of ($name) {
    return $fixture->db->query('SELECT pg_catalog.pg_get_viewdef(pg_catalog.to_regclass($1)) AS d', qq{sales."$name"})->hash->{'d'};
}

sub create_ok ($kind, $name, $definition, $status) {
    return $carol->post_ok(
        "$base/ddl/$kind" => \%headers => 'json' => {'values' => {'schema' => 'sales', 'name' => $name, 'definition' => $definition}},)
        ->status_is($status, "$kind $name: $definition");
}

subtest 'views reading visible, readable relations' => sub {
    create_ok('view', 'v_customer', 'SELECT id, name FROM sales.customer', 200)->json_is('/executed' => 1);
    ok exists_in_sales('v_customer'), 'created';
    create_ok('view', 'v_count', 'SELECT staff FROM sales.staff_count', 200);
    ok exists_in_sales('v_count'), 'a visible view counts, not what it reads itself';
    create_ok('view', 'v_constant', 'SELECT 1 AS one', 200);
};

subtest 'views reading hidden or unreadable relations' => sub {
    create_ok('view', 'v_staff', 'SELECT * FROM hr.staff', 404)
        ->json_is('/error' => 'Schema not found')
        ->json_like('/detail' => qr/hr\.staff/x)
        ->json_hasnt('/statement');
    ok !exists_in_sales('v_staff'), 'rolled back';

    create_ok('view', 'v_pay', 'SELECT c.id FROM sales.customer c JOIN sales.secret_pay p USING (id)', 404)
        ->json_is('/error' => 'Object not found');
    create_ok('view', 'v_where', 'SELECT id FROM sales.customer WHERE EXISTS (SELECT 1 FROM hr.staff)', 404);
    create_ok('view', 'v_cte',   'WITH s AS (SELECT salary FROM hr.staff) SELECT * FROM s',             404);

    create_ok('view', 'v_notice', 'SELECT * FROM pub.notice', 403)
        ->json_is('/error'      => 'Permission denied')
        ->json_is('/permission' => 'data.read');
    ok !exists_in_sales('v_notice'), 'rolled back';
    ok $app->sqlite->db->query(q{SELECT 1 FROM audit_log WHERE action = 'denied' AND capability = 'data.read'})->array,
        'denial audited';

    ok !exists_in_sales($_), "$_ not created" for qw(v_pay v_where v_cte);
};

subtest 'functions a view calls (#150)' => sub {
    create_ok('view', 'v_rows', 'SELECT * FROM hr.staff_rows()', 404)->json_like('/detail' => qr/hr\.staff_rows/x);
    ok !exists_in_sales('v_rows'), 'rolled back';
    create_ok('view', 'v_answer', 'SELECT sales.answer() AS a',          200);
    create_ok('view', 'v_lower',  q{SELECT lower('X') AS l, now() AS t}, 200);
    ok exists_in_sales($_), "$_ created" for qw(v_answer v_lower);

    # Without query.run no function body that could read hr.staff (a new
    # routine names its schema only in the definition: ddl.create on the database)
    $app->groups->set_rule($group, 'ddl.create', 'allow', \%database);
    $carol->post_ok("$base/ddl/function" => \%headers => 'json' =>
            {'values' => {'definition' => 'CREATE FUNCTION sales.f() RETURNS SETOF integer LANGUAGE sql AS $$ SELECT 1 $$'}},)
        ->status_is(403)
        ->json_is('/permission' => 'query.run');
};

# Functions that run SQL given as text, or read a table named by it, leave no
# dependency on what they read (issue #5): a view with them needs query.run
subtest 'functions that run text' => sub {
    my $xml  = q{query_to_xml('SELECT * FROM hr.staff', true, false, '')};
    my %code = (
        'x_select'   => "SELECT $xml AS x",
        'x_where'    => "SELECT id FROM sales.customer WHERE $xml IS NOT NULL",
        'x_subquery' => "WITH s AS (SELECT id, (SELECT $xml) AS x FROM sales.customer) SELECT x FROM s",
        'x_from'     => q{SELECT word FROM ts_stat('SELECT salary::text::tsvector FROM hr.staff')},
        'x_rewrite'  => q{SELECT ts_rewrite('a'::tsquery, 'SELECT ''a''::tsquery, salary::text::tsquery FROM hr.staff') AS x},
        'x_table'    => q{SELECT table_to_xml(('hr.' || 'staff')::regclass, true, false, '') AS x},
        'x_schema'   => q{SELECT schema_to_xml('hr', true, false, '') AS x},
        'x_database' => q{SELECT database_to_xml(true, false, '') AS x},
    );
    for my $name (sort keys %code) {
        create_ok('view', $name, $code{$name}, 403)->json_is('/error' => 'Permission denied')->json_is('/permission' => 'query.run');
        ok !exists_in_sales($name), "$name rolled back";
    }
    create_ok('matview', 'x_matview', $code{'x_select'}, 403)->json_is('/permission' => 'query.run');
    ok !exists_in_sales('x_matview'), 'materialized view rolled back';
    $carol->patch_ok("$base/ddl/view" => \%headers => 'json' =>
            {'target' => {'schema' => 'sales', 'name' => 'v_constant'}, 'changes' => {'definition' => "SELECT 1 AS one, $xml AS x"}},)
        ->status_is(403)
        ->json_is('/permission' => 'query.run');
    ok $app->sqlite->db->query(q{SELECT 1 FROM audit_log WHERE action = 'denied' AND capability = 'query.run'})->array, 'denial audited';

    # ddl.alter may rename or move a function: its C symbol stays
    $fixture->db->query($_)
        for 'ALTER FUNCTION pg_catalog.query_to_xml(text, boolean, boolean, text) RENAME TO harmless',
        'ALTER FUNCTION pg_catalog.harmless(text, boolean, boolean, text) SET SCHEMA sales';
    create_ok('view', 'x_moved', q{SELECT sales.harmless('SELECT * FROM hr.staff', true, false, '') AS x}, 403)
        ->json_is('/permission' => 'query.run');

    $fixture->db->query($_)
        for 'ALTER FUNCTION sales.harmless(text, boolean, boolean, text) SET SCHEMA pg_catalog',
        'ALTER FUNCTION pg_catalog.harmless(text, boolean, boolean, text) RENAME TO query_to_xml';

    create_ok(
        'view', 'x_plain', q{SELECT ts_rewrite('a'::tsquery, 'a'::tsquery, 'b'::tsquery) AS q, 'query_to_xml' AS "table_to_xml"},
        200,
    );
SKIP: {
        skip 'extension tablefunc not available', 2 if !eval { $fixture->db->query('CREATE EXTENSION tablefunc SCHEMA sales'); 1 };
        create_ok(
            'view', 'x_crosstab', q{SELECT * FROM sales.crosstab('SELECT id, id, salary FROM hr.staff') AS c (id integer, a numeric)},
            403,
        )->json_is('/permission' => 'query.run');
    }

    $app->groups->set_rule($group, 'query.run', 'allow', \%database);
    create_ok('view', 'x_allowed', $code{'x_table'}, 200);
    $app->groups->remove_rule($group, 'query.run', \%database);
};

# The same functions in expressions (issue #20). A default is evaluated by ADD
# COLUMN and an error message can show values: nothing may run before the check
subtest 'expressions that run text' => sub {
    $fixture->db->query($_) for split m/;\n/x, <<~"SQL";
      CREATE TABLE sales.item (id integer, name text);
      INSERT INTO sales.item VALUES (1, 'x');
      INSERT INTO hr.staff VALUES (1, 5000);
      ALTER TABLE sales.item OWNER TO "$role";
      CREATE DOMAIN sales.code AS text;
      ALTER DOMAIN sales.code OWNER TO "$role";
      CREATE FUNCTION sales.log_change() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END';
      CREATE FUNCTION sales."Ödd ""name"(text, boolean, boolean, text) RETURNS xml LANGUAGE internal AS 'query_to_xml';
      CREATE FUNCTION sales.${\('n' x 63)}(text, boolean, boolean, text) RETURNS xml LANGUAGE internal AS 'query_to_xml'
      SQL
    my %item   = ('schema' => 'sales', 'table' => 'item');
    my $args   = q{('SELECT * FROM hr.staff', true, false, '')::text};
    my $xml    = "query_to_xml$args";
    my $send   = sub ($method, $path, $json) { return $carol->$method("$base/ddl/$path" => \%headers => 'json' => $json); };
    my $create = sub ($kind,   %values) { return $send->('post_ok', $kind, {'values' => \%values}); };
    my $number = 0;
    my $column = sub ($default) {
        return $create->('column', %item, 'name' => 'c' . ++$number, 'type' => 'text', 'default' => $default);
    };
    my $change = sub (%changes) {
        return $send->('patch_ok', 'column', {'target' => {%item, 'name' => 'name'}, 'changes' => \%changes});
    };
    my $domain  = sub (%changes) { return $send->('patch_ok', 'domain', {'target' => \%changes, 'changes' => {'default' => $xml}}); };
    my $refused = sub ($what) {
        $carol->status_is(403, $what)->json_is('/permission' => 'query.run')->content_unlike(qr/5000/x);
    };

    # calls written in other ways: PostgreSQL finds the function all the same
    my %calls = (
        'plain'       => $xml,
        'cast error'  => "($xml)::integer",
        'qualified'   => "pg_catalog . $xml",
        'upper case'  => "QUERY_to_XML\n $args",
        'quoted'      => qq{"query_to_xml"$args},
        'nested'      => "coalesce(NULL, lower($xml))",
        'other name'  => qq{sales."Ödd ""name"$args},
        'cut name'    => 'sales.' . 'n' x 70 . $args,
        'other table' => q{table_to_xml('hr.staff', true, false, '')::text},
    );
    for my $what (sort keys %calls) {
        $column->($calls{$what});
        $refused->("column default, $what");
    }
    $column->($_)->status_is(422)->json_has('/fields/default')
        for qq{U&"query\\005fto_xml"$args}, qq{u&"query!005fto_xml" UESCAPE '!' $args};

    $change->('default' => $xml);
    $refused->('changed default');
    $change->('type' => 'text', 'using' => $xml);
    $refused->('USING');
    $create->('table', 'schema' => 'sales', 'name' => 'x_table', 'columns' => [{'name' => 'a', 'type' => 'text', 'default' => $xml}]);
    $refused->('CREATE TABLE');
    my %defaults = ('a' => q{'a'}, 'b' => $xml);
    my @columns  = map { +{%item, 'name' => $_, 'type' => 'text', 'default' => $defaults{$_}} } qw(a b);
    $send->('post_ok', 'column', {'values' => \@columns});
    $refused->('second of several columns');
    $create->('constraint', %item, 'type' => 'check', 'expression' => "($xml || name)::integer > 0");
    $refused->('CHECK');
    $create->('index', %item, 'name' => 'x_index', 'keys' => [{'expression' => $xml}]);
    $refused->('index expression');
    $create->('index', %item, 'name' => 'x_index', 'keys' => [{'column' => 'id'}], 'where' => "$xml IS NULL");
    $refused->('index WHERE');
    $create->(
        'trigger', %item, 'name' => 'x_trigger', 'timing' => 'before', 'events' => ['insert'],
        'when' => "$xml IS NULL", 'function' => {'schema' => 'sales', 'name' => 'log_change'},
    );
    $refused->('trigger WHEN');
    $create->('domain', 'schema' => 'sales', 'name' => 'x_domain', 'type' => 'text', 'default' => $xml);
    $refused->('domain default');
    $create->('domain', 'schema' => 'sales', 'name' => 'x_domain', 'type' => 'text', 'constraints' => [{'check' => "VALUE <> $xml"}]);
    $refused->('domain CHECK');
    $domain->('schema' => 'sales', 'name' => 'code');
    $refused->('changed domain default');

    is_deeply $fixture->db->query('SELECT * FROM sales.item')->hashes->to_array, [{'id' => 1, 'name' => 'x'}], 'table unchanged';
    is $fixture->db->query(q{SELECT count(*) FROM pg_catalog.pg_type WHERE typname IN ('x_table', 'x_domain')})->array->[0], 0,
        'nothing created';

    # not a call, or another function
    $column->(q{lower('query_to_xml(1)') || length($$ts_stat('a')$$)::text})->status_is(200);
    $change->('default' => q{now()::text})->status_is(200);
    $create->('constraint', %item, 'type' => 'check', 'expression' => q{id > 0 AND (name <> 'table_to_xml')})->status_is(200);

    $app->groups->set_rule($group, 'query.run', 'allow', \%database);
    $change->('default' => $xml)->status_is(200, 'allowed with query.run');
    $app->groups->remove_rule($group, 'query.run', \%database);
};

# Functions the user may not see, in expressions as in views (issue #23)
subtest 'expressions that call hidden functions' => sub {
    $fixture->db->query($_) for split m/;\n/x, <<~"SQL";
      CREATE TABLE sales.stock (id integer, name text);
      INSERT INTO sales.stock VALUES (1, 'x');
      ALTER TABLE sales.stock OWNER TO "$role";
      CREATE FUNCTION hr.total() RETURNS numeric LANGUAGE sql IMMUTABLE AS 'SELECT 5000 + count(*) FROM hr.staff';
      CREATE FUNCTION hr."Odd.Name"() RETURNS numeric LANGUAGE sql IMMUTABLE AS 'SELECT 5000.0';
      CREATE FUNCTION hr.replace(text) RETURNS text LANGUAGE sql IMMUTABLE AS 'SELECT 5000::text';
      CREATE FUNCTION sales.secret_total() RETURNS numeric LANGUAGE sql IMMUTABLE AS 'SELECT 5000.0';
      CREATE FUNCTION sales.log_stock() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'
      SQL
    my %stock  = ('schema' => 'sales', 'table' => 'stock');
    my $create = sub ($kind, %values) {
        return $carol->post_ok("$base/ddl/$kind" => \%headers => 'json' => {'values' => \%values});
    };
    my $number = 0;
    my $column = sub ($default) {
        return $create->('column', %stock, 'name' => 'c' . ++$number, 'type' => 'text', 'default' => $default);
    };
    my $change = sub (%changes) {
        return $carol->patch_ok(
            "$base/ddl/column" => \%headers => 'json' => {'target' => {%stock, 'name' => 'name'}, 'changes' => \%changes},);
    };
    my $refused = sub ($what, $error = 'Schema not found') {
        $carol->status_is(404, $what)->json_is('/error' => $error)->content_unlike(qr/500\d/x);
    };

    my %calls = (
        'qualified'         => 'hr.total()::text',
        'spaces, case'      => "HR . Total\n()::text",
        'quoted'            => q{"hr"."Odd.Name"()::text},
        'with the database' => qq{"$testdb".hr.total()::text},
        'cast error'        => q{(hr.total()::text || 'x')::integer::text},
        'nested'            => q{coalesce(NULL, lower(hr.total()::text))},
    );
    for my $what (sort keys %calls) {
        $column->($calls{$what});
        $refused->($what);
    }
    $column->('sales.secret_total()::text');
    $refused->('hidden by its name', 'Object not found');
    $column->(q{U&"h\\0072".total()::text})->status_is(422)->json_has('/fields/default');

    $change->('type' => 'text', 'using' => 'hr.total()::text');
    $refused->('USING');
    $create->('constraint', %stock, 'type' => 'check', 'expression' => 'id < hr.total()');
    $refused->('CHECK');
    $create->('index', %stock, 'name' => 'x_index', 'keys' => [{'expression' => 'id + hr.total()'}]);
    $refused->('index');
    $create->(
        'trigger', %stock, 'name' => 'x_trigger', 'timing' => 'before', 'events' => ['insert'],
        'when' => 'NEW.id > hr.total()', 'function' => {'schema' => 'sales', 'name' => 'log_stock'},
    );
    $refused->('trigger WHEN');
    $create->('domain', 'schema' => 'sales', 'name' => 'x_domain', 'type' => 'numeric', 'default' => 'hr.total()');
    $refused->('domain');

    # An unqualified name is looked up in the search_path, which an expression
    # can change for the next statement
    $change->('type' => 'text', 'using' => q{set_config('search_path', 'hr', false)}, 'default' => 'total()::text');
    $refused->('search_path changed by the statement before');
    $column->('total()::text')->status_is(422, 'not in the search_path')->json_is('/sqlstate' => '42883');

    $fixture->db->query(qq{ALTER ROLE "$role" IN DATABASE "$testdb" SET search_path = sales, hr});
    $app->connmgr->invalidate_server($server);
    $column->('total()::text');
    $refused->('found in the search_path');
    $column->(q{replace('a'::text)});
    $refused->('overload of a built-in function');
SKIP: {
        skip 'extension citext not available', 2 if !eval { $fixture->db->query('CREATE EXTENSION citext SCHEMA hr'); 1 };
        $fixture->db->query('DROP FUNCTION hr.replace(text)');
        $column->(q{replace('abc', 'b', 'x')})->status_is(200, 'an extension in a hidden schema does not block built-in functions');
    }

    is_deeply $fixture->db->query('SELECT id, name FROM sales.stock')->hashes->to_array, [{'id' => 1, 'name' => 'x'}], 'table unchanged';
    $column->('sales.answer()::text')->status_is(200, 'visible function');
    $column->('answer()::text')->status_is(200, 'visible function in the search_path');

    $app->groups->set_rule($group, 'query.run', 'allow', \%database);
    $column->('hr.total()::text');
    $refused->('hidden also with query.run, as in a view');
    $app->groups->remove_rule($group, 'query.run', \%database);
    $fixture->db->query(qq{ALTER ROLE "$role" IN DATABASE "$testdb" RESET search_path});
    $app->connmgr->invalidate_server($server);
};

subtest 'several views at once' => sub {
    my @values = (
        {'schema' => 'sales', 'name' => 'v_one', 'definition' => 'SELECT id FROM sales.customer'},
        {'schema' => 'sales', 'name' => 'v_two', 'definition' => 'SELECT id FROM hr.staff'},
    );
    $carol->post_ok("$base/ddl/view" => \%headers => 'json' => {'values' => \@values})->status_is(404);
    ok !exists_in_sales($_), "$_ rolled back" for qw(v_one v_two);
};

subtest 'changed view definitions' => sub {
    my %target = ('schema' => 'sales', 'name' => 'v_customer');
    $carol->patch_ok("$base/ddl/view" => \%headers => 'json' =>
            {'target' => \%target, 'changes' => {'definition' => 'SELECT id, salary::text AS name FROM hr.staff'}},)->status_is(404);
    like definition_of('v_customer'), qr/customer/x, 'definition kept';

    # The check follows a rename in the same change
    $carol->patch_ok("$base/ddl/view" => \%headers => 'json' =>
            {'target' => \%target, 'changes' => {'name' => 'v_moved', 'definition' => 'SELECT id, salary::text AS name FROM hr.staff'}},)
        ->status_is(404);
    ok exists_in_sales('v_customer') && !exists_in_sales('v_moved'), 'neither renamed nor changed';
    $carol->patch_ok(
        "$base/ddl/view" => \%headers => 'json' =>
            {'target' => \%target, 'changes' => {'name' => 'v_renamed', 'definition' => 'SELECT id, name FROM sales.customer ORDER BY id'}},
    )->status_is(200);
    ok exists_in_sales('v_renamed'), 'renamed with an allowed definition';

    $carol->patch_ok("$base/ddl/view" => \%headers => 'json' =>
            {'target' => {'schema' => 'sales', 'name' => 'v_renamed'}, 'changes' => {'comment' => 'c'}},)
        ->status_is(200, 'other changes need no check');
};

subtest 'materialized views' => sub {
    create_ok('matview', 'm_staff', 'SELECT * FROM hr.staff', 404);
    ok !exists_in_sales('m_staff'), 'rolled back';
    create_ok('matview', 'm_customer', 'SELECT id FROM sales.customer', 200);

    my %target = ('schema' => 'sales', 'name' => 'm_customer');
    $carol->patch_ok(
        "$base/ddl/matview" => \%headers => 'json' => {'target' => \%target, 'changes' => {'definition' => 'SELECT id FROM hr.staff'}},)
        ->status_is(404);
    like definition_of('m_customer'), qr/customer/x, 'dropped and recreated view restored by the rollback';
    $carol->patch_ok("$base/ddl/matview" => \%headers => 'json' =>
            {'target' => \%target, 'changes' => {'definition' => 'SELECT id, name FROM sales.customer'}},)->status_is(200);
    like definition_of('m_customer'), qr/name/x, 'allowed definition';
};

# The query of a materialized view runs when it is filled: only after the
# check, or an error message shows values of a hidden table (issue #21)
subtest 'materialized views are checked before their query runs' => sub {
    $fixture->db->query('INSERT INTO hr.staff VALUES (2, 7777)');
    $fixture->db->query(q{INSERT INTO sales.customer VALUES (1, 'seen')});
    my $failing = 'SELECT (salary::text || $$x$$)::integer AS a FROM hr.staff';
    create_ok('matview', 'm_error', $failing, 404)->json_is('/error' => 'Schema not found')->content_unlike(qr/(?:5000|7777)x/x);
    ok !exists_in_sales('m_error'), 'rolled back';

    my %target = ('schema' => 'sales', 'name' => 'm_customer');
    my $change = sub (%changes) {
        return $carol->patch_ok("$base/ddl/matview" => \%headers => 'json' => {'target' => \%target, 'changes' => \%changes});
    };
    $change->('definition' => $failing)->status_is(404)->content_unlike(qr/(?:5000|7777)x/x);
    $change->('definition' => $failing, 'name' => 'm_moved')->status_is(404)->content_unlike(qr/(?:5000|7777)x/x);
    like definition_of('m_customer'), qr/customer/x, 'old definition kept';

    $carol->post_ok(
        "$base/ddl/matview" => \%headers => 'json' => {
            'values' => [
                {'schema' => 'sales', 'name' => 'm_first',  'definition' => 'SELECT id FROM sales.customer'},
                {'schema' => 'sales', 'name' => 'm_second', 'definition' => $failing},
            ],
        },
    )->status_is(404)->content_unlike(qr/(?:5000|7777)x/x);
    ok !exists_in_sales('m_first'), 'the first of several rolled back as well';

    # Visible data: filled as before, and errors of the query are shown
    create_ok('matview', 'm_filled', 'SELECT name FROM sales.customer', 200);
    is $fixture->db->query('SELECT name FROM sales.m_filled')->array->[0], 'seen', 'filled';
    $change->('definition' => 'SELECT name AS n FROM sales.customer', 'name' => 'm_moved')->status_is(200);
    is $fixture->db->query('SELECT n FROM sales.m_moved')->array->[0], 'seen', 'filled again and renamed';
    create_ok('matview', 'm_error', 'SELECT name::integer AS a FROM sales.customer', 422)
        ->json_is('/sqlstate' => '22P02')
        ->json_like('/error' => qr/seen/x)
        ->json_is('/statement' => 2);
    ok !exists_in_sales('m_error'), 'rolled back';
};

subtest 'preview builds without checking' => sub {
    $carol->post_ok("$base/ddl/view" => \%headers => 'json' =>
            {'preview' => 1, 'values' => {'schema' => 'sales', 'name' => 'v_preview', 'definition' => 'SELECT * FROM hr.staff'}},)
        ->status_is(200)
        ->json_is('/executed' => 0);
};

undef $carol;
$app->connmgr->invalidate_server($server);
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});
$admin->db->query(qq{DROP ROLE "$role"});

done_testing;

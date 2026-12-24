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
  CREATE TYPE public.mood AS ENUM ('ok', 'bad');
  CREATE SCHEMA other;
  SQL

my $table = "$db_url/ddl/table";

sub sql_rows ($sql) {
    return $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => $sql})->tx->res->json('/rows');
}

sub columns_of ($schema, $name) {
    return {map { $_->[0] => $_->[1] } @{sql_rows(<<~"SQL")}};
      SELECT attname, format_type(atttypid, atttypmod) || CASE WHEN attnotnull THEN ' NOT NULL' ELSE '' END
             || CASE WHEN attidentity <> '' THEN ' IDENTITY' ELSE '' END
        FROM pg_attribute WHERE attrelid = format('%I.%I', '$schema', '$name')::regclass AND attnum > 0 AND NOT attisdropped
      SQL
}

subtest 'options' => sub {
    $alice->get_ok("$table/options")->status_is(200);
    my $options = $alice->tx->res->json;
    ok scalar(grep { $_ eq 'public' } @{$options->{'schemas'}}), 'schema public';
    ok scalar(grep { $_ eq 'integer' } @{$options->{'types'}}),  'common type';
    ok scalar(grep { $_ eq 'mood' } @{$options->{'types'}}),     'user defined enum';
    is_deeply $options->{'partition_methods'}, ['range', 'list', 'hash'], 'partition methods';
};

my %create = (
    'schema'  => 'public',
    'name'    => 'Orders "1"',
    'comment' => q{it's a table},
    'columns' => [
        {'name' => 'id',    'type' => 'bigint',      'identity' => 'by_default', 'primary_key' => \1},
        {'name' => 'code',  'type' => 'varchar(20)', 'not_null' => \1},
        {'name' => 'price', 'type' => 'numeric',     'length'   => '10, 2', 'default' => '0'},
        {'name' => 'tags',  'type' => 'int[]'},
        {'name' => 'at',    'type' => 'timestamptz', 'length'  => '3',     'default' => 'now()'},
        {'name' => 'mood',  'type' => 'mood',        'default' => q{'ok'}, 'comment' => 'How it went'},
    ],
);

subtest 'create' => sub {
    $alice->post_ok($table => $alice_headers => 'json' => {'values' => \%create, 'preview' => 1})
        ->status_is(200)
        ->json_is('/executed' => 0)
        ->json_like('/sql/0' => qr/"at"\ timestamp\(3\)\ with\ time\ zone\ DEFAULT\ \(now\(\)\)/x)
        ->json_like('/sql/0' => qr/"tags"\ integer\[\]/x)
        ->json_like('/sql/0' => qr/"mood"\ mood\ DEFAULT\ \('ok'\)/x);
    $alice->post_ok($table => $alice_headers => 'json' => {'values' => \%create})->status_is(200)->json_is('/executed' => 1);
    is_deeply columns_of('public', 'Orders "1"'),
        {
        'id'    => 'bigint NOT NULL IDENTITY',
        'code'  => 'character varying(20) NOT NULL',
        'price' => 'numeric(10,2)',
        'tags'  => 'integer[]',
        'at'    => 'timestamp(3) with time zone',
        'mood'  => 'mood',
        },
        'columns as defined';
    $alice->get_ok("$table?schema=public&name=" . url_escape('Orders "1"'))
        ->status_is(200)
        ->json_is('/comment'  => q{it's a table})
        ->json_is('/unlogged' => 0)
        ->json_is('/relkind'  => 'r');
    is sql_rows(q{SELECT col_description('public."Orders ""1"""'::regclass, 6)})->[0][0], 'How it went', 'column comment';

    $alice->post_ok($table => $alice_headers => 'json' => {'values' => \%create})->status_is(422)->json_is('/sqlstate' => '42P07');
};

subtest 'invalid input' => sub {
    my sub create_ok (@columns) {
        return $alice->post_ok(
            $table => $alice_headers => 'json' => {'values' => {'schema' => 'public', 'name' => 'bad', 'columns' => \@columns}},);
    }
    create_ok({'name' => 'a', 'type' => 'no_such_type'})->status_is(422)->json_is('/fields/columns.0.type' => 'is not a known type');
    create_ok({'name' => 'a', 'type' => 'int); DROP TABLE x; --'})->status_is(422)->json_has('/fields/columns.0.type');
    create_ok({'name' => 'a', 'type' => 'nope', '_sql_type' => 'integer'})->status_is(422)->json_has(
        '/fields/columns.0.type',
        'client cannot inject a resolved type',
    );
    create_ok({'name' => 'a', 'type' => 'int', 'default' => '1); DROP TABLE x; --'})->status_is(422)->json_has('/fields/columns.0.default');
    create_ok({'name' => 'a', 'type' => 'int', 'default' => q{'x'}})->status_is(422)->json_is('/sqlstate' => '22P02');
    is sql_rows(q{SELECT to_regclass('public.bad') IS NULL})->[0][0], 1, 'nothing created';
};

subtest 'partitioned and unlogged' => sub {
    my %values = (
        'schema'  => 'public', 'name' => 'events', 'partition' => {'method' => 'range', 'columns' => ['at']},
        'columns' => [{'name' => 'id', 'type' => 'int', 'primary_key' => \1}, {'name' => 'at', 'type' => 'date', 'primary_key' => \1}],
    );
    $alice->post_ok($table => $alice_headers => 'json' => {'values' => \%values})->status_is(200);
    $alice->get_ok("$table?schema=public&name=events")->json_is('/relkind' => 'p')->json_is('/partition_key' => 'RANGE (at)');

    $values{'name'}                      = 'events_bad';
    $values{'comment'}                   = 'never';
    $values{'columns'}[1]{'primary_key'} = \0;
    $alice->post_ok($table => $alice_headers => 'json' => {'values' => \%values})
        ->status_is(422)
        ->json_is('/statement' => 1)
        ->json_has('/detail');
    is sql_rows(q{SELECT to_regclass('public.events_bad') IS NULL})->[0][0], 1, 'transaction rolled back';

    $alice->post_ok(
        $table => $alice_headers => 'json' => {'values' => {'schema' => 'public', 'name' => 'scratch', 'unlogged' => \1, 'columns' => []}},)
        ->status_is(200)
        ->json_is('/sql' => ['CREATE UNLOGGED TABLE "public"."scratch" ()']);
};

subtest 'alter' => sub {
    $alice->patch_ok(
        $table => $alice_headers => 'json' => {
            'target'  => {'schema' => 'public', 'name'   => 'Orders "1"'},
            'changes' => {'name'   => 'orders', 'schema' => 'other', 'comment' => undef},
        },
    )->status_is(200)->json_is(
        '/sql' => [
            'COMMENT ON TABLE "public"."Orders ""1""" IS NULL',
            'ALTER TABLE "public"."Orders ""1""" RENAME TO "orders"',
            'ALTER TABLE "public"."orders" SET SCHEMA "other"',
        ],
    );
    $alice->get_ok("$table?schema=other&name=orders")->status_is(200)->json_is('/comment' => undef);
    $alice->patch_ok(
        $table => $alice_headers => 'json' => {'target' => {'schema' => 'other', 'name' => 'orders'}, 'changes' => {'schema' => 'gone'}},)
        ->status_is(422)
        ->json_is('/sqlstate' => '3F000');
};

subtest 'dependencies, truncate, drop' => sub {
    sql_rows(<<~'SQL');
      INSERT INTO other.orders (code) VALUES ('a'), ('b');
      CREATE TABLE public.line (order_id bigint REFERENCES other.orders (id));
      CREATE VIEW public.order_codes AS SELECT code FROM other.orders;
      SQL
    $alice->get_ok("$table?schema=other&name=orders")
        ->status_is(200)
        ->json_is('/dependent_views'          => ['order_codes'])
        ->json_is('/referencing_foreign_keys' => ['line (line_order_id_fkey)']);

    my $target = {'schema' => 'other', 'name' => 'orders'};
    $alice->post_ok("$table/action/truncate" => $alice_headers => 'json' => {'target' => $target})
        ->status_is(422)
        ->json_is('/sqlstate' => '0A000');
    $alice->post_ok("$table/action/truncate" => $alice_headers => 'json' =>
            {'target' => $target, 'options' => {'restart_identity' => \1, 'cascade' => \1}},)
        ->status_is(200)
        ->json_is('/sql' => ['TRUNCATE TABLE "other"."orders" RESTART IDENTITY CASCADE']);
    sql_rows(q{INSERT INTO other.orders (code) VALUES ('c')});
    is sql_rows('SELECT id FROM other.orders')->[0][0], 1, 'identity restarted';

    $alice->delete_ok($table => $alice_headers => 'json' => {'target' => $target})->status_is(422)->json_is('/sqlstate' => '2BP01');
    $alice->delete_ok($table => $alice_headers => 'json' => {'target' => $target, 'cascade' => 1})->status_is(200);
    is sql_rows(q{SELECT to_regclass('public.order_codes') IS NULL})->[0][0], 1, 'dependent view dropped by CASCADE';
};

subtest 'copy' => sub {
    sql_rows(<<~'SQL');
      CREATE TABLE public.parent (id serial PRIMARY KEY, code text UNIQUE NOT NULL);
      CREATE TABLE public.child (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, parent int REFERENCES public.parent ON DELETE CASCADE,
        up bigint REFERENCES public.child, net numeric CHECK (net >= 0), gross numeric GENERATED ALWAYS AS (net * 2) STORED, note text DEFAULT 'x');
      CREATE INDEX child_net_idx ON public.child (net);
      COMMENT ON TABLE public.child IS 'Kinder';
      COMMENT ON COLUMN public.child.note IS 'Notiz';
      INSERT INTO public.parent (code) VALUES ('a'), ('b');
      INSERT INTO public.child (parent, net) VALUES (1, 10), (2, 20);
      UPDATE public.child SET up = 1 WHERE id = 2
      SQL
    my $source = {'schema' => 'public', 'name' => 'child'};

    $alice->post_ok(
        "$table/action/copy" => $alice_headers => 'json' => {
            'target' => $source, 'options' => {'name' => 'child_copy', 'foreign_keys' => \1, 'data' => \1}, 'preview' => \1,
        },
    )->status_is(200)->json_is('/executed' => 0);
    my $sql = join "\n", @{$alice->tx->res->json('/sql')};
    is index($sql, 'CREATE TABLE "public"."child_copy" (LIKE "public"."child" INCLUDING ALL)'), 0, 'LIKE ... INCLUDING ALL';
    ok index($sql, 'INSERT INTO "public"."child_copy" ("id", "parent", "up", "net", "note") OVERRIDING SYSTEM VALUE') >= 0,
        'rows without generated columns';
    like $sql, qr/REFERENCES\ "public"\."child_copy"\ \("id"\)/x, 'self reference points to the copy';
    is sql_rows(q{SELECT to_regclass('public.child_copy') IS NULL})->[0][0], 1, 'preview only';

    $alice->post_ok(
        "$table/action/copy" => $alice_headers => 'json' => {
            'target' => $source, 'options' => {'name' => 'child_copy', 'foreign_keys' => \1, 'data' => \1},
        },
    )->status_is(200)->json_is('/executed' => 1);
    is_deeply sql_rows('SELECT id, parent, up, net, gross, note FROM public.child_copy ORDER BY id'),
        [[1, 1, undef, 10, 20, 'x'], [2, 2, 1, 20, 40, 'x']], 'rows copied, generated column computed';
    sql_rows(q{INSERT INTO public.child_copy (parent, net) VALUES (1, 1)});
    is sql_rows('SELECT max(id) FROM public.child_copy')->[0][0], 3, 'identity continues after the copied rows';
    is_deeply sql_rows(<<~'SQL'), [['child_copy_parent_fkey', 'c'], ['child_copy_up_fkey', 'a']], 'foreign keys';
      SELECT conname, confdeltype FROM pg_constraint WHERE conrelid = 'public.child_copy'::regclass AND contype = 'f' ORDER BY 1
      SQL
    is sql_rows(q{SELECT confrelid::regclass::text FROM pg_constraint WHERE conname = 'child_copy_up_fkey'})->[0][0], 'child_copy',
        'self reference';
    is sql_rows(q{SELECT count(*) FROM pg_indexes WHERE tablename = 'child_copy'})->[0][0],    2,        'primary key and index';
    is sql_rows(q{SELECT obj_description('public.child_copy'::regclass, 'pg_class')})->[0][0], 'Kinder', 'table comment';
    is sql_rows(q{SELECT col_description('public.child_copy'::regclass, 6)})->[0][0],          'Notiz',  'column comment';
    $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => 'INSERT INTO public.child_copy (parent, net) VALUES (1, -1)'})
        ->status_is(422);

    # serial: an own sequence instead of the source's
    $alice->post_ok(
        "$table/action/copy" => $alice_headers => 'json' => {
            'target' => {'schema' => 'public', 'name' => 'parent'}, 'options' => {'schema' => 'other', 'name' => 'parent', 'data' => \1},
        },
    )->status_is(200);
    is sql_rows(q{SELECT pg_get_serial_sequence('other.parent', 'id')})->[0][0], 'other.parent_id_seq', 'own sequence';
    sql_rows(q{INSERT INTO other.parent (code) VALUES ('c')});
    is_deeply sql_rows('SELECT id, code FROM other.parent ORDER BY id'), [[1, 'a'], [2, 'b'], [3, 'c']], 'sequence set after the rows';
    is sql_rows(q{SELECT last_value FROM public.parent_id_seq})->[0][0], 2, 'source sequence untouched';

    $alice->post_ok("$table/action/copy" => $alice_headers => 'json' => {'target' => $source, 'options' => {'name' => 'child_bare'}})
        ->status_is(200);
    is sql_rows('SELECT count(*) FROM public.child_bare')->[0][0], 0, 'structure only';
    is sql_rows(q{SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.child_bare'::regclass AND contype = 'f'})->[0][0], 0,
        'no foreign keys';

    $alice->post_ok("$table/action/copy" => $alice_headers => 'json' => {'target' => $source, 'options' => {'name' => 'child'}})
        ->status_is(422)
        ->json_has('/fields/name');
    $alice->post_ok("$table/action/copy" => $alice_headers => 'json' => {'target' => $source, 'options' => {}})
        ->status_is(422)
        ->json_has('/fields/name');
    $alice->post_ok("$table/action/copy" => $alice_headers => 'json' =>
            {'target' => {'schema' => 'public', 'name' => 'nope'}, 'options' => {'name' => 'x'}},)->status_is(404);
    $alice->post_ok("$table/action/copy" => $alice_headers => 'json' => {'target' => $source, 'options' => {'name' => 'child_copy'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42P07');
    $alice->post_ok(
        "$table/action/copy" => $alice_headers => 'json' => {'target' => $source, 'options' => {'name' => 'child_x', '_source' => {}}},)
        ->status_is(200, 'a client _source is ignored');
};

subtest 'copy with restricted rights' => sub {
    my ($server) = $db_url =~ m{/connections/(\d+)/}x;
    my $group = $app->groups->add('Copies');
    $app->servers->assign($server, $group, $app->server_credentials->default_of($server)->{'id'});
    $app->groups->add_member($group, $app->users->add('carol', $app->passwords->hash('carol-password-123')));
    my $allow = sub ($capability, %scope) {
        $app->groups->set_rule($group, $capability, 'allow', {'server_id' => $server, 'dbname' => $testdb, %scope});
    };
    $allow->('tree.browse');
    $allow->('ddl.action', 'schema' => 'public');
    my ($carol, $carol_headers) = login('carol');
    my $copy = sub (%options) {
        return $carol->post_ok("$table/action/copy" => $carol_headers => 'json' =>
                {'target' => {'schema' => 'public', 'name' => 'child'}, 'options' => {'name' => 'carols', %options}},);
    };
    my $exists = sub ($name) { sql_rows("SELECT to_regclass('$name') IS NOT NULL")->[0][0] };

    $copy->()->status_is(403)->json_is('/permission' => 'ddl.create');
    $allow->('ddl.create', 'schema' => 'other');
    $copy->()->status_is(403, 'ddl.create on another schema does not count')->json_is('/permission' => 'ddl.create');
    $copy->('schema' => 'other', 'data' => \1)->status_is(403)->json_is('/permission' => 'data.read');
    ok !$exists->('public.carols') && !$exists->('other.carols'), 'nothing created';

    $copy->('schema' => 'other')->status_is(200);
    is sql_rows('SELECT count(*) FROM other.carols')->[0][0], 0, 'structure only';
    $allow->('data.read', 'schema' => 'public', 'object' => 'child');
    $copy->('schema' => 'other', 'name' => 'carols_rows', 'data' => \1)->status_is(200);
    is sql_rows('SELECT count(*) FROM other.carols_rows')->[0][0], 2, 'with data.read on the source also the rows';
};

subtest 'drop several tables' => sub {
    $alice->delete_ok(
        $table => $alice_headers => 'json' => {
            'target'  => {'tables' => [{'schema' => 'public', 'name' => 'parent'}, {'schema' => 'public', 'name' => 'child_x'}]},
            'preview' => \1,
        },
    )->status_is(200)->json_is('/sql' => ['DROP TABLE "public"."parent", "public"."child_x"']);
    $alice->delete_ok($table => $alice_headers => 'json' => {'target' => {'tables' => [{'schema' => 'public', 'name' => 'parent'}]}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01');
    $alice->delete_ok(
        $table => $alice_headers => 'json' => {
            'target' => {'tables' => [map { +{'schema' => 'public', 'name' => $_} } qw(parent child child_copy child_bare child_x)]},
        },
    )->status_is(200, 'foreign keys between the dropped tables need no CASCADE');
    is sql_rows(
        q{SELECT count(*) FROM pg_class WHERE relname IN ('parent', 'child', 'child_copy') AND relnamespace = 'public'::regnamespace})
        ->[0][0], 0,
        'dropped';
    $alice->delete_ok($table => $alice_headers => 'json' => {'target' => {'tables' => []}})->status_is(422)->json_has('/fields/tables');
    $alice->delete_ok($table => $alice_headers => 'json' => {'target' => {'tables' => [{'schema' => 'public'}]}})
        ->status_is(422)
        ->json_has('/fields/name');
};

subtest 'not a table, unknown action, access' => sub {
    sql_rows('CREATE VIEW public.v AS SELECT 1 AS x');
    $alice->get_ok("$table?schema=public&name=v")->status_is(404)->json_is('/error' => 'Table not found');
    $alice->post_ok("$table/action/vacuum" => $alice_headers => 'json' => {'target' => {'schema' => 'public', 'name' => 'events'}})
        ->status_is(404);
    $alice->post_ok("$db_url/ddl/schema/action/truncate" => $alice_headers => 'json' => {'target' => {'name' => 'public'}})->status_is(404);
    $alice->post_ok("$table/action/truncate" => 'json' => {'target' => {'schema' => 'public', 'name' => 'events'}})->status_is(403);
    $bob->post_ok($table => $bob_headers => 'json' => {'values' => {'schema' => 'public', 'name' => 'bobs'}})->status_is(404);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

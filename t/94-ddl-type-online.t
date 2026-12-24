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

sub rows_of ($sql) {
    return $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => $sql})->tx->res->json('/rows');
}
rows_of(q{CREATE SCHEMA other});
my $type   = "$db_url/ddl/type";
my $domain = "$db_url/ddl/domain";
my $mood   = {'schema' => 'public', 'name' => 'mood'};
my $point  = {'schema' => 'public', 'name' => 'point2'};
my $pos    = {'schema' => 'public', 'name' => 'posint'};

subtest 'create' => sub {
    $alice->post_ok($type => $alice_headers => 'json' =>
            {'values' => {'kind' => 'enum', 'schema' => 'public', 'name' => 'mood', 'values' => [qw(sad ok)], 'comment' => 'feelings'}},)
        ->status_is(200)
        ->json_is('/sql' => [q{CREATE TYPE "public"."mood" AS ENUM ('sad', 'ok')}, q{COMMENT ON TYPE "public"."mood" IS 'feelings'}]);
    $alice->post_ok(
        $type => $alice_headers => 'json' => {
            'values' => {
                'kind'       => 'composite', 'schema' => 'public', 'name' => 'point2',
                'attributes' => [
                    {'name' => 'x', 'type' => 'int4'}, {'name' => 'label', 'type' => 'varchar', 'length' => '20'},
                    {'name' => 'm', 'type' => 'mood[]'},
                ],
            },
        },
        )
        ->status_is(200)
        ->json_is(
        '/sql/0' => qq{CREATE TYPE "public"."point2" AS (\n    "x" integer,\n    "label" character varying(20),\n    "m" mood[]\n)},);
    $alice->post_ok($type => $alice_headers => 'json' =>
            {'values' => {'kind' => 'range', 'schema' => 'public', 'name' => 'floatrange', 'subtype' => 'float8'}},)
        ->status_is(200)
        ->json_is('/sql' => ['CREATE TYPE "public"."floatrange" AS RANGE (SUBTYPE = double precision)']);
    $alice->post_ok(
        $domain => $alice_headers => 'json' => {
            'values' => {
                'schema'      => 'public', 'name' => 'posint', 'type' => 'int', 'default' => '1', 'not_null' => \1,
                'constraints' => [{'name' => 'positive', 'check' => 'VALUE > 0'}],
            },
        },
        )
        ->status_is(200)
        ->json_is('/sql' => ['CREATE DOMAIN "public"."posint" AS integer DEFAULT (1) NOT NULL CONSTRAINT "positive" CHECK (VALUE > 0)']);
    is rows_of(q{SELECT '[1.5,2)'::floatrange @> 1.7::float8})->[0][0], 1, 'range works';

    $alice->post_ok(
        $type => $alice_headers => 'json' => {
            'values' => {
                'kind'       => 'composite', 'schema' => 'public', 'name' => 'bad',
                'attributes' => [{'name' => 'x', 'type' => 'no_such_type'}],
            },
        },
    )->status_is(422)->json_has('/fields/attributes.0.type');
    $alice->post_ok($type => $alice_headers => 'json' =>
            {'values' => {'kind' => 'range', 'schema' => 'public', 'name' => 'bad', 'subtype' => 'int); DROP TABLE x; --'}},)
        ->status_is(422)
        ->json_has('/fields/subtype');
    $alice->post_ok($domain => $alice_headers => 'json' => {'values' => {'schema' => 'public', 'name' => 'bad', 'type' => 'nope'}})
        ->status_is(422)
        ->json_has('/fields/type');
    $alice->post_ok($domain => $alice_headers => 'json' =>
            {'values' => {'schema' => 'public', 'name' => 'bad', 'type' => 'int', '_sql_type' => 'int; DROP TABLE x'}},)
        ->status_is(200, 'client _sql_type replaced')
        ->json_is('/sql' => ['CREATE DOMAIN "public"."bad" AS integer']);
    rows_of('CREATE TABLE public.uses (id int, m mood, ms mood[], p posint, pt point2)');
};

subtest 'tree' => sub {
    $alice->get_ok("$db_url/schemas/public/types")->status_is(200);
    my %by_label = map { $_->{'label'} => $_ } @{$alice->tx->res->json};
    is_deeply [sort keys %by_label], [qw(bad floatrange mood point2 posint)], 'no arrays, multiranges or table row types';
    is $by_label{'mood'}{'type'}, 'type', 'enum is a type node';
    is_deeply $by_label{'mood'}{'metadata'}{'values'}, [qw(sad ok)], 'enum values';
    is $by_label{'point2'}{'metadata'}{'attributes'},    3,                  'attribute count';
    is $by_label{'floatrange'}{'metadata'}{'base_type'}, 'double precision', 'range subtype';
    is $by_label{'posint'}{'type'},                      'domain',           'domain node';
    is $by_label{'posint'}{'metadata'}{'base_type'},     'integer',          'base type';
    is $by_label{'posint'}{'metadata'}{'not_null'},      1,                  'not null';
};

subtest 'enum' => sub {
    $alice->post_ok(
        "$type/action/add_value" => $alice_headers => 'json' => {'target' => $mood, 'options' => {'value' => 'happy', 'after' => 'ok'}},)
        ->status_is(200)
        ->json_is('/sql' => [q{ALTER TYPE "public"."mood" ADD VALUE 'happy' AFTER 'ok'}]);
    $alice->post_ok(
        "$type/action/add_value" => $alice_headers => 'json' => {'target' => $mood, 'options' => {'value' => 'angry', 'before' => 'sad'}},)
        ->status_is(200);
    $alice->post_ok("$type/action/rename_value" => $alice_headers => 'json' =>
            {'target' => $mood, 'options' => {'value' => 'ok', 'new_value' => 'fine'}},)->status_is(200);
    $alice->get_ok("$type?schema=public&name=mood")
        ->status_is(200)
        ->json_is('/kind'       => 'enum')
        ->json_is('/values'     => [qw(angry sad fine happy)])
        ->json_is('/comment'    => 'feelings')
        ->json_is('/array_type' => 'mood[]');
    $alice->post_ok("$type/action/add_value" => $alice_headers => 'json' => {'target' => $mood, 'options' => {'value' => 'sad'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42710', 'value exists');
    $alice->post_ok(
        "$type/action/add_attribute" => $alice_headers => 'json' => {'target' => $mood, 'options' => {'name' => 'x', 'type' => 'int'}},)
        ->status_is(422)
        ->json_has('/fields/action');
};

subtest 'composite' => sub {
    $alice->post_ok("$type/action/add_attribute" => $alice_headers => 'json' =>
            {'target' => $point, 'options' => {'name' => 'y', 'type' => 'numeric', 'length' => '10,2'}},)
        ->status_is(200)
        ->json_is('/sql' => ['ALTER TYPE "public"."point2" ADD ATTRIBUTE "y" numeric(10,2)']);
    $alice->post_ok(
        "$type/action/add_attribute" => $alice_headers => 'json' => {'target' => $point, 'options' => {'name' => 'z', 'type' => 'nope'}},)
        ->status_is(422)
        ->json_has('/fields/type');
    $alice->post_ok("$type/action/rename_attribute" => $alice_headers => 'json' =>
            {'target' => $point, 'options' => {'name' => 'label', 'new_name' => 'caption'}},)->status_is(200);
    $alice->post_ok("$type/action/drop_attribute" => $alice_headers => 'json' => {'target' => $point, 'options' => {'name' => 'm'}})
        ->status_is(200);
    $alice->get_ok("$type?schema=public&name=point2")->status_is(200)->json_is('/kind' => 'composite')->json_is(
        '/attributes' => [
            {'name' => 'x',       'type' => 'integer',               'collation' => undef},
            {'name' => 'caption', 'type' => 'character varying(20)', 'collation' => undef},
            {'name' => 'y',       'type' => 'numeric(10,2)',         'collation' => undef},
        ],
    )->json_is('/columns' => ['public.uses.pt']);
    $alice->get_ok("$type?schema=public&name=floatrange")
        ->status_is(200)
        ->json_is('/kind'            => 'range')
        ->json_is('/subtype'         => 'double precision')
        ->json_is('/multirange_type' => 'floatmultirange');
};

subtest 'domain' => sub {
    $alice->get_ok("$domain?schema=public&name=posint")
        ->status_is(200)
        ->json_is('/kind'                     => 'domain')
        ->json_is('/base_type'                => 'integer')
        ->json_is('/default'                  => '1')
        ->json_is('/not_null'                 => 1)
        ->json_is('/constraints/0/name'       => 'positive')
        ->json_is('/constraints/0/definition' => 'CHECK (VALUE > 0)')
        ->json_is('/columns'                  => ['public.uses.p']);
    $alice->get_ok("$type?schema=public&name=posint")->status_is(404, 'a domain is no type of the type kind');
    $alice->get_ok("$domain?schema=public&name=mood")->status_is(404, 'an enum is no domain');
    $alice->get_ok("$type?schema=public&name=uses")->status_is(404, 'table row types are left out');

    rows_of('INSERT INTO public.uses (id, p) VALUES (1, 500)');
    $alice->post_ok("$domain/action/add_constraint" => $alice_headers => 'json' =>
            {'target' => $pos, 'options' => {'name' => 'small', 'check' => 'VALUE < 100'}},)
        ->status_is(422)
        ->json_is('/sqlstate' => '23514', 'existing value violates it');
    $alice->post_ok("$domain/action/add_constraint" => $alice_headers => 'json' =>
            {'target' => $pos, 'options' => {'name' => 'small', 'check' => 'VALUE < 100', 'not_valid' => \1}},)
        ->status_is(200)
        ->json_is('/sql' => ['ALTER DOMAIN "public"."posint" ADD CONSTRAINT "small" CHECK (VALUE < 100) NOT VALID']);
    $alice->get_ok("$domain?schema=public&name=posint")
        ->json_is('/constraints/1/name'      => 'small')
        ->json_is('/constraints/1/validated' => 0);
    $alice->post_ok(
        "$domain/action/validate_constraint" => $alice_headers => 'json' => {'target' => $pos, 'options' => {'name' => 'small'}},)
        ->status_is(422);
    rows_of('UPDATE public.uses SET p = 5');
    $alice->post_ok(
        "$domain/action/validate_constraint" => $alice_headers => 'json' => {'target' => $pos, 'options' => {'name' => 'small'}},)
        ->status_is(200);
    $alice->post_ok("$domain/action/rename_constraint" => $alice_headers => 'json' =>
            {'target' => $pos, 'options' => {'name' => 'small', 'new_name' => 'tiny'}},)->status_is(200);
    $alice->post_ok("$domain/action/drop_constraint" => $alice_headers => 'json' => {'target' => $pos, 'options' => {'name' => 'tiny'}})
        ->status_is(200);

    $alice->patch_ok($domain => $alice_headers => 'json' =>
            {'target' => $pos, 'changes' => {'default' => undef, 'not_null' => \0, 'comment' => 'positive'}},)->status_is(200)->json_is(
        '/sql' => [
            'ALTER DOMAIN "public"."posint" DROP DEFAULT', 'ALTER DOMAIN "public"."posint" DROP NOT NULL',
            q{COMMENT ON DOMAIN "public"."posint" IS 'positive'},
        ],
            );
    $alice->get_ok("$domain?schema=public&name=posint")
        ->json_is('/default'     => undef)
        ->json_is('/not_null'    => 0)
        ->json_is('/comment'     => 'positive')
        ->json_is('/constraints' => [{'name' => 'positive', 'definition' => 'CHECK (VALUE > 0)', 'validated' => 1, 'comment' => undef}]);
};

subtest 'rename, move, owner' => sub {
    $alice->patch_ok($type => $alice_headers => 'json' =>
            {'target' => $mood, 'changes' => {'name' => 'feeling', 'schema' => 'other', 'owner' => $url->username // $ENV{'USER'}}},)
        ->status_is(200)
        ->json_is('/sql/1' => 'ALTER TYPE "public"."mood" RENAME TO "feeling"')
        ->json_is('/sql/2' => 'ALTER TYPE "public"."feeling" SET SCHEMA "other"');
    is rows_of(q{SELECT 'sad'::other.feeling::text})->[0][0], 'sad', 'renamed and moved';
    $alice->patch_ok($domain => $alice_headers => 'json' => {'target' => $pos, 'changes' => {'name' => 'positive_int'}})
        ->status_is(200)
        ->json_is('/sql' => ['ALTER DOMAIN "public"."posint" RENAME TO "positive_int"']);
    $alice->patch_ok(
        $type => $alice_headers => 'json' => {'target' => {'schema' => 'public', 'name' => 'mood'}, 'changes' => {'comment' => 'x'}},)
        ->status_is(404);
    $alice->patch_ok(
        $type => $alice_headers => 'json' => {'target' => {%{$point}, '_type' => {'typtype' => 'e'}}, 'changes' => {'comment' => 'x'}},)
        ->status_is(200, 'client _type ignored');
};

subtest 'dependents and drop' => sub {
    my $feeling = {'schema' => 'other', 'name' => 'feeling'};
    rows_of('CREATE FUNCTION public.cheer(f other.feeling) RETURNS text LANGUAGE sql AS $$ SELECT f::text $$');
    $alice->get_ok("$type?schema=other&name=feeling")
        ->status_is(200)
        ->json_is('/columns' => ['public.uses.m', 'public.uses.ms'])
        ->json_like('/dependents/0' => qr/cheer/x);
    $alice->delete_ok($type => $alice_headers => 'json' => {'target' => $feeling})->status_is(422)->json_is('/sqlstate' => '2BP01');
    $alice->delete_ok($type => $alice_headers => 'json' => {'target' => $feeling, 'cascade' => 1})
        ->status_is(200)
        ->json_is('/sql' => ['DROP TYPE "other"."feeling" CASCADE']);
    is_deeply rows_of(
        q{SELECT attname FROM pg_attribute WHERE attrelid = 'public.uses'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum}),
        [['id'], ['p'], ['pt']], 'columns dropped with CASCADE';
    $alice->delete_ok($domain => $alice_headers => 'json' => {'target' => {'schema' => 'public', 'name' => 'positive_int'}, 'cascade' => 1})
        ->status_is(200)
        ->json_is('/sql' => ['DROP DOMAIN "public"."positive_int" CASCADE']);
    $alice->get_ok("$type/options")->status_is(200)->json_is('/kinds' => [qw(enum composite range)])->json_has('/types/0');
};

subtest 'access' => sub {
    $alice->post_ok($type => 'json' => {'values' => {'kind' => 'enum', 'schema' => 'public', 'name' => 'x'}})->status_is(403);
    $bob->post_ok($type => $bob_headers => 'json' => {'values' => {'kind' => 'enum', 'schema' => 'public', 'name' => 'x'}})->status_is(404);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

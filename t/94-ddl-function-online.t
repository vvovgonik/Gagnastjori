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
use Mojo::Util;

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
rows_of('CREATE SCHEMA other');
my $function = "$db_url/ddl/function";
my $add_int  = {'schema' => 'public', 'name' => 'add', 'arguments' => 'a integer, b integer'};

subtest 'create' => sub {
    my $definition = <<~'SQL';
      -- adds two numbers
      CREATE FUNCTION public.add(a integer, b integer) RETURNS integer
        LANGUAGE sql AS $$ SELECT a + b; $$;
      SQL
    $alice->post_ok($function => $alice_headers => 'json' => {'values' => {'definition' => $definition}, 'preview' => 1})
        ->status_is(200)
        ->json_is('/sql' => [$definition =~ s/;\s*\z//xr]);
    $alice->post_ok($function => $alice_headers => 'json' => {'values' => {'definition' => $definition}})->status_is(200);
    rows_of(q{CREATE FUNCTION public.add(a text, b text) RETURNS text LANGUAGE sql AS $$ SELECT a || b $$});
    $alice->post_ok($function => $alice_headers => 'json' => {'values' => {'definition' => <<~'SQL'}})->status_is(200);
      create or replace procedure public.log_it(message text)
      language plpgsql as $body$ begin raise notice '%', message; end; $body$
      SQL
    is rows_of('SELECT public.add(2, 3)')->[0][0], 5, 'function works';

    for my $bad ('CREATE TABLE x (id int)', 'SELECT 1', q{CREATE FUNCTION f() RETURNS int LANGUAGE sql AS 'SELECT 1'; SELECT 1}, '') {
        $alice->post_ok($function => $alice_headers => 'json' => {'values' => {'definition' => $bad}})
            ->status_is(422)
            ->json_has('/fields/definition');
    }
};

subtest 'tree' => sub {
    $alice->get_ok("$db_url/schemas/public/functions")->status_is(200);
    my %by_label = map { $_->{'label'} => $_ } @{$alice->tx->res->json};
    is $by_label{'add(a integer, b integer)'}{'type'},               'function',  'function';
    is $by_label{'add(a text, b text)'}{'metadata'}{'returns'},      'text',      'overload';
    is $by_label{'log_it(IN message text)'}{'type'},                 'procedure', 'procedure';
    is $by_label{'log_it(IN message text)'}{'metadata'}{'language'}, 'plpgsql',   'language';
    is $by_label{'add(a integer, b integer)'}{'has_children'},       0,           'no children';
};

subtest 'properties and alter' => sub {
    my $query = 'schema=public&name=add&arguments=' . Mojo::Util::url_escape('a integer, b integer');
    $alice->get_ok("$function?$query")
        ->status_is(200)
        ->json_is('/kind'       => 'function')
        ->json_is('/returns'    => 'integer')
        ->json_is('/language'   => 'sql')
        ->json_is('/volatility' => 'volatile')
        ->json_is('/overloads'  => 1)
        ->json_is('/strict'     => 0)
        ->json_is('/extension'  => undef)
        ->json_like('/definition' => qr/CREATE\ OR\ REPLACE\ FUNCTION\ public\.add/x);

    $alice->patch_ok($function => $alice_headers => 'json' =>
            {'target' => $add_int, 'changes' => {'volatility' => 'immutable', 'strict' => \1, 'parallel' => 'safe', 'cost' => '5'}},)
        ->status_is(200)
        ->json_is('/sql' => ['ALTER FUNCTION "public"."add"(a integer, b integer) IMMUTABLE STRICT PARALLEL SAFE COST 5']);
    $alice->get_ok("$function?$query")
        ->json_is('/volatility' => 'immutable')
        ->json_is('/strict'     => 1)
        ->json_is('/parallel'   => 'safe')
        ->json_is('/cost'       => '5');

    $alice->patch_ok(
        $function => $alice_headers => 'json' => {
            'target'  => $add_int,
            'changes' => {
                'definition' =>
'CREATE OR REPLACE FUNCTION public.add(a integer, b integer) RETURNS integer LANGUAGE sql IMMUTABLE AS $$ SELECT a + b + 1 $$',
            },
        },
    )->status_is(200);
    is rows_of('SELECT public.add(2, 3)')->[0][0], 6, 'new definition';
    $alice->patch_ok(
        $function => $alice_headers => 'json' => {
            'target'  => $add_int,
            'changes' =>
                {'definition' => 'CREATE OR REPLACE FUNCTION public.add(a integer, b integer) RETURNS text LANGUAGE sql AS $$ SELECT 1 $$'},
        },
    )->status_is(422)->json_is('/sqlstate' => '42P13', 'return type cannot change');

    $alice->patch_ok(
        $function => $alice_headers => 'json' => {
            'target'  => $add_int,
            'changes' => {'name' => 'plus', 'schema' => 'other', 'comment' => 'sum', 'owner' => $url->username // $ENV{'USER'}},
        },
        )
        ->status_is(200)
        ->json_is('/sql/2' => 'ALTER FUNCTION "public"."add"(a integer, b integer) RENAME TO "plus"')
        ->json_is('/sql/3' => 'ALTER FUNCTION "public"."plus"(a integer, b integer) SET SCHEMA "other"');
    is rows_of('SELECT other.plus(1, 1)')->[0][0], 3, 'renamed and moved';
    $alice->get_ok("$function?schema=other&name=plus&arguments=" . Mojo::Util::url_escape('a integer, b integer'))
        ->json_is('/comment'   => 'sum')
        ->json_is('/overloads' => 0);

    $alice->patch_ok($function => $alice_headers => 'json' =>
            {'target' => {%{$add_int}, 'arguments' => 'integer); DROP TABLE x; --'}, 'changes' => {'comment' => 'x'}},)
        ->status_is(404, 'unknown signature');
    $alice->patch_ok($function => $alice_headers => 'json' =>
            {'target' => {%{$add_int}, '_routine' => {'kind' => 'f', 'arguments' => '); DROP'}}, 'changes' => {'comment' => 'x'}},)
        ->status_is(404, 'client _routine ignored');
};

subtest 'procedures and aggregates' => sub {
    my $proc = {'schema' => 'public', 'name' => 'log_it', 'arguments' => 'IN message text'};
    $alice->patch_ok($function => $alice_headers => 'json' => {'target' => $proc, 'changes' => {'volatility' => 'stable'}})
        ->status_is(422)
        ->json_has('/fields/volatility');
    $alice->patch_ok($function => $alice_headers => 'json' => {'target' => $proc, 'changes' => {'security_definer' => \1}})
        ->status_is(200)
        ->json_is('/sql' => ['ALTER PROCEDURE "public"."log_it"(IN message text) SECURITY DEFINER']);
    $alice->get_ok("$function?schema=public&name=log_it&arguments=IN+message+text")
        ->json_is('/kind'             => 'procedure')
        ->json_is('/security_definer' => 1);

    rows_of('CREATE AGGREGATE public.concat_all(text) (SFUNC = textcat, STYPE = text, INITCOND = $$$$)');
    my $agg = {'schema' => 'public', 'name' => 'concat_all', 'arguments' => 'text'};
    $alice->get_ok("$function?schema=public&name=concat_all&arguments=text")
        ->status_is(200)
        ->json_is('/kind'       => 'aggregate')
        ->json_is('/definition' => undef);
    $alice->patch_ok($function => $alice_headers => 'json' => {'target' => $agg, 'changes' => {'name' => 'glue', 'cost' => '2'}})
        ->status_is(422)
        ->json_has('/fields/cost');
    $alice->patch_ok($function => $alice_headers => 'json' => {'target' => $agg, 'changes' => {'name' => 'glue'}})
        ->status_is(200)
        ->json_is('/sql' => ['ALTER AGGREGATE "public"."concat_all"(text) RENAME TO "glue"']);
    $alice->delete_ok($function => $alice_headers => 'json' => {'target' => {%{$agg}, 'name' => 'glue'}})
        ->status_is(200)
        ->json_is('/sql' => ['DROP AGGREGATE "public"."glue"(text)']);
};

subtest 'dependents and drop' => sub {
    my $add_text = {'schema' => 'public', 'name' => 'add', 'arguments' => 'a text, b text'};
    rows_of(q{CREATE VIEW public.greeting AS SELECT public.add('a', 'b') AS g});
    $alice->get_ok("$function?schema=public&name=add&arguments=" . Mojo::Util::url_escape('a text, b text'))
        ->json_like('/dependents/0' => qr/greeting/x);
    $alice->delete_ok($function => $alice_headers => 'json' => {'target' => $add_text})->status_is(422)->json_is('/sqlstate' => '2BP01');
    $alice->delete_ok($function => $alice_headers => 'json' => {'target' => $add_text, 'cascade' => 1})
        ->status_is(200)
        ->json_is('/sql' => ['DROP FUNCTION "public"."add"(a text, b text) CASCADE']);
    is rows_of(q{SELECT to_regclass('public.greeting') IS NULL})->[0][0], 1, 'view dropped';
    $alice->get_ok("$function?schema=public&name=add&arguments=" . Mojo::Util::url_escape('a text, b text'))->status_is(404);
    $alice->get_ok("$function/options")->status_is(200)->json_is('/volatility' => [qw(immutable stable volatile)]);
};

subtest 'access' => sub {
    $alice->post_ok($function => 'json' => {'values' => {'definition' => 'CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$'}})
        ->status_is(403);
    $bob->post_ok($function => $bob_headers => 'json' =>
            {'values' => {'definition' => 'CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$'}},)->status_is(404);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

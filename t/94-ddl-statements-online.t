# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# A user with DDL rights only (no query.run) cannot run a second statement
# through an expression or a view query: PostgreSQL reads the text the way the
# checks did, whatever the settings of the database.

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
$admin->db->query(qq{CREATE DATABASE "$testdb"});
my $direct = Mojo::Pg->new($ENV{'TEST_ONLINE'})->dsn($admin->dsn =~ s/dbname=[^;]*/dbname=$testdb/rx);
$direct->db->query($_)
    for 'CREATE TABLE item (id int, name text, doc jsonb)', q{INSERT INTO item VALUES (1, 'a', '{"key": 1}')},
    qq{ALTER DATABASE "$testdb" SET standard_conforming_strings = off};

my $app = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
        'connections' => {'allow_pgpass' => defined $url->password ? 0 : 1},
    },
)->app;
my $server = $app->add_server({
        'name'           => 'local',
        'host'           => $url->host || 'localhost',
        'port'           => $url->port || 5432,
        'maintenance_db' => $url->path->parts->[0] // 'postgres',
    },
    {'username' => $url->username // $ENV{'USER'}},
);
my $credential = $app->server_credentials->default_of($server)->{'id'};
$app->server_credentials->set_password(
    $credential,
    $app->crypto->encrypt($url->password, Gagnastjori::Model::ServerCredentials->key_context($credential)),
) if defined $url->password;

my $group = $app->groups->add('DDL only');
$app->servers->assign($server, $group, $credential);
my $carol = $app->users->add('carol', $app->passwords->hash('carol-password-123'));
$app->groups->add_member($group, $carol);
$app->groups->set_rule($group, $_, 'allow', {'server_id' => $server}) for qw(tree.browse data.read ddl.create ddl.alter);

my $client = Test::Mojo->new($app);
$client->post_ok('/api/login' => 'json' => {'username' => 'carol', 'password' => 'carol-password-123'})->status_is(200);
my $headers = {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')};
my $ddl     = "/api/connections/$server/db/$testdb/ddl";

# Whether one of the second statements below ran; removes its table
sub injected () {
    my $found = $direct->db->query(q{SELECT to_regclass('public.injected') IS NOT NULL})->array->[0];
    $direct->db->query('DROP TABLE IF EXISTS injected');
    return $found ? 1 : 0;
}

sub set_default ($expression, %changes) {
    return $client->patch_ok(
        "$ddl/column" => $headers => 'json' => {
            'target'  => {'schema'  => 'public',    'table' => 'item', 'name' => 'name'},
            'changes' => {'default' => $expression, %changes},
        },
    );
}

subtest 'SQL is read as checked' => sub {
    my $database = $app->connmgr->database('sess', $carol, $server, $testdb);
    is $database->query('SHOW standard_conforming_strings')->array->[0], 'on',    'setting of the database overridden';
    is $database->query(q{SELECT '\\$1' || $$\\?$$})->array->[0],        '\$1\?', 'no backslash removed by DBD::Pg';
    $database->query('SET standard_conforming_strings = off');
    undef $database; # back to the pool
    $database = $app->connmgr->database('sess', $carol, $server, $testdb);
    is $database->query('SHOW standard_conforming_strings')->array->[0], 'on', 'also on a reused connection';
};

subtest 'no second statement' => sub {
    $client->post_ok("/api/connections/$server/db/$testdb/query" => $headers => 'json' => {'sql' => 'SELECT 1'})
        ->status_is(403, 'the user may not run SQL');

    my @expressions = (
        q{E'\''; CREATE TABLE injected (); --'},
        qq{E'a'\n'\\''; CREATE TABLE injected (); --'},
        q{$$'$$; CREATE TABLE injected (); --'},
        q{1, ADD COLUMN injected int},
    );
    for my $expression (@expressions) {
        set_default($expression)->status_is(422)->json_has('/fields/default');
        ok !injected(), $expression;
    }
    my @queries = (
        q{SELECT begin atomic FROM (SELECT 1 AS begin) x; CREATE TABLE injected ()},
        "SELECT 1 AS a --\r; CREATE TABLE injected ()",
        q{SELECT 1 AS ä$$; CREATE TABLE injected (); --$$},
    );
    for my $query (@queries) {
        $client->post_ok("$ddl/view" => $headers => 'json' => {'values' => {'schema' => 'public', 'name' => 'v', 'definition' => $query}},)
            ->status_is(422)
            ->json_has('/fields/definition');
        ok !injected(), $query =~ s/\r/\\r/rx;
    }
};

subtest 'valid text reaches PostgreSQL unchanged' => sub {

    # DBD::Pg would take $\$ for an escaped placeholder and remove the
    # backslash, which ends the dollar quoted string early
    set_default(q{e'\'' || $$ ' $\$ ; CREATE TABLE injected (); -- $$})->status_is(200);
    ok !injected(), 'backslash kept';

    # The first statement (type) turns the setting off before the second
    # (default) is sent: without it, the first string would go on to the third quote
    set_default(
        q{'\' || '; CREATE TABLE injected (); --'},
        'type' => 'text', 'using' => q{set_config('standard_conforming_strings', 'off', false)},
    )->status_is(200)->json_hasnt('/sql/2');
    ok !injected(), 'setting changed by a statement before';

    $client->post_ok("$ddl/constraint" => $headers => 'json' =>
            {'values' => {'schema' => 'public', 'table' => 'item', 'type' => 'check', 'expression' => q{doc ? 'key' AND id::int > 0}}},)
        ->status_is(200, 'the jsonb operator ? is no placeholder');
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

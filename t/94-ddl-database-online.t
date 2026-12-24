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
my $conn_id     = $alice->tx->res->json('/id');
my $srv         = "/api/connections/$conn_id";
my $db_url      = "$srv/db/$testdb";
my $maintenance = $url->path->parts->[0] // 'postgres';
my $name        = qq{gs Neu "$$"};
my $renamed     = "gs_renamed_$$";
my $nocreate    = "gs_nocreate_$$";

sub db_exists ($dbname) {
    return $admin->db->query('SELECT count(*) FROM pg_database WHERE datname = $1', $dbname)->array->[0];
}

subtest 'options and roles' => sub {
    $alice->get_ok("$srv/ddl/database/options")->status_is(200)->json_has('/server_version_num')->json_has('/default_encoding');
    my $options = $alice->tx->res->json;
    ok scalar(grep { $_ eq 'template0' } @{$options->{'templates'}}),    'template0';
    ok scalar(grep { $_ eq 'UTF8' } @{$options->{'encodings'}}),         'UTF8';
    ok scalar(grep { $_ eq 'C' } @{$options->{'locales'}}),              'locale C';
    ok scalar(grep { $_ eq 'pg_default' } @{$options->{'tablespaces'}}), 'pg_default';
    $alice->get_ok("$srv/roles")->status_is(200)->json_has('/0/name');
    $alice->get_ok("$db_url/ddl/schema/options")->status_is(200)->json_is('' => {}, 'kinds without options');
};

subtest 'create' => sub {
    my %values = (
        'name'             => $name, 'template' => 'template0', 'encoding' => 'UTF8', 'lc_collate' => 'C', 'lc_ctype' => 'C',
        'connection_limit' => 3,     'comment'  => q{it's new},
    );
    $alice->post_ok("$srv/ddl/database" => $alice_headers => 'json' => {'values' => \%values, 'preview' => 1})
        ->status_is(200)
        ->json_is('/executed' => 0)
        ->json_like('/sql/0' => qr/\ACREATE\ DATABASE\ "gs\ Neu\ ""\d+"""\ WITH\ TEMPLATE/x);
    is db_exists($name), 0, 'preview does not execute';

    $alice->post_ok("$srv/ddl/database" => $alice_headers => 'json' => {'values' => \%values})->status_is(200)->json_is('/executed' => 1);
    $alice->get_ok("$srv/ddl/database?name=" . url_escape($name))
        ->status_is(200)
        ->json_is('/encoding'          => 'UTF8')
        ->json_is('/lc_collate'        => 'C')
        ->json_is('/connection_limit'  => 3)
        ->json_is('/comment'           => q{it's new})
        ->json_is('/is_current'        => 0)
        ->json_is('/allow_connections' => 1)
        ->json_is('/locale_provider'   => 'libc');

    $alice->post_ok("$srv/ddl/database" => $alice_headers => 'json' => {'values' => {'name' => $name}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42P04');
    $alice->post_ok("$srv/ddl/database" => $alice_headers => 'json' => {'values' => {'name' => 'x', 'encoding' => 'EBCDIC'}})
        ->status_is(422)
        ->json_has('/fields/encoding');
};

subtest 'rename releases own connections' => sub {

    # The query tool keeps a pooled connection to the database
    $alice->post_ok("$srv/db/" . url_escape($name) . '/query' => $alice_headers => 'json' => {'sql' => 'SELECT 1'})->status_is(200);
    $alice->get_ok("$srv/ddl/database?name=" . url_escape($name))->json_is('/connections' => 1, 'pooled connection');

    $alice->patch_ok("$srv/ddl/database" => $alice_headers => 'json' =>
            {'target' => {'name' => $name}, 'changes' => {'name' => $renamed, 'comment' => undef}},)->status_is(200);
    is db_exists($renamed), 1, 'renamed';
    $alice->get_ok("$srv/ddl/database?name=$renamed")->json_is('/comment' => undef)->json_is('/connections' => 0);
};

subtest 'other sessions block rename and drop' => sub {
    my $other  = Mojo::Pg->new($ENV{'TEST_ONLINE'})->dsn($admin->dsn =~ s/dbname=[^;]+/dbname=$renamed/rx);
    my $handle = $other->db;
    $alice->patch_ok("$srv/ddl/database" => $alice_headers => 'json' => {'target' => {'name' => $renamed}, 'changes' => {'name' => 'gs_x'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '55006');
    $alice->delete_ok("$srv/ddl/database" => $alice_headers => 'json' => {'target' => {'name' => $renamed}})
        ->status_is(422)
        ->json_is('/sqlstate' => '55006');
    is db_exists($renamed), 1, 'still there';

    $alice->patch_ok("$srv/ddl/database" => $alice_headers => 'json' =>
            {'target' => {'name' => $renamed}, 'changes' => {'connection_limit' => 5, 'is_template' => \1}},)
        ->status_is(200)
        ->json_is('/sql' => [qq{ALTER DATABASE "$renamed" WITH CONNECTION LIMIT 5 IS_TEMPLATE true}]);
    $alice->get_ok("$srv/ddl/database?name=$renamed")->json_is('/is_template' => 1)->json_is('/connection_limit' => 5);
    $alice->patch_ok(
        "$srv/ddl/database" => $alice_headers => 'json' => {'target' => {'name' => $renamed}, 'changes' => {'is_template' => \0}},)
        ->status_is(200);

    $alice->delete_ok("$srv/ddl/database" => $alice_headers => 'json' => {'target' => {'name' => $renamed}, 'force' => 1, 'preview' => 1})
        ->status_is(200)
        ->json_is('/sql' => [qq{DROP DATABASE "$renamed" WITH (FORCE)}]);
    $alice->delete_ok("$srv/ddl/database" => $alice_headers => 'json' => {'target' => {'name' => $renamed}, 'force' => 1})->status_is(200);
    is db_exists($renamed), 0, 'dropped with FORCE';
    undef $handle;
};

subtest 'maintenance database' => sub {
    $alice->patch_ok(
        "$srv/ddl/database" => $alice_headers => 'json' => {'target' => {'name' => $maintenance}, 'changes' => {'name' => 'x'}},)
        ->status_is(422)
        ->json_is('/error' => 'The maintenance database cannot be renamed, moved or dropped');
    $alice->delete_ok("$srv/ddl/database" => $alice_headers => 'json' => {'target' => {'name' => $maintenance}})->status_is(422);
    $alice->get_ok("$srv/ddl/database?name=$maintenance")->status_is(200)->json_is('/is_current' => 1);
};

subtest 'missing privilege' => sub {
    $admin->db->query(qq{CREATE ROLE "$nocreate" LOGIN NOCREATEDB});
    $alice->post_ok(
        '/api/admin/servers' => $alice_headers => 'json' => {
            'ssl_mode'       => 'prefer', # the test server may have no TLS
            'name'           => 'nocreate',   'host'     => $url->host || 'localhost', 'port' => $url->port || 5432,
            'maintenance_db' => $maintenance, 'username' => $nocreate,
        },
    )->status_is(201);
    my $weak = '/api/connections/' . $alice->tx->res->json('/id');
    $alice->post_ok("$weak/ddl/database" => $alice_headers => 'json' => {'values' => {'name' => "gs_never_$$"}})
        ->status_is(403)
        ->json_is('/sqlstate' => '42501')
        ->json_is('/error'    => 'Permission denied')
        ->json_has('/detail');
    is db_exists("gs_never_$$"), 0, 'not created';
};

subtest 'history, levels and access' => sub {
    $alice->get_ok("$srv/db/$maintenance/history")->status_is(200);
    ok scalar(grep { $_->{'sql'} eq qq{DROP DATABASE "$renamed" WITH (FORCE);} } @{$alice->tx->res->json}),
        'stored in the history of the maintenance database';
    $alice->post_ok("$db_url/ddl/database" => $alice_headers => 'json' => {'values' => {'name' => 'x'}})
        ->status_is(404, 'databases only on server level');
    $alice->post_ok("$srv/ddl/schema" => $alice_headers => 'json' => {'values' => {'name' => 'x'}})
        ->status_is(404, 'schemas only in a database');
    $alice->post_ok("$srv/ddl/database" => 'json' => {'values' => {'name' => 'csrf'}})->status_is(403, 'CSRF token required');
    $bob->post_ok("$srv/ddl/database" => $bob_headers => 'json' => {'values' => {'name' => 'bobs'}})->status_is(404, 'foreign server');
    is db_exists('csrf') + db_exists('bobs'), 0, 'nothing created';
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE IF EXISTS "$_" WITH (FORCE)}) for $testdb, $renamed, $name =~ s/"/""/gxr;
$admin->db->query(qq{DROP ROLE IF EXISTS "$nocreate"});

done_testing;

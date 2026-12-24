# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::URL;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url = Mojo::URL->new($ENV{'TEST_ONLINE'});

my $test = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
        'connections' => {'allow_pgpass' => defined $url->password ? 0 : 1},
    },
);
my $app = $test->app;
$app->users->add('alice', $app->passwords->hash('alice-password-123'), 'is_admin' => 1);
$test->post_ok('/api/login' => 'json' => {'username' => 'alice', 'password' => 'alice-password-123'})->status_is(200);
my $headers = {'X-CSRF-Token' => $test->tx->res->json('/csrf_token')};

my %profile = (
    'ssl_mode'       => 'prefer', # the test server may have no TLS
    'host'           => $url->host || 'localhost',
    'port'           => $url->port || 5432,
    'maintenance_db' => $url->path->parts->[0] // 'postgres',
    'username'       => $url->username         // $ENV{'USER'},
    'password'       => $url->password,
);

subtest 'test ad-hoc parameters' => sub {
    $test->post_ok('/api/admin/servers/test' => $headers => 'json' => \%profile)
        ->status_is(200)
        ->json_like('/version'            => qr/\APostgreSQL\ \d+/x)
        ->json_like('/server_version_num' => qr/\A\d{5,6}\z/x)
        ->json_has('/duration_ms');
    note $test->tx->res->json('/version');
    is $app->connmgr->stats->@*, 0, 'no pool created by test';
};

subtest 'test stored profile' => sub {
    $test->post_ok('/api/admin/servers' => $headers => 'json' => {%profile, 'name' => 'local'})->status_is(201);
    my $id = $test->tx->res->json('/id');
    $test->post_ok('/api/admin/servers/test' => $headers => 'json' => {'id' => $id})
        ->status_is(200, 'stored password used')
        ->json_like('/version' => qr/PostgreSQL/);
    $test->post_ok('/api/admin/servers/test' => $headers => 'json' => {'id' => $id, 'username' => 'gagnastjori_no_such_role'})
        ->status_is(400, 'override applied')
        ->json_like('/detail' => qr/gagnastjori_no_such_role/);

    $app->set_credential_password($app->server_credentials->default_of($id)->{'id'}, 'stored');
    my %moved = ('id' => $id, 'ssl_mode' => 'allow');
    $test->post_ok('/api/admin/servers/test' => $headers => 'json' => \%moved)->status_is(422, 'not with changed parameters');
    $test->post_ok('/api/admin/servers/test' => $headers => 'json' => {%moved, 'password' => $url->password})
        ->status_is(200, 'with the password given again');
};

subtest 'wrong credentials give structured errors' => sub {
    $test->post_ok(
        '/api/admin/servers/test' => $headers => 'json' => {
            %profile, 'username' => 'gagnastjori_no_such_role',
            'password' => 'wrong-pw',
        },
        )
        ->status_is(400)
        ->json_is('/error' => 'Could not connect to database server')
        ->json_like('/detail' => qr/gagnastjori_no_such_role/)
        ->json_has('/position');
    unlike $test->tx->res->body, qr/wrong-pw/x, 'password not echoed';

    $test->post_ok('/api/admin/servers/test' => $headers => 'json' => {%profile, 'maintenance_db' => 'gagnastjori_no_such_db'})
        ->status_is(400)
        ->json_like('/detail' => qr/gagnastjori_no_such_db/);
};

done_testing;

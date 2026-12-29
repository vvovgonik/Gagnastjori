# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;
use Mojo::URL;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url   = Mojo::URL->new($ENV{'TEST_ONLINE'});
my $admin = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $role  = "gagnastjori_log_$$";
$admin->db->query(qq{CREATE ROLE "$role" LOGIN PASSWORD 'log-test-password'});

sub app ($options = {}) {
    my $test = Test::Mojo->new(
        'Gagnastjori', {
            'app_db'      => ':temp:',
            'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
            'connections' => {'allow_pgpass' => defined $url->password ? 0 : 1},
            'server_log'  => $options,
        },
    );
    $test->app->users->add('alice', $test->app->passwords->hash('alice-password-123'), 'is_admin' => 1);
    $test->post_ok('/api/login' => 'json' => {'username' => 'alice', 'password' => 'alice-password-123'})->status_is(200);
    return ($test, {'X-CSRF-Token' => $test->tx->res->json('/csrf_token')});
}

sub connection ($test, $headers, $username, $password) {
    $test->post_ok(
        '/api/admin/servers' => $headers => 'json' => {
            'ssl_mode'       => 'prefer',            # the test server may have no TLS
            'name'           => $username // 'admin',
            'host'           => $url->host || 'localhost',
            'port'           => $url->port || 5432,
            'maintenance_db' => $url->path->parts->[0] // 'postgres',
            'username'       => $username // $url->username // $ENV{'USER'},
            'password'       => $password // $url->password,
        },
    )->status_is(201);
    return '/api/connections/' . $test->tx->res->json('/id') . '/log';
}

my ($test, $headers) = app();
my $log          = connection($test, $headers, undef, undef);
my $unprivileged = connection($test, $headers, $role, 'log-test-password');

subtest 'settings and privileges' => sub {
    $test->get_ok('/api/me')->status_is(200)->json_is('/server_log' => 1);
    $test->get_ok($log)
        ->status_is(200)
        ->json_is('/enabled' => 1)
        ->json_has('/settings/logging_collector')
        ->json_has('/settings/log_directory')
        ->json_is('/hints/0' => 'sensitive');
    my $answer = $test->tx->res->json;
    ok exists $answer->{'privileges'}{$_}, "privilege $_" for qw(list read rotate superuser);
    is scalar(grep { $_ eq 'no_collector' } @{$answer->{'hints'}}), $answer->{'settings'}{'logging_collector'} eq 'on' ? 0 : 1,
        'hint without collector';

    $test->get_ok($unprivileged)->status_is(200)->json_is('/privileges/list' => 0)->json_is('/privileges/superuser' => 0);
    $test->get_ok("$unprivileged/files")->status_is(403)->json_has('/hint');
};

subtest 'files and blocks' => sub {
    $test->get_ok("$log/files")->status_is(200)->json_has('/files');
    my $files = $test->tx->res->json('/files');
    $test->get_ok("$log/files/sub%2Fpostgresql.conf")->status_is(404, 'no paths (the route takes no slash)');

    # Newer Mojolicious releases refuse ".." path segments with 400 before the
    # app sees the request, older ones leave it to the route (404)
    $test->get_ok("$log/files/..%2Fpostgresql.conf");
    like $test->tx->res->code, qr/\A40[04]\z/x, 'path traversal refused';
    $test->get_ok("$log/files/a%20b.log")->status_is(422, 'only plain file names');
    $test->get_ok("$log/files/no-such-file.log")->status_is(404);
    $test->get_ok("$log/files/x.log?offset=-1")->status_is(422, 'offset');

SKIP: {
        my ($file) = grep { $_->{'size'} > 0 } @{$files};
        skip 'no log files (logging_collector off?)', 8 if !$file;
        $test->get_ok("$log/files/$file->{'name'}?length=100")->status_is(200)->json_is('/name' => $file->{'name'});
        my $tail = $test->tx->res->json;
        ok $tail->{'end'} <= $tail->{'size'} && $tail->{'start'} <= $tail->{'end'}, 'range';
        ok $tail->{'end'} - $tail->{'start'} <= 100,                                'at most the length';
        unlike $tail->{'text'}, qr/\A[^\n]*\z/x, 'whole lines' if length $tail->{'text'};
        $test->get_ok("$log/files/$file->{'name'}?offset=0&length=100")->status_is(200)->json_is('/start' => 0);
    }
};

subtest 'rotate' => sub {
    $test->post_ok("$log/rotate" => $headers)->status_is(200)->json_has('/rotated');
    $test->post_ok("$log/rotate")->status_is(403, 'CSRF token needed');
    $test->post_ok("$unprivileged/rotate" => $headers)->status_is(403, 'privilege needed');
};

subtest 'switched off' => sub {
    my ($off, $off_headers) = app({'enabled' => 0});
    my $off_log = connection($off, $off_headers, undef, undef);
    $off->get_ok('/api/me')->json_is('/server_log' => 0);
    $off->get_ok($off_log)->status_is(404);
    $off->get_ok("$off_log/files")->status_is(404);
    $off->post_ok("$off_log/rotate" => $off_headers)->status_is(404);
    $off->app->connmgr->release_session($_->{'session_id'}) for @{$off->app->connmgr->stats};
};

$test->app->connmgr->release_session($_->{'session_id'}) for @{$test->app->connmgr->stats};
$admin->db->query(qq{DROP ROLE "$role"});

done_testing;

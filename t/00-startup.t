# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Test::Mojo;

my $KEY = 'k' x 32;

subtest 'master key is required' => sub {
    delete local $ENV{'GAGNASTJORI_MASTER_KEY'};
    my $test = eval { Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'}) };
    like $@, qr/GAGNASTJORI_MASTER_KEY must be set/, 'dies without master key';

    local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'too-short';
    $test = eval { Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'}) };
    like $@, qr/at least 32 characters/, 'dies with short master key';
};

local $ENV{'GAGNASTJORI_MASTER_KEY'} = $KEY;
delete local $ENV{'GAGNASTJORI_SECRETS'};

my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'});

subtest 'configuration' => sub {
    is $test->app->config('row_limit'), 1000,     'default row_limit';
    is $test->app->config('app_db'),    ':temp:', 'app_db from override';
    is $test->app->master_key,          $KEY,     'master key loaded';
    my $secrets = $test->app->secrets;
    is scalar @{$secrets}, 1,                   'one derived secret';
    isnt $secrets->[0],    $KEY,                'secret is not the master key';
    isnt $secrets->[0],    $test->app->moniker, 'secret is not the Mojolicious default';
};

subtest 'secrets from environment' => sub {
    local $ENV{'GAGNASTJORI_SECRETS'} = 'new-secret, old-secret';
    my $app = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'})->app;
    is_deeply $app->secrets, ['new-secret', 'old-secret'], 'secrets split and ordered';
};

subtest 'warning when started as PSGI app' => sub {
    my $calls    = 0;
    my $original = \&Gagnastjori::_warn_psgi; ## no critic (ProtectPrivateVars, RequireExplicitInclusion) - white-box test
    {
        no warnings 'redefine';                                            ## no critic (ProhibitNoWarnings) - replaced for the test only
        local *Gagnastjori::_warn_psgi = sub ($app) { $calls++; return; }; ## no critic (ProtectPrivateVars, RequireExplicitInclusion)

        delete local $ENV{'PLACK_ENV'};
        Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'});
        is $calls, 0, 'no warning without PLACK_ENV';

        local $ENV{'PLACK_ENV'} = 'development';
        ok(Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'})->app, 'app still starts under PSGI');
        is $calls, 1, 'warning issued with PLACK_ENV';
    }

    my @messages;
    my $app = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'})->app;
    $app->log->level('warn')->on('message' => sub ($log, $level, @lines) { push @messages, [$level, "@lines"]; });
    $original->($app);
    is $messages[0][0], 'warn', 'logged as warning';
    like $messages[0][1], qr/PSGI.*404.*morbo,\ prefork\ or\ hypnotoad/sx, 'explains problem and alternatives';
};

subtest 'health endpoint' => sub {
    $test->get_ok('/api/health' => {'Accept' => 'application/json'})
        ->status_is(200)
        ->json_is('' => {'status' => 'ok'}, 'no version without login');
};

subtest 'unknown API route returns JSON 404' => sub {
    $test->get_ok('/api/does/not/exist')
        ->status_is(404)
        ->header_like('Content-Type' => qr{application/json}x)
        ->json_is('/error' => 'Not found')
        ->json_has('/detail')
        ->json_has('/position');
};

subtest 'unhandled exception returns JSON 500' => sub {
    $test->app->routes->get('/api/test/boom' => sub ($c) { die "kaputt\n"; });

    $test->get_ok('/api/test/boom')
        ->status_is(500)
        ->header_like('Content-Type' => qr{application/json}x)
        ->json_is('/error'  => 'Internal server error')
        ->json_is('/detail' => 'kaputt');

    my $mode = $test->app->mode;
    $test->app->mode('production');
    $test->get_ok('/api/test/boom')->status_is(500)->json_is('/detail' => undef);
    $test->app->mode($mode);
};

done_testing;

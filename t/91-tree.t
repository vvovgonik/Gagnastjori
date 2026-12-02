# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Test::Mojo;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}});
my $app  = $test->app;

# alice may browse and watch, but the profile is not assigned to her groups
my $alice = $app->users->add('alice', $app->passwords->hash('alice-password-123'));
my $srv   = $app->add_server({'name' => 'b', 'host' => 'h'}, {'username' => 'u'});
my $group = $app->groups->find_by_name('DBA')->{'id'};
$app->groups->add_member($group, $alice);

my @paths = (
    "/api/connections/$srv/databases",
    "/api/connections/$srv/stats",
    "/api/connections/$srv/db/postgres/schemas",
    "/api/connections/$srv/db/postgres/schemas/public/relations",
    map { "/api/connections/$srv/db/postgres/tables/public/t/$_" } qw(columns indexes constraints partitions data),
);

subtest 'authentication required' => sub {
    $test->get_ok($_)->status_is(401) for @paths;
};

subtest 'server not assigned is not found (no connection attempt)' => sub {
    $test->post_ok('/api/login' => 'json' => {'username' => 'alice', 'password' => 'alice-password-123'})->status_is(200);
    $test->get_ok($_)->status_is(404)->json_is('/error' => 'Server not found') for @paths;
    is_deeply $app->connmgr->stats, [], 'no pool created';
};

subtest 'invalid ids' => sub {
    $test->get_ok('/api/connections/abc/databases')->status_is(404);
    $test->get_ok("/api/connections/$srv/db//schemas")->status_is(404);
};

done_testing;

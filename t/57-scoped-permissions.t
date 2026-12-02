# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# Permissions per server profile and database (docs/berechtigungskonzept.md,
# sections 5 and 7.2). Requests answered without 403/404 by the permission
# check fail later when connecting to the (unreachable) server.

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Test::Mojo;
use Gagnastjori::Service::Authz qw(decide);

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $app   = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}})->app;
my $authz = $app->authz;

sub rule ($capability, $effect, %scope) {
    return {'capability' => $capability, 'effect' => $effect, %scope};
}

subtest 'specificity of server and database rules' => sub {
    my @rules = (
        rule('data.read', 'deny'),
        rule('data.read', 'allow', 'server_id' => 3),
        rule('data.read', 'deny',  'server_id' => 3, 'dbname' => 'hr'),
    );
    ok !decide(\@rules, 'data.read', {'server_id' => 4, 'dbname' => 'shop'}), 'global deny on other servers';
    ok decide(\@rules,  'data.read', {'server_id' => 3, 'dbname' => 'shop'}), 'server allow';
    ok !decide(\@rules, 'data.read', {'server_id' => 3, 'dbname' => 'hr'}),   'database deny beats server allow';
    ok decide(\@rules,  'data.read', {'server_id' => 3}), 'server itself';

    @rules =
        (rule('data.read', 'allow', 'server_id' => 3, 'dbname' => 'shop'), rule('data.read', 'deny', 'server_id' => 3, 'dbname' => 'sh*'));
    ok !decide(\@rules, 'data.read', {'server_id' => 3, 'dbname' => 'shop'}),  'tie between name and prefix: deny';
    ok !decide(\@rules, 'data.read', {'server_id' => 3, 'dbname' => 'shelf'}), 'prefix deny';
    @rules = (rule('data.read', 'deny', 'server_id' => 3), rule('data.read', 'allow', 'server_id' => 3, 'dbname' => 'test_*'));
    ok decide(\@rules,  'data.read', {'server_id' => 3, 'dbname' => 'test_1'}), 'database prefix allow beats server deny';
    ok !decide(\@rules, 'data.read', {'server_id' => 3, 'dbname' => 'prod'}),   'other databases denied';
};

subtest 'visibility' => sub {
    my $user  = {'id' => 1, 'is_admin' => 0};
    my @rules = (rule('tree.browse', 'allow', 'server_id' => 3), rule('tree.browse', 'deny', 'server_id' => 3, 'dbname' => 'hr'));
    ok $authz->visible($user,  \@rules, {'server_id' => 3, 'dbname' => 'shop'}), 'allowed on the server';
    ok !$authz->visible($user, \@rules, {'server_id' => 3, 'dbname' => 'hr'}),   'denied database hidden';
    ok !$authz->visible($user, \@rules, {'server_id' => 4, 'dbname' => 'shop'}), 'other server hidden';

    @rules = (rule('tree.browse', 'allow', 'server_id' => 3, 'dbname' => 'shop', 'schema' => 'sales'));
    ok $authz->visible($user,  \@rules, {'server_id' => 3, 'dbname' => 'shop'}), 'visible through a schema inside';
    ok !$authz->visible($user, \@rules, {'server_id' => 3, 'dbname' => 'hr'}),   'but not other databases';
    ok !$authz->visible(
        $user, [rule('tree.browse', 'deny', 'server_id' => 3, 'dbname' => 'shop', 'schema' => 'x')],
        {'server_id' => 3, 'dbname' => 'shop'},
        ),
        'a deny inside does not make visible';
    ok $authz->visible({'is_admin'  => 1},                  [], {'server_id' => 3, 'dbname' => 'hr'}), 'administrators see everything';
    ok !$authz->visible({'is_admin' => 1, 'disabled' => 1}, [], {'server_id' => 3, 'dbname' => 'hr'}), 'disabled users nothing';
};

subtest 'effective capabilities of a profile' => sub {
    my $user  = {'id' => 1, 'is_admin' => 0};
    my @rules = (
        rule('tree.browse',  'allow', 'server_id' => 3),
        rule('tree.browse',  'deny',  'server_id' => 3, 'dbname' => 'hr'),
        rule('monitor.view', 'allow', 'server_id' => 3),
        rule('query.run',    'allow', 'server_id' => 3, 'dbname' => 'shop'),
        rule('data.read',    'allow', 'server_id' => 3, 'dbname' => 'stock', 'schema' => 'public'),
    );
    is_deeply $authz->effective($user, \@rules, 3, [qw(hr shop stock)]), {
        'server'    => [qw(tree.browse monitor.view)],
        'databases' => {'shop' => [qw(tree.browse query.run monitor.view)], 'stock' => [qw(tree.browse data.read monitor.view)]},
        },
        'per server and visible database (server rules apply inside)';
    is_deeply $authz->effective($user, \@rules, 4, ['shop']), {'server' => [], 'databases' => {}}, 'other server';
    my $all = $authz->effective({'is_admin' => 1}, [], 3, ['hr']);
    is scalar @{$all->{'databases'}{'hr'}}, scalar Gagnastjori::Service::Authz->capabilities, 'administrators: everything';
};

subtest 'narrowest scope of a capability' => sub {
    my $class = 'Gagnastjori::Service::Authz';
    is $class->scope_error('data.read',    {'server_id' => 1, 'dbname' => 'x'}), undef, 'data.read per database';
    is $class->scope_error('query.run',    {'server_id' => 1, 'dbname' => 'x'}), undef, 'query.run per database';
    is $class->scope_error('monitor.view', {'server_id' => 1}), undef, 'monitor.view per server';
    like $class->scope_error('monitor.view', {'server_id' => 1, 'dbname' => 'x'}), qr/per\ server\ at\ most/x, 'but not per database';
    like $class->scope_error('terminal.use', {'server_id' => 1, 'dbname' => 'x'}), qr/REVOKE\ CONNECT/x,
        'terminal: hint at psql \c';
    like $class->scope_error('app.admin', {'server_id' => 1}), qr/only\ be\ granted\ globally/x, 'app.admin global';
    is $class->scope_error('app.admin', {}), undef, 'global rules always fit';
};

# Requests of a user with scoped rules
my $worker = $app->users->add('worker', $app->passwords->hash('worker-password-1'));
my $group  = $app->groups->add('Scoped');
$app->groups->add_member($group, $worker);
my $server = $app->add_server({'name' => 'Prod',  'host' => '127.0.0.1', 'port' => 1}, {'username' => 'u'});
my $other  = $app->add_server({'name' => 'Other', 'host' => '127.0.0.1', 'port' => 1}, {'username' => 'u'});
$app->servers->assign($server, $group, $app->server_credentials->default_of($server)->{'id'});

sub rules (@rules) {
    $app->sqlite->db->delete('permissions', {'group_id' => $group});
    $app->groups->set_rule($group, $_->[0], $_->[1], {@{$_}[2 .. $#{$_}]}) for @rules;
    return;
}

my $client = Test::Mojo->new($app);
$client->post_ok('/api/login' => 'json' => {'username' => 'worker', 'password' => 'worker-password-1'})->status_is(200);
my %headers = ('X-CSRF-Token' => $client->tx->res->json('/csrf_token'));
my $base    = "/api/connections/$server";

# Status and error of a request, or "passed" if the permission check let it
# through (it then fails connecting to the server)
sub outcome ($method, $path, @body) {
    my $call = "${method}_ok";
    $client->$call($path => \%headers, @body);
    my $res = $client->tx->res;
    return 'passed' if $res->code == 400 && ($res->json('/error') // q{}) eq 'Could not connect to database server';
    return join q{ }, $res->code, $res->json('/error') // q{};
}

subtest 'hidden databases answer 404' => sub {
    rules(
        ['tree.browse', 'allow', 'server_id' => $server], ['tree.browse', 'deny', 'server_id' => $server, 'dbname' => 'hr'],
        ['data.read',   'allow', 'server_id' => $server, 'dbname' => 'shop'],
    );
    is outcome('get', "$base/db/shop/schemas"),                   'passed',                 'visible database';
    is outcome('get', "$base/db/hr/schemas"),                     '404 Database not found', 'hidden database';
    is outcome('get', "$base/db/hr/tables/s/t/data"),             '404 Database not found', 'even its data';
    is outcome('get', "$base/db/shop/tables/s/t/data"),           'passed',                 'data of the allowed database';
    is outcome('get', "$base/db/stock/tables/s/t/data"),          '403 Permission denied',  'visible, but no data.read';
    is outcome('get', "$base/databases"),                         'passed',                 'database list (filtered)';
    is outcome('get', "/api/connections/$other/db/shop/schemas"), '404 Database not found', 'rules of another server';
    is outcome('post', "$base/db/hr/query", 'json' => {'sql' => 'SELECT 1'}), '404 Database not found', 'query tool too';
    rules(['tree.browse', 'deny'], ['monitor.repair', 'allow', 'server_id' => $server], ['query.history', 'allow']);
    isnt outcome('post', "$base/db/hr/prepared/rollback", 'json' => {}), '404 Database not found',
        'capabilities of the whole server only connect to the database';
    isnt outcome('get', "$base/db/hr/history"), '404 Database not found', 'global ones neither';
};

subtest 'database scope of the routes' => sub {
    rules(
        ['tree.browse', 'allow', 'server_id' => $server], ['query.run', 'allow', 'server_id' => $server, 'dbname' => 'shop'],
        ['maintenance.view', 'allow', 'server_id' => $server, 'dbname' => 'test_*'],
    );
    is outcome('post', "$base/db/shop/query", 'json' => {'sql' => 'SELECT 1'}),  'passed',                'query.run on shop';
    is outcome('post', "$base/db/stock/query", 'json' => {'sql' => 'SELECT 1'}), '403 Permission denied', 'not on stock';
    is outcome('get', "$base/db/test_1/maintenance/status"),                     'passed',                'prefix rule';
    is outcome('get', "$base/db/shop/maintenance/status"),                       '403 Permission denied', 'prefix does not match';

    rules(['tree.browse', 'allow'], ['monitor.view', 'allow', 'server_id' => $server]);
    is outcome('get', "$base/stats"),                   'passed',                'monitor.view on the server';
    is outcome('get', "/api/connections/$other/stats"), '403 Permission denied', 'rule of another profile';
    rules(['monitor.view', 'allow']);
    is outcome('get', "/api/connections/$other/stats"), '404 Server not found', 'unassigned profile';
};

subtest 'routes outside a profile' => sub {
    rules(['ai.use', 'allow', 'server_id' => $server, 'dbname' => 'shop']);
    $client->get_ok('/api/ai/settings')->status_is(200, 'AI settings with ai.use on one database');
    $client->get_ok('/api/me')->json_is('/permissions' => ['ai.use']);
    rules(['ai.use', 'deny']);
    $client->get_ok('/api/ai/settings')->status_is(403);
};

subtest 'permissions of a profile' => sub {
    rules(['tree.browse', 'allow']);
    $client->get_ok("/api/connections/$other/permissions")->status_is(404, 'unassigned profile');
    $client->get_ok('/api/connections/999/permissions')->status_is(404, 'unknown profile');
    is outcome('get', "$base/permissions"), 'passed', 'needs the database list of the server';
};

done_testing;

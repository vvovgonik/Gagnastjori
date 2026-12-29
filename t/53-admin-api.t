# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# Administration API: users, groups, permissions, audit log
# (docs/berechtigungskonzept.md section 11)

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use Mojo::JSON;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $app = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}})->app;

my $boss_id = $app->users->add('boss', $app->passwords->hash('boss-password-123'), 'is_admin' => 1);
$app->users->add('worker', $app->passwords->hash('worker-password-1'));

sub login ($name, $password) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => $password})->status_is(200);
    return ($client, {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')});
}
my ($boss,   $headers)        = login('boss',   'boss-password-123');
my ($worker, $worker_headers) = login('worker', 'worker-password-1');

subtest 'administrators only' => sub {
    $worker->get_ok('/api/admin/users')->status_is(403)->json_is('/permission' => 'app.admin');
    $worker->get_ok('/api/admin/audit')->status_is(403);
    $worker->post_ok('/api/admin/groups' => $worker_headers => 'json' => {'name' => 'x'})->status_is(403);
    $boss->post_ok('/api/admin/groups' => 'json' => {'name' => 'x'})->status_is(403, 'CSRF token needed');
};

my $viewer = $app->groups->find_by_name('Viewer')->{'id'};
my $alice_id;

subtest 'users' => sub {
    $boss->post_ok('/api/admin/users' => $headers => 'json' => {'username' => 'alice', 'password' => 'short', 'group_ids' => [999]})
        ->status_is(422)
        ->json_has('/fields/password')
        ->json_like('/fields/group_ids' => qr/unknown\ group/x);
    $boss->post_ok('/api/admin/users' => $headers => 'json' => {'username' => 'Boss', 'password' => 'long-enough-pw-1'})
        ->status_is(422)
        ->json_is('/fields/username' => 'already exists');
    for my $flag ('false', 'yes', [], undef) {
        $boss->post_ok(
            '/api/admin/users' => $headers => 'json' => {'username' => 'eve', 'password' => 'long-enough-pw-1', 'is_admin' => $flag},)
            ->status_is(422)
            ->json_is('/fields' => {'is_admin' => 'must be true or false'});
    }
    $boss->post_ok('/api/admin/users' => $headers => 'json' => {'username' => " \t", 'password' => 'long-enough-pw-1'})
        ->status_is(422)
        ->json_has('/fields/username');
    $boss->post_ok(
        '/api/admin/users' => $headers => 'json' => {'username' => 'alice', 'password' => 'alice-password-1', 'group_ids' => [$viewer]},)
        ->status_is(201)
        ->json_is('/username'      => 'alice')
        ->json_is('/is_admin'      => Mojo::JSON->false)
        ->json_is('/groups/0/name' => 'Viewer');
    $alice_id = $boss->tx->res->json('/id');
    my ($alice) = login('alice', 'alice-password-1');
    $alice->get_ok('/api/me')->json_is('/permissions/0' => 'tree.browse');

    $boss->get_ok('/api/admin/users')->status_is(200);
    my ($listed) = grep { $_->{'username'} eq 'alice' } @{$boss->tx->res->json};
    is_deeply [map { $_->{'name'} } @{$listed->{'groups'}}], ['Viewer'], 'list with groups';

    $boss->put_ok("/api/admin/users/$alice_id" => $headers => 'json' => {'password' => 'new-alice-password'})->status_is(200);
    $alice->get_ok('/api/me')->status_is(401, 'session ends with the password');
    ($alice) = login('alice', 'new-alice-password');
    $boss->put_ok("/api/admin/users/$alice_id" => $headers => 'json' => {'is_admin' => 'yes'})
        ->status_is(422)
        ->json_has('/fields/is_admin');
    $boss->put_ok("/api/admin/users/$alice_id" => $headers => 'json' => {'disabled' => \1})
        ->status_is(200)
        ->json_is('/disabled' => Mojo::JSON->true);
    $alice->get_ok('/api/me')->status_is(401, 'session of a disabled user ends');
    $boss->put_ok("/api/admin/users/$alice_id" => $headers => 'json' => {'disabled' => \0})->status_is(200);
    $alice->get_ok('/api/me')->status_is(401, 'and does not come back');

    my ($elsewhere) = login('boss', 'boss-password-123');
    $boss->put_ok("/api/admin/users/$boss_id" => $headers => 'json' => {'password' => 'boss-password-123'})->status_is(200);
    $boss->get_ok('/api/me')->status_is(200, 'own password: this session goes on');
    $elsewhere->get_ok('/api/me')->status_is(401, 'the others end');

    $boss->put_ok("/api/admin/users/$alice_id/groups" => $headers => 'json' => [])->status_is(200)->json_is('/groups' => []);
    $boss->put_ok("/api/admin/users/$alice_id/groups" => $headers => 'json' => ['x'])->status_is(422);
    $boss->put_ok("/api/admin/users/$alice_id/groups" => $headers => 'json' => [$viewer, $viewer])
        ->status_is(200)
        ->json_is('/groups/0/name' => 'Viewer')
        ->json_hasnt('/groups/1');
    $boss->put_ok('/api/admin/users/999' => $headers => 'json' => {})->status_is(404);
};

subtest 'the last administrator stays' => sub {
    $boss->put_ok("/api/admin/users/$boss_id" => $headers => 'json' => {'is_admin' => \0})
        ->status_is(422)
        ->json_is('/error' => 'The last enabled administrator must stay one');
    $boss->put_ok("/api/admin/users/$boss_id" => $headers => 'json' => {'disabled' => \1})->status_is(422);
    $boss->delete_ok("/api/admin/users/$boss_id" => $headers)->status_is(422, 'not oneself');
    $boss->put_ok("/api/admin/users/$alice_id" => $headers => 'json' => {'is_admin' => \1})
        ->status_is(200)
        ->json_is('/is_admin' => Mojo::JSON->true);
    $boss->put_ok("/api/admin/users/$alice_id" => $headers => 'json' => {'disabled' => \1})->status_is(200, 'another admin is left');
    $boss->put_ok("/api/admin/users/$boss_id"  => $headers => 'json' => {'is_admin' => \0})
        ->status_is(422, 'the disabled admin does not count');
    $boss->put_ok("/api/admin/users/$alice_id" => $headers => 'json' => {'disabled' => \0, 'is_admin' => \0})->status_is(200);
    $boss->post_ok('/api/admin/users' => $headers => 'json' => {'username' => 'temp', 'password' => 'temp-password-12'})->status_is(201);
    my $temp = $boss->tx->res->json('/id');
    $boss->delete_ok("/api/admin/users/$temp" => $headers)->status_is(204);
    ok !$app->users->find($temp), 'deleted';
};

my $group_id;

subtest 'groups' => sub {
    $boss->post_ok('/api/admin/groups' => $headers => 'json' => {'name' => 'viewer'})
        ->status_is(422)
        ->json_is('/fields/name' => 'already exists');
    $boss->post_ok('/api/admin/groups' => $headers => 'json' => {'name' => 'Support', 'description' => 'First level'})
        ->status_is(201)
        ->json_is('/name'    => 'Support')
        ->json_is('/members' => 0);
    $group_id = $boss->tx->res->json('/id');
    $boss->put_ok("/api/admin/groups/$group_id" => $headers => 'json' => {'description' => q{}})
        ->status_is(200)
        ->json_is('/description' => undef);
    $boss->put_ok("/api/admin/groups/$group_id" => $headers => 'json' => {'name' => 'Viewer'})->status_is(422);
    $boss->get_ok('/api/admin/groups')->status_is(200);
    ok((grep { $_->{'name'} eq 'Support' } @{$boss->tx->res->json}), 'listed');
};

subtest 'permissions of a group' => sub {
    my $server = $app->add_server({'name' => 'Prod', 'host' => 'h'}, {'username' => 'u'});
    $boss->put_ok("/api/admin/users/$alice_id/groups" => $headers => 'json' => [$group_id])->status_is(200);

    $boss->get_ok("/api/admin/groups/$group_id/permissions")
        ->status_is(200)
        ->json_is('/rules'              => [])
        ->json_is('/members/0/username' => 'alice')
        ->json_has('/kinds/0');
    my %scope = map { $_->{'name'} => $_->{'scope'} } @{$boss->tx->res->json('/capabilities')};
    is $scope{'terminal.use'}, 'server', 'scope of the capabilities';

    my $put = sub (@rules) { $boss->put_ok("/api/admin/groups/$group_id/permissions" => $headers => 'json' => \@rules) };
    $put->(
        {'capability' => 'root.shell',   'effect' => 'allow'},
        {'capability' => 'tree.browse',  'effect' => 'maybe'},
        {'capability' => 'terminal.use', 'effect' => 'allow', 'server_id' => $server, 'dbname' => 'shop'},
        {'capability' => 'data.read',    'effect' => 'allow', 'kind'      => 'table'},
        {'capability' => 'ddl.drop',     'effect' => 'allow', 'kind'      => 'tablespace'},
        {'capability' => 'data.read',    'effect' => 'allow', 'server_id' => 999},
        {'capability' => 'data.read',    'effect' => 'allow', 'schema'    => 'x'},
    )->status_is(422);
    my $fields = $boss->tx->res->json('/fields');
    like $fields->{'0'}, qr/unknown\ capability/x,   'unknown capability';
    like $fields->{'1'}, qr/allow\ or\ deny/x,       'effect';
    like $fields->{'2'}, qr/REVOKE\ CONNECT/x,       'terminal per server';
    like $fields->{'3'}, qr/only\ ddl/x,             'kind only for ddl';
    like $fields->{'4'}, qr/unknown\ object\ kind/x, 'unknown kind';
    like $fields->{'5'}, qr/unknown\ server/x,       'unknown server';
    like $fields->{'6'}, qr/needs/x,                 'schema without database';
    $put->({'capability' => 'tree.browse', 'effect' => 'allow'}, {'capability' => 'tree.browse', 'effect' => 'deny'})
        ->status_is(422)
        ->json_like('/fields/1' => qr/twice/x);

    $put->(
        {'capability' => 'tree.browse', 'effect' => 'allow'},
        {
            'capability' => 'data.read', 'effect' => 'allow', 'server_id' => $server, 'dbname' => 'shop', 'schema' => 'sales',
            'object'     => 'tmp_*',
        },
        {'capability' => 'ddl.drop', 'effect' => 'deny', 'kind' => 'table', 'dbname' => q{}},
    )->status_is(200);
    my ($read) = grep { $_->{'capability'} eq 'data.read' } @{$boss->tx->res->json('/rules')};
    is $read->{'object'}, 'tmp_*', 'scoped rule stored';
    my $alice = $app->users->find($alice_id);
    my $rules = $app->authz->rules($alice);
    ok $app->authz->allowed(
        $alice, $rules, 'data.read',
        {'server_id' => $server, 'dbname' => 'shop', 'schema' => 'sales', 'object' => 'tmp_1'},
        ),
        'rule in effect';
    is scalar @{$rules}, 3, 'empty strings count as not set';
    $put->()->status_is(200)->json_is('/rules' => []);
    $boss->get_ok('/api/admin/groups/999/permissions')->status_is(404);
    $app->servers->remove($server);
};

subtest 'deleting a group' => sub {
    $boss->delete_ok("/api/admin/groups/$group_id" => $headers)->status_is(204);
    ok !$app->groups->find($group_id), 'gone';
    is_deeply $app->groups->of_user($alice_id), [], 'membership gone';
};

subtest 'audit log' => sub {
    $worker->get_ok('/api/connections/1/stats'); # denied
    $app->audit_log->add({
            'user_id' => $boss_id, 'action' => 'terminal.start', 'capability' => 'terminal.use', 'target' => {'server_id' => 1},
        },
    );

    $boss->get_ok('/api/admin/audit')->status_is(200)->json_is('/has_more' => Mojo::JSON->false);
    my $entries = $boss->tx->res->json('/entries');
    is $entries->[0]{'action'},   'terminal.start', 'newest first';
    is $entries->[0]{'username'}, 'boss',           'user name';
    is_deeply $entries->[0]{'target'}, {'server_id' => 1}, 'target decoded';

    my $actions = sub ($query) {
        $boss->get_ok("/api/admin/audit?$query")->status_is(200);
        return [map { $_->{'action'} } @{$boss->tx->res->json('/entries')}];
    };
    is_deeply $actions->('category=privileged'), ['terminal.start'], 'privileged actions';
    my @denied = @{$actions->('category=denied')};
    ok @denied && !grep({ $_ ne 'denied' } @denied), 'denials';
    my @admin = @{$actions->('category=admin')};
    ok((grep { $_ eq 'admin.user_add' } @admin) && (grep { $_ eq 'admin.permissions' } @admin), 'administrative changes of the API');
    is_deeply $actions->('search=terminal'), ['terminal.start'], 'search';
    ok !@{$actions->("user_id=$alice_id")}, 'by user';
    is scalar @{$actions->('category=admin&limit=2')}, 2, 'limit';
    is $boss->tx->res->json('/has_more'),              1, 'more entries';
    is scalar @{$actions->('from=2999-01-01')},        0, 'from';
    $boss->get_ok('/api/admin/audit?category=other')->status_is(422);
    $boss->get_ok('/api/admin/audit?from=yesterday')->status_is(422);
};

done_testing;

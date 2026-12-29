# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use Mojo::File qw(tempfile);
use Mojo::JSON qw(decode_json);
use Mojo::SQLite;
use Gagnastjori::Service::Authz qw(decide);

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}});
my $app  = $test->app;

subtest 'rule evaluation' => sub {
    my $rule  = sub ($effect, %scope) { return {'capability' => 'data.read', 'effect' => $effect, %scope}; };
    my %table = ('server_id' => 3, 'dbname' => 'shop', 'schema' => 'sales', 'object' => 'orders');

    ok !decide([],                                  'data.read',  \%table), 'no rule: denied';
    ok decide([$rule->('allow')],                   'data.read',  \%table), 'global allow';
    ok !decide([$rule->('allow')],                  'data.write', \%table), 'other capability';
    ok !decide([$rule->('allow'), $rule->('deny')], 'data.read',  \%table), 'deny wins at equal specificity';

    my @rules =
        ($rule->('allow', 'server_id' => 3, 'dbname' => 'shop'), $rule->('deny', 'server_id' => 3, 'dbname' => 'shop', 'schema' => 'hr'));
    ok decide(\@rules,  'data.read', \%table),                       'database allowed';
    ok !decide(\@rules, 'data.read', {%table, 'schema' => 'hr'}),    'more specific deny wins';
    ok !decide(\@rules, 'data.read', {%table, 'dbname' => 'other'}), 'other database not covered';
    ok !decide(\@rules, 'data.read', {'server_id' => 3}),            'rule for a database does not cover the server';
    ok !decide(\@rules, 'data.read', {%table, 'server_id' => 4}),    'other server';

    @rules = ($rule->('deny'), $rule->('allow', 'server_id' => 3));
    ok decide(\@rules,  'data.read', \%table),            'narrower allow beats a global deny';
    ok !decide(\@rules, 'data.read', {'server_id' => 5}), 'global deny elsewhere';

    @rules = ($rule->('allow', 'server_id' => 3, 'dbname' => 'shop', 'schema' => 'tmp_*'));
    ok decide(\@rules,  'data.read', {%table, 'schema' => 'tmp_x'}), 'prefix wildcard';
    ok !decide(\@rules, 'data.read', {%table, 'schema' => 'TMP_x'}), 'names are case-sensitive';
    ok !decide(\@rules, 'data.read', {%table, 'schema' => 'tmp'}),   'prefix must be complete';

    @rules = ({'capability' => 'ddl.drop', 'effect' => 'allow'}, {'capability' => 'ddl.drop', 'effect' => 'deny', 'kind' => 'table'});
    ok decide(\@rules,  'ddl.drop', {%table, 'kind' => 'index'}), 'kind: other kinds allowed';
    ok !decide(\@rules, 'ddl.drop', {%table, 'kind' => 'table'}), 'kind: denied for tables';

    my $authz = $app->authz;
    ok $authz->allowed({'is_admin'  => 1},                  [], 'terminal.use'), 'administrators may everything';
    ok !$authz->allowed({'is_admin' => 1, 'disabled' => 1}, [], 'tree.browse'),  'disabled users nothing';
    ok !$authz->allowed(undef, [], 'tree.browse'), 'no user, no right';
    is_deeply $authz->available({'is_admin' => 0}, [$rule->('allow', 'server_id' => 1), {'capability' => 'ddl.drop', 'effect' => 'deny'}]),
        ['data.read'], 'available: allowed somewhere, not only denied';
};

subtest 'every API route declares its permission' => sub {
    my %public = map { $_ => 1 } qw(/api/login /api/health);
    my @missing;
    my $walk;
    $walk = sub ($route, $defaults) {
        my %stash = (%{$defaults}, %{$route->to});
        if (!@{$route->children}) {
            my $path = $route->to_string;
            push @missing, $path if $path =~ m{\A/api/}x && !$public{$path} && !defined $stash{'perm'};
            return;
        }
        $walk->($_, \%stash) for @{$route->children};
        return;
    };
    $walk->($app->routes, {});
    is_deeply \@missing, [], 'no route without permission';
    my @unknown = grep { !Gagnastjori::Service::Authz->is_capability($_) && $_ ne 'authenticated' }
        map { $_->to->{'perm'} // () } _endpoints($app->routes);
    is_deeply \@unknown, [], 'only known capabilities';
};

sub _endpoints ($route) {
    return @{$route->children} ? map { _endpoints($_) } @{$route->children} : ($route);
}

my $worker = $app->users->add('worker', $app->passwords->hash('worker-password-1'));
my $admin  = $app->users->add('boss',   $app->passwords->hash('boss-password-12'), 'is_admin' => 1);
my $probe  = $app->groups->add('Probe');
$app->groups->add_member($probe, $worker);

sub rules (@capabilities) {
    $app->sqlite->db->delete('permissions', {'group_id' => $probe});
    $app->groups->set_rule($probe, $_, 'allow') for @capabilities;
    return;
}

sub login ($name, $password) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => $password})->status_is(200);
    return ($client, {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')});
}

my ($client, $headers) = login('worker', 'worker-password-1');

# Server 999 does not exist: allowed requests answer 404 (or reject the body)
# without connecting, denied ones 403
my $conn   = '/api/connections/999';
my $dbpath = "$conn/db/shop";
my @cases  = (
    ['get',    "$conn/databases",                      'tree.browse'],
    ['get',    "$conn/tree/roles",                     'tree.browse'],
    ['get',    "$dbpath/schemas",                      'tree.browse'],
    ['get',    "$dbpath/tables/s/t/columns",           'tree.browse'],
    ['get',    "$dbpath/ddl/table?schema=s&name=t",    'tree.browse'],
    ['get',    "$dbpath/erd",                          'tree.browse'],
    ['get',    "$dbpath/tables/s/t/data",              'data.read'],
    ['patch',  "$dbpath/tables/s/t/data",              'data.write', {}],
    ['post',   "$dbpath/tables/s/t/data",              'data.write', {}],
    ['delete', "$dbpath/tables/s/t/data",              'data.write', {}],
    ['post',   "$dbpath/query",                        'query.run',  {'sql' => 'SELECT 1'}],
    ['post',   "$dbpath/query/cancel",                 'query.run',  {}],
    ['get',    "$dbpath/history",                      'query.history'],
    ['post',   "$dbpath/ddl/table",                    'ddl.create',  {}],
    ['patch',  "$dbpath/ddl/table",                    'ddl.alter',   {}],
    ['delete', "$dbpath/ddl/table",                    'ddl.drop',    {}],
    ['post',   "$dbpath/ddl/table/action/truncate",    'ddl.action',  {}],
    ['post',   "$conn/ddl/database",                   'ddl.create',  {}],
    ['post',   "$conn/ddl/role",                       'role.manage', {}],
    ['delete', "$conn/ddl/role",                       'role.manage', {}],
    ['get',    "$dbpath/maintenance/status",           'maintenance.view'],
    ['post',   "$dbpath/maintenance/vacuum",           'maintenance.run', {}],
    ['get',    "$conn/stats",                          'monitor.view'],
    ['get',    "$conn/wraparound",                     'monitor.view'],
    ['post',   "$conn/pids/123/cancel",                'monitor.cancel', {'terminate' => \0}],
    ['post',   "$conn/replication-slots/drop",         'monitor.repair', {}],
    ['post',   "$dbpath/prepared/rollback",            'monitor.repair', {}],
    ['get',    "$conn/log",                            'serverlog.view'],
    ['post',   "$conn/log/rotate",                     'serverlog.rotate', {}],
    ['get',    '/api/ai/settings',                     'ai.use'],
    ['post',   "$dbpath/ai/sql",                       'ai.use', {}],
    ['get',    '/api/admin/servers',                   'app.admin'],
    ['post',   '/api/admin/servers',                   'app.admin', {}],
    ['put',    '/api/admin/servers/999',               'app.admin', {}],
    ['delete', '/api/admin/servers/999',               'app.admin'],
    ['post',   '/api/admin/servers/test',              'app.admin', {}],
    ['put',    '/api/admin/servers/999/access',        'app.admin', []],
    ['post',   '/api/admin/servers/999/credentials',   'app.admin', {}],
    ['put',    '/api/admin/servers/999/credentials/1', 'app.admin', {}],
    ['delete', '/api/admin/servers/999/credentials/1', 'app.admin'],
);

sub request ($method, $path, $body) {
    my $call = "${method}_ok";
    return defined $body ? $client->$call($path => $headers, 'json' => $body) : $client->$call($path => $headers);
}

subtest 'routes require their permission' => sub {
    for my $case (@cases) {
        my ($method, $path, $capability, $body) = @{$case};
        my $label = uc($method) . " $path";

        # Routes of a database need it to be visible (tree.browse) as well
        my @visible = index($path, "$dbpath/") == 0 && $capability ne 'tree.browse' ? ('tree.browse') : ();
        rules(@visible);
        if (index($path, "$dbpath/") == 0 && !@visible) {
            request($method, $path, $body)->status_is(404, "$label hidden without $capability")->json_is('/error' => 'Database not found');
        } else {
            request($method, $path, $body)
                ->status_is(403, "$label denied without $capability")
                ->json_is('/permission' => $capability)
                ->json_is('/error'      => 'Permission denied');
        }
        rules(@visible, $capability);
        request($method, $path, $body);
        isnt $client->tx->res->code,           403,                  "$label allowed with $capability";
        isnt $client->tx->res->json('/error'), 'Database not found', "$label: database visible";
    }
    is_deeply $app->connmgr->stats, [], 'no connection was opened';
};

subtest 'roles are not ordinary DDL objects' => sub {
    rules(qw(ddl.create ddl.drop));
    request('post', "$conn/ddl/role", {})->status_is(403)->json_is('/permission' => 'role.manage');
    rules('tree.browse');
    request('get', "$conn/ddl/role?name=x", undef);
    isnt $client->tx->res->code, 403, 'role properties need only tree.browse';
};

subtest 'routine bodies are queries (#150)' => sub {
    my $body = {'values' => {'definition' => 'CREATE FUNCTION s.f() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$'}};
    rules(qw(tree.browse ddl.create ddl.alter));
    request('post',  "$dbpath/ddl/function", $body)->status_is(403)->json_is('/permission' => 'query.run');
    request('patch', "$dbpath/ddl/function", {'target' => {'schema' => 's', 'name' => 'f'}, 'changes' => {'definition' => 'x'}})
        ->status_is(403)
        ->json_is('/permission' => 'query.run');
    request('patch', "$dbpath/ddl/function", {'target' => {'schema' => 's', 'name' => 'f'}, 'changes' => {'comment' => 'x'}});
    isnt $client->tx->res->json('/permission'), 'query.run', 'attribute changes need no query.run';
    rules(qw(tree.browse ddl.create ddl.alter query.run));
    request('post', "$dbpath/ddl/function", $body);
    isnt $client->tx->res->code, 403, 'allowed with query.run';
};

subtest 'pg_terminate_backend needs monitor.terminate' => sub {
    rules('monitor.cancel');
    request('post', "$conn/pids/123/cancel", {'terminate' => \1})->status_is(403)->json_is('/permission' => 'monitor.terminate');
    rules(qw(monitor.cancel monitor.terminate));
    request('post', "$conn/pids/123/cancel", {'terminate' => \1});
    isnt $client->tx->res->code, 403, 'allowed with both';
};

subtest 'sample rows for the AI assistant' => sub {
    rules('ai.use');
    $client->get_ok('/api/ai/settings')->status_is(200)->json_is('/sample_rows_allowed' => Mojo::JSON->false);
    $client->put_ok('/api/ai/settings' => $headers, 'json' => {'sample_rows' => \1})
        ->status_is(403)
        ->json_is('/permission' => 'ai.sample_rows');
    $client->put_ok('/api/ai/settings' => $headers, 'json' => {'sample_rows' => \0})->status_is(200, 'switching off is fine');
    rules(qw(ai.use ai.sample_rows));
    $client->put_ok('/api/ai/settings' => $headers, 'json' => {'sample_rows' => \1})
        ->status_is(200)
        ->json_is('/sample_rows'         => Mojo::JSON->true)
        ->json_is('/sample_rows_allowed' => Mojo::JSON->true);
};

subtest 'EXPLAIN ANALYZE in the AI optimizer runs the statement' => sub {
    my $optimize = sub ($sql, $mode) {
        return request('post', "$dbpath/ai/optimize", {'sql' => $sql, 'plan_mode' => $mode});
    };
    rules(qw(tree.browse ai.use));
    $optimize->('DELETE FROM t', 'explain');
    isnt $client->tx->res->code, 403, 'EXPLAIN only: ai.use is enough';
    $optimize->('SELECT 1', 'analyze')->status_is(403)->json_is('/permission' => 'query.run');
    rules(qw(tree.browse ai.use query.run));
    $optimize->('SELECT 1', 'analyze');
    isnt $client->tx->res->code, 403, 'query with query.run';
    $optimize->('DELETE FROM t',                                         'analyze')->status_is(403)->json_is('/permission' => 'data.write');
    $optimize->('WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d', 'analyze')
        ->status_is(403, 'data change inside WITH')
        ->json_is('/permission' => 'data.write');
    rules(qw(tree.browse ai.use query.run data.write));
    $optimize->('DELETE FROM t', 'analyze');
    isnt $client->tx->res->code, 403, 'data change with data.write';
};

subtest 'query parameters do not change the target' => sub {
    $app->sqlite->db->delete('permissions', {'group_id' => $probe});

    # servers.id is a foreign key: a profile to scope to
    my $own = $app->add_server({'name' => 'w', 'host' => 'h'}, {'username' => 'u'});
    $app->servers->assign($own, $probe, $app->server_credentials->default_of($own)->{'id'});
    $app->groups->set_rule($probe, 'tree.browse',  'allow', {'server_id' => $own, 'dbname' => 'x'});
    $app->groups->set_rule($probe, 'monitor.view', 'allow', {'server_id' => $own, 'dbname' => 'x'});
    $client->get_ok("/api/connections/$own/stats?dbname=x")->status_is(403, 'server-level route stays server-level');
    $client->get_ok("/api/connections/$own/databases")->status_isnt(403, 'database list with a visible database');
    $client->get_ok("/api/connections/$own/db/x/schemas")->status_isnt(403, 'database x allowed');
    $client->get_ok("/api/connections/$own/db/y/schemas?dbname=x")->status_is(404, 'other database hidden');
    $app->servers->remove($own);
};

subtest 'everyone logged in' => sub {
    rules();
    $client->get_ok('/api/connections')->status_is(200);
    $client->get_ok('/api/me')->status_is(200)->json_is('/is_admin' => Mojo::JSON->false)->json_is('/permissions' => []);
    $client->put_ok('/api/me/theme' => $headers, 'json' => {'theme' => 'dark'})->status_is(200);
    $client->get_ok('/api/connections/999')->status_is(404);
};

subtest 'permissions in /api/me' => sub {
    rules(qw(tree.browse terminal.use serverlog.view ai.use));
    $client->get_ok('/api/me')
        ->status_is(200)
        ->json_is('/permissions' => [qw(tree.browse serverlog.view ai.use)], 'terminal is switched off in the configuration')
        ->json_is('/terminal'    => Mojo::JSON->false)
        ->json_is('/server_log'  => Mojo::JSON->true)
        ->json_is('/ai'          => Mojo::JSON->true);

    my ($boss) = login('boss', 'boss-password-12');
    $boss->get_ok('/api/me')->json_is('/is_admin' => Mojo::JSON->true)->json_has('/permissions/0');
    my @all = @{$boss->tx->res->json('/permissions')};
    ok !(grep { $_ eq 'terminal.use' } @all), 'administrators too are capped by the configuration';
    ok((grep { $_ eq 'app.admin' } @all), 'administrators have app.admin');
    $boss->post_ok('/api/admin/servers' => {'X-CSRF-Token' => $boss->tx->res->json('/csrf_token')}, 'json' => {})
        ->status_isnt(403, 'administrators manage profiles');
};

subtest 'denials are audited' => sub {
    rules();
    $client->get_ok("$conn/stats")->status_is(403);
    my ($entry) = @{$app->audit_log->list('user_id' => $worker, 'action' => 'denied', 'limit' => 1)};
    is $entry->{'capability'}, 'monitor.view', 'capability';
    my $target = decode_json($entry->{'target'});
    is $target->{'server_id'}, 999,                          'target';
    is $target->{'path'},      '/api/connections/999/stats', 'path';
};

subtest 'disabled users' => sub {
    my @ended;
    $app->hook('after_logout' => sub ($c, $session_id) { push @ended, $session_id; });
    $app->users->set_disabled($worker, 1);
    $client->get_ok('/api/me')->status_is(401, 'running session ends');
    is scalar @ended, 1, 'its connections are released';
    $client->get_ok('/api/me')->status_is(401, 'and stays ended');
    $test->post_ok('/api/login' => 'json' => {'username' => 'worker', 'password' => 'worker-password-1'})
        ->status_is(403)
        ->json_is('/error' => 'Account disabled');
    $test->post_ok('/api/login' => 'json' => {'username' => 'worker', 'password' => 'wrong-password-1'})
        ->status_is(401, 'wrong password: no hint about the account');
    $app->users->set_disabled($worker, 0);
    login('worker', 'worker-password-1');
};

subtest 'migration makes existing users administrators' => sub {
    my $file = tempfile;
    my $old  = Mojo::SQLite->new->from_filename($file->to_string);
    $old->migrations->name('gagnastjori')->from_file($app->home->child('migrations', 'gagnastjori.sql'))->migrate(8);
    $old->db->insert('users', {'username' => 'legacy', 'password_hash' => 'x'});
    $old->migrations->migrate;
    my $legacy = $old->db->select('users', undef, {'username' => 'legacy'})->hash;
    is $legacy->{'is_admin'},                                      1, 'administrator';
    is $legacy->{'disabled'},                                      0, 'enabled';
    is $old->db->query('SELECT count(*) FROM groups')->array->[0], 4, 'predefined groups';
    $old->migrations->migrate(8);
    ok !(grep { $_ eq 'is_admin' } keys %{$old->db->select('users')->hash}), 'down migration';
};

done_testing;

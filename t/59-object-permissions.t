# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# Permissions per schema, object and object kind (docs/berechtigungskonzept.md,
# sections 5 and 7.1): routes, objects in the request body (DDL,
# maintenance). Requests the permission check lets through fail later when
# connecting to the (unreachable) server.

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use Gagnastjori::Service::Authz qw(decide);
use Gagnastjori::Service::DDL::Table;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $app   = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}})->app;
my $authz = $app->authz;
my $class = 'Gagnastjori::Service::Authz';

subtest 'hidden levels' => sub {
    my $user  = {'id' => 1, 'is_admin' => 0};
    my @rules = (
        {'capability' => 'tree.browse', 'effect' => 'allow', 'server_id' => 3},
        {'capability' => 'tree.browse', 'effect' => 'deny',  'server_id' => 3, 'dbname' => 'shop', 'schema' => 'hr'},
        {
            'capability' => 'tree.browse', 'effect' => 'deny', 'server_id' => 3, 'dbname' => 'shop', 'schema' => 'sales',
            'object'     => 'secret_*',
        },
    );
    my %shop = ('server_id' => 3, 'dbname' => 'shop');
    is $authz->hidden($user, \@rules, {%shop, 'schema' => 'sales', 'object' => 'orders'}), undef,              'visible table';
    is $authz->hidden($user, \@rules, {%shop, 'schema' => 'hr', 'object' => 'staff'}),     'Schema not found', 'table in a hidden schema';
    is $authz->hidden($user, \@rules, {%shop, 'schema' => 'sales', 'object' => 'secret_pay'}), 'Object not found',   'hidden table';
    is $authz->hidden($user, \@rules, {'server_id' => 4, 'dbname' => 'shop'}),                 'Database not found', 'other server';
    is $authz->hidden({'is_admin' => 1}, [], {%shop, 'schema' => 'hr'}),                       undef, 'administrators see everything';
};

subtest 'scopes from command line options' => sub {
    my $prod  = $app->add_server({'name' => 'Prod', 'host' => 'h'}, {'username' => 'u'});
    my $scope = sub (%options) {
        return eval { $class->scope_from_options($app->servers, \%options) } // $@;
    };
    is_deeply $scope->('server' => 'Prod', 'db' => 'shop', 'schema' => 'sales', 'object' => 'tmp_*', 'kind' => 'table'),
        {'server_id' => $prod, 'dbname' => 'shop', 'schema' => 'sales', 'object' => 'tmp_*', 'kind' => 'table'}, 'complete scope';
    like $scope->('server' => 'Prod', 'schema' => 'sales'),             qr/--schema\ needs\ --db/x,     'schema needs a database';
    like $scope->('server' => 'Prod', 'db' => 'shop', 'object' => 't'), qr/--object\ needs\ --schema/x, 'object needs a schema';
    like $scope->('kind' => 'tablespace'),                              qr/Unknown\ object\ kind/x,     'unknown kind';
    like $scope->('kind' => 'role'),                                    qr/Unknown\ object\ kind/x,     'roles have role.manage';
    is_deeply $scope->('kind' => 'index'), {'kind' => 'index'}, 'kind without scope';
    like $class->scope_error('data.read', {'kind' => 'table'}), qr/only\ ddl/x, 'kind only for DDL';
    is $class->scope_error('ddl.drop', {'server_id' => 1, 'dbname' => 'd', 'schema' => 's', 'object' => 'o', 'kind' => 'index'}), undef,
        'ddl.drop per object and kind';
    like $class->scope_error('query.run', {'server_id' => 1, 'dbname' => 'd', 'schema' => 's'}), qr/per\ database\ at\ most/x,
        'query.run not per schema';
    $app->servers->remove($prod);
};

# Requests of a user with object rules
my $worker = $app->users->add('worker', $app->passwords->hash('worker-password-1'));
my $group  = $app->groups->add('Objects');
$app->groups->add_member($group, $worker);
my $server = $app->add_server({'name' => 'Prod', 'host' => '127.0.0.1', 'port' => 1}, {'username' => 'u'});
$app->servers->assign($server, $group, $app->server_credentials->default_of($server)->{'id'});
my %shop = ('server_id' => $server, 'dbname' => 'shop');

sub rules (@rules) {
    $app->sqlite->db->delete('permissions', {'group_id' => $group});
    $app->groups->set_rule($group, $_->[0], $_->[1], {%shop, @{$_}[2 .. $#{$_}]}) for @rules;
    return;
}

my $client = Test::Mojo->new($app);
$client->post_ok('/api/login' => 'json' => {'username' => 'worker', 'password' => 'worker-password-1'})->status_is(200);
my %headers = ('X-CSRF-Token' => $client->tx->res->json('/csrf_token'));
my $db_url  = "/api/connections/$server/db/shop";

sub outcome ($method, $path, @body) {
    my $call = "${method}_ok";
    $client->$call($path => \%headers, @body);
    my $res = $client->tx->res;
    return 'passed' if $res->code == 400 && ($res->json('/error') // q{}) eq 'Could not connect to database server';
    return join q{ }, $res->code, $res->json('/error') // q{};
}

my @browse = (
    ['tree.browse', 'allow'], ['tree.browse', 'deny', 'schema' => 'hr'],
    ['tree.browse', 'deny', 'schema' => 'sales', 'object' => 'secret_*'],
);

subtest 'routes with schema and table' => sub {
    rules(@browse, ['data.read', 'allow', 'schema' => 'sales', 'object' => 'orders'], ['maintenance.view', 'allow']);
    is outcome('get', "$db_url/schemas/sales/relations"),            'passed',                'visible schema';
    is outcome('get', "$db_url/schemas/hr/relations"),               '404 Schema not found',  'hidden schema';
    is outcome('get', "$db_url/tables/sales/orders/data"),           'passed',                'data.read on the table';
    is outcome('get', "$db_url/tables/sales/items/data"),            '403 Permission denied', 'not on another table';
    is outcome('get', "$db_url/tables/sales/secret_pay/columns"),    '404 Object not found',  'hidden table';
    is outcome('get', "$db_url/tables/hr/staff/data"),               '404 Schema not found',  'table of a hidden schema';
    is outcome('get', "$db_url/ddl/table?schema=hr&name=staff"),     '404 Schema not found',  'properties of a hidden object';
    is outcome('get', "$db_url/ddl/table?schema=sales&name=orders"), 'passed',                'properties of a visible one';
    is outcome('get', "$db_url/maintenance/status?schema=hr"),       '404 Schema not found',  'maintenance status of a hidden schema';
    is outcome('get', "$db_url/erd?schema=hr"),                      '404 Schema not found',  'ERD of a hidden schema';
};

subtest 'DDL targets in the body' => sub {
    rules(
        @browse, ['ddl.drop', 'allow', 'schema' => 'sales', 'object' => 'tmp_*'], ['ddl.create', 'allow', 'schema' => 'sales'],
        ['ddl.alter', 'allow', 'schema' => 'sales', 'object' => 'tmp_*'],
    );
    my $drop = sub ($kind, %target) { outcome('delete', "$db_url/ddl/$kind", 'json' => {'target' => \%target}) };
    is $drop->('table', 'schema' => 'sales', 'name' => 'tmp_x'),    'passed',                'drop allowed by prefix';
    is $drop->('table', 'schema' => 'sales', 'name' => 'orders'),   '403 Permission denied', 'other table';
    is $drop->('table', 'schema' => 'hr',    'name' => 'tmp_x'),    '404 Schema not found',  'hidden schema';
    is $drop->('table', 'schema' => 'sales', 'name' => 'secret_x'), '404 Object not found',  'hidden table';
    is $drop->('index', 'schema' => 'sales', 'name' => 'orders_idx', 'table' => 'tmp_x'), '403 Permission denied',
        'the index name counts, not a table sent along';
    is $drop->('column', 'schema' => 'sales', 'table' => 'tmp_x', 'name' => 'c'), 'passed', 'columns belong to their table';
    is outcome(
        'post',
        "$db_url/ddl/table/action/truncate",
        'json' => {
            'target' => {
                'schema' => 'sales', 'name' => 'orders',
                'tables' => [{'schema' => 'sales', 'name' => 'tmp_a'}],
            },
        },
        ),
        '403 Permission denied',
        'a tables list is not read for truncate: the named table counts';

    # Only a table drop reads several objects from tables (issue #2)
    my $delete = sub ($kind, $target) { outcome('delete', "$db_url/ddl/$kind", 'json' => {'target' => $target}) };
    is $delete->('view', {'schema' => 'sales', 'name' => 'orders', 'tables' => []}), '403 Permission denied',
        'view: empty tables list cannot hide the named view';
    is $delete->('view', {'schema' => 'sales', 'name' => 'orders', 'tables' => [{'schema' => 'sales', 'name' => 'tmp_x'}]}),
        '403 Permission denied', 'view: an allowed table in tables does not count';
    is $delete->('view', {'schema' => 'hr', 'name' => 'x', 'tables' => []}), '404 Schema not found', 'view: hidden schema, empty tables';
    is Gagnastjori::Service::DDL::Table->label({'schema' => 'sales', 'name' => 'tmp_a', 'tables' => ['x']}), 'sales.tmp_a',
        'label names the object itself, not a tables list';
    is $delete->('table', {'tables' => []}),              '422 Invalid input', 'table drop: empty tables list refused';
    is $delete->('table', {'tables' => ['sales.tmp_a']}), '422 Invalid input', 'table drop: tables of strings refused';
    is $delete->('table', {'tables' => [{'schema' => 'sales', 'name' => 'tmp_a'}, {'schema' => 'sales', 'name' => 'orders'}]}),
        '403 Permission denied', 'table drop: one denied table fails all';
    is $delete->('table', {'tables' => [{'schema' => 'sales', 'name' => 'tmp_a'}, {'schema' => 'hr', 'name' => 'staff'}]}),
        '404 Schema not found', 'table drop: one hidden table fails all';
    is $delete->('table', {'tables' => [{'schema' => 'sales', 'name' => 'tmp_a'}]}), 'passed', 'table drop: every table allowed';

    my $create = sub (%values) { outcome('post', "$db_url/ddl/table", 'json' => {'values' => \%values}) };
    is $create->('schema' => 'sales',  'name' => 'new'), 'passed',                'create in the schema';
    is $create->('schema' => 'public', 'name' => 'new'), '403 Permission denied', 'not in another schema';
    is outcome(
        'post', "$db_url/ddl/table",
        'json' => {'values' => [{'schema' => 'sales', 'name' => 'a'}, {'schema' => 'public', 'name' => 'b'}]},
        ),
        '403 Permission denied', 'several at once: every one';
    is $create->('schema' => 'hr', 'name' => 'new'), '404 Schema not found', 'not in a hidden schema';
    is outcome('post', "$db_url/ddl/schema", 'json' => {'values' => {'name' => 'sales'}}), 'passed',
        'a schema: the schema itself (new, so only the database must be visible)';

    my $alter = sub (%changes) {
        outcome('patch', "$db_url/ddl/table", 'json' => {'target' => {'schema' => 'sales', 'name' => 'tmp_a'}, 'changes' => \%changes});
    };
    is $alter->('comment' => 'x'),      'passed',                'alter allowed';
    is $alter->('name'    => 'tmp_b'),  'passed',                'rename within the allowed names';
    is $alter->('name'    => 'orders'), '403 Permission denied', 'rename to a name outside';
    is $alter->('schema'  => 'hr'),     '404 Schema not found',  'move into a hidden schema';
};

# A copy creates a table and, with data, reads the rows of the source (issue #4)
subtest 'table copy' => sub {
    my $copy = sub (%options) {
        outcome(
            'post', "$db_url/ddl/table/action/copy",
            'json' => {'target' => {'schema' => 'sales', 'name' => 'orders'}, 'options' => \%options},
        );
    };
    my @action = ('ddl.action', 'allow', 'schema' => 'sales', 'object' => 'orders');
    rules(@browse, \@action, ['data.read', 'allow']);
    is $copy->('name' => 'tmp_a'), '403 Permission denied', 'needs ddl.create, not only the action on the source';

    rules(@browse, \@action, ['ddl.create', 'allow', 'schema' => 'sales', 'object' => 'tmp_*'], ['ddl.create', 'allow', 'schema' => 'hr']);
    is $copy->('name' => 'tmp_a'),                       'passed',                'into the schema of the source';
    is $copy->('name' => 'tmp_a', 'schema' => ''),       'passed',                'empty schema: that of the source';
    is $copy->('name' => 'tmp_a', 'schema' => 'sales'),  'passed',                'schema given';
    is $copy->('name' => 'other'),                       '403 Permission denied', 'to a name outside';
    is $copy->('name' => 'tmp_a', 'schema' => 'public'), '403 Permission denied', 'into another schema';
    is $copy->('name' => 'tmp_a', 'schema' => 'hr'),     '404 Schema not found',  'into a hidden schema';

    is $copy->('name' => 'tmp_a', 'data' => \0),     'passed',                'without rows no data.read';
    is $copy->('name' => 'tmp_a', 'data' => \1),     '403 Permission denied', 'rows need data.read';
    is $client->tx->res->json('/permission'),        'data.read',             'the missing permission is named';
    is $copy->('name' => 'tmp_a', 'data' => 'true'), '403 Permission denied', 'also with data as text';
    my @create = ('ddl.create', 'allow', 'schema' => 'sales');
    rules(@browse, \@action, \@create, ['data.read', 'allow', 'schema' => 'sales', 'object' => 'tmp_*']);
    is $copy->('name' => 'tmp_a', 'data' => \1), '403 Permission denied', 'data.read on the copy is not enough';
    rules(@browse, \@action, \@create, ['data.read', 'allow', 'schema' => 'sales', 'object' => 'orders']);
    is $copy->('name' => 'tmp_a', 'data' => \1), 'passed', 'data.read on the source';
};

# What a statement refers to besides its target (#9)
subtest 'target of a foreign key' => sub {
    my $add = sub (%values) {
        my %key = ('schema' => 'sales', 'table' => 'orders', 'type' => 'foreign_key', 'columns' => ['a'], %values);
        return outcome('post', "$db_url/ddl/constraint", 'json' => {'values' => \%key});
    };
    my $denied = '403 Permission denied';
    rules(@browse, ['ddl.create', 'allow', 'schema' => 'sales'], ['data.read', 'allow', 'schema' => 'sales', 'object' => 'customer']);
    is $add->('ref_table' => 'customer'),                           'passed',               'readable table';
    is $add->('ref_table' => 'customer', 'ref_schema' => 'sales'),  'passed',               'schema given';
    is $add->('ref_table' => 'secret_pay'),                         '404 Object not found', 'hidden table';
    is $add->('ref_table' => 'staff', 'ref_schema' => 'hr'),        '404 Schema not found', 'table in a hidden schema';
    is $add->('ref_table' => 'items'),                              $denied,                'rows not readable: keys would tell its values';
    is $client->tx->res->json('/permission'),                       'data.read',            'the missing permission is named';
    is $add->('ref_table' => 'customer', 'ref_schema' => 'public'), $denied,                'the schema counts';
    is $add->('ref_table' => 'orders'),                             'passed',               'the table itself';
    is $add->('type' => 'unique', 'ref_table' => q{}),              'passed',               'other constraints refer to nothing';
    my @list = map { {'schema' => 'sales', 'table' => 'orders', 'type' => 'foreign_key', 'columns' => ['a'], 'ref_table' => $_} }
        qw(customer secret_pay);
    is outcome('post', "$db_url/ddl/constraint", 'json' => {'values' => \@list}), '404 Object not found', 'every one of several';
    is outcome('post', "$db_url/ddl/constraint", 'json' => {'values' => $list[1], 'preview' => \1}), '404 Object not found', 'preview';
};

subtest 'function of a trigger' => sub {
    my $add = sub ($function) {
        my %trigger = ('schema' => 'sales', 'table' => 'orders', 'name' => 't', 'timing' => 'after', 'events' => ['insert']);
        return outcome('post', "$db_url/ddl/trigger", 'json' => {'values' => {%trigger, 'function' => $function}});
    };
    rules(
        ['tree.browse', 'allow', 'schema' => 'sales'], ['tree.browse', 'deny', 'schema' => 'sales', 'object' => 'secret_*'],
        ['ddl.create',  'allow', 'schema' => 'sales'],
    );
    is $add->({'schema' => 'sales',      'name' => 'log_change'}),              'passed',               'visible function';
    is $add->({'schema' => 'sales',      'name' => 'secret_log'}),              '404 Object not found', 'hidden function';
    is $add->({'schema' => 'hr',         'name' => 'log_change'}),              '404 Schema not found', 'function in a hidden schema';
    is $add->({'schema' => 'pg_catalog', 'name' => 'tsvector_update_trigger'}), 'passed', 'built-in functions are for everyone';
};

# A new database is a full copy of its template (#32)
subtest 'template of a database' => sub {
    my $url    = "/api/connections/$server/ddl/database";
    my $create = sub (@template) {
        return outcome('post', $url, 'json' => {'values' => {'name' => 'copy', map { ('template' => $_) } @template}});
    };
    my @server = ('dbname' => undef);
    my @create = (['ddl.create', 'allow', @server], ['tree.browse', 'allow', @server]);
    my @all    = (@create, ['data.read', 'allow', @server]);
    my $denied = '403 Permission denied';

    rules(@all, map { ['tree.browse', 'deny', 'dbname' => $_] } qw(hr template1));
    is $create->('shop'), 'passed',                 'visible and readable database';
    is $create->('hr'),   '404 Database not found', 'hidden database';
    is outcome('post', $url, 'json' => {'values' => {'name' => 'copy', 'template' => 'hr'}, 'preview' => \1}), '404 Database not found',
        'preview';
    is $create->(@{$_}), 'passed', 'standard template: ' . ($_->[0] // 'none given') for [], [q{}], ['template0'], ['template1'];

    rules(@create);
    is $create->('shop'),                     $denied,     'rows not readable';
    is $client->tx->res->json('/permission'), 'data.read', 'the missing permission is named';
    is $create->('template1'),                'passed',    'standard template';

    # The copy also contains what is denied inside the template
    for my $capability (qw(tree.browse data.read)) {
        for my $scope (['schema' => 'hr'], ['schema' => 'sales', 'object' => 'secret_*'], ['dbname' => 'sh*', 'schema' => 'hr']) {
            rules(@all, [$capability, 'deny', @{$scope}]);
            is $create->('shop'),                     $denied,     "$capability denied inside: @{$scope}";
            is $client->tx->res->json('/permission'), $capability, 'the missing permission is named';
            unlike $client->tx->res->body, qr/hr|secret/x, 'but not what is denied';
        }
        rules(@all, [$capability, 'deny', 'dbname' => 'stock', 'schema' => 'hr']);
        is $create->('shop'), 'passed', "$capability denied inside another database";
        rules(
            (grep { $_->[0] ne $capability } @all), ['tree.browse', 'allow', 'schema' => 'sales'],
            [$capability, 'allow', 'schema' => 'sales'],
        );
        is $create->('shop'), $denied, "$capability allowed on a part only";
    }

    my %admin = ('id' => 1, 'is_admin' => 1);
    ok $app->authz->allowed_throughout(\%admin,                    [], 'data.read', \%shop), 'administrators copy everything';
    ok !$app->authz->allowed_throughout({%admin, 'disabled' => 1}, [], 'data.read', \%shop), 'unless disabled';
};

# Rules go by names: a new name or place must not give rights the user lacks
# at the old one, on the object or on anything in it (#36)
subtest 'rename and move' => sub {
    my @server = ('dbname' => undef);
    my @all    = map { [$_, 'allow', @server] } qw(tree.browse data.read ddl.alter);
    my $denied = '403 Permission denied';
    my $change = sub ($kind, $target, $changes, %more) {
        my $url = $kind eq 'database' ? "/api/connections/$server/ddl/database" : "$db_url/ddl/$kind";
        return outcome('patch', $url, 'json' => {'target' => $target, 'changes' => $changes, %more});
    };
    my %orders = ('schema' => 'sales', 'name' => 'orders');

    for my $capability (qw(data.read data.write ddl.drop maintenance.run)) {
        rules(@all, [$capability, 'allow', @server], [$capability, 'deny', 'schema' => 'sales', 'object' => 'orders']);
        for my $kind (qw(table view matview function sequence type domain index)) {
            is $change->($kind, \%orders, {'name' => 'x'}), $denied, "$kind: new name would give $capability";
        }
        is $client->tx->res->json('/gained_permission'),                                     $capability, 'the permission is named';
        is $change->('table', \%orders, {'schema' => 'public'}),                             $denied,     'move to another schema';
        is $change->('table', \%orders, {'name' => 'x', 'comment' => 'c'}, 'preview' => \1), $denied,     'preview';
        is $change->('table', \%orders, {'comment' => 'c'}),                                 'passed',    'other changes';
        is $change->('table', \%orders, {'name' => 'orders'}),                               'passed',    'same name';
        is $change->('table', {%orders, 'name' => 'x'}, {'name' => 'y'}),                    'passed',    'same rights';
        is $change->('table', {%orders, 'name' => 'x'}, {'name' => 'orders'}),               'passed',    'fewer rights';
        is $change->('column', {'schema' => 'sales', 'table' => 'orders', 'name' => 'a'}, {'name' => 'b'}), 'passed', 'column of the table';
    }
    rules(@all, ['ddl.drop', 'allow', 'schema' => 'sales', 'object' => 'tmp_*']);
    is $change->('table', \%orders, {'name' => 'tmp_x'}), $denied, 'an allow rule for the new name';
    rules(@all, ['ddl.drop', 'allow'], ['ddl.drop', 'deny', 'schema' => 'sales', 'object' => 'orders', 'kind' => 'column']);
    is $change->('table', \%orders, {'name' => 'x'}), $denied, 'a rule for an object kind';

    # What is inside keeps its name, but not the names above it
    for my $rule (
        ['tree.browse', 'deny', 'schema' => 'hr'], ['data.read', 'deny', 'schema' => 'hr', 'object' => 'staff'],
        ['data.read',   'deny', 'schema' => 'h*', 'object' => 's*'], ['data.write', 'allow', 'dbname' => 'x', 'schema' => 'hr'],
        )
    {
        rules(@all, $rule);
        is $change->('database', {'name' => 'shop'}, {'name' => 'x'}), $denied,    "database: @{$rule}";
        is $client->tx->res->json('/gained_permission'),               $rule->[0], 'the permission is named';
        unlike $client->tx->res->body, qr/hr|staff/x, 'but not what is in it';
        is $change->('database', {'name' => 'stock'}, {'name' => 'y'}), 'passed', 'database without such rules';
    }
    rules(@all, ['data.read', 'deny', 'schema' => 'sales', 'object' => 'secret_*']);
    is $change->('schema', {'name' => 'sales'},  {'name' => 'x'}), $denied,  'schema with a denied table';
    is $change->('schema', {'name' => 'public'}, {'name' => 'x'}), 'passed', 'schema without';
    rules(@all, map { ['data.read', 'deny', 'dbname' => $_, 'schema' => 'hr'] } qw(shop shop_*));
    is $change->('database', {'name' => 'shop'}, {'name' => 'shop_old'}), 'passed', 'the same rule holds at the new name';
    is $change->('database', {'name' => 'shop'}, {'name' => 'old'}),      $denied,  'but not everywhere';

    is $app->authz->gained({'id' => 1, 'is_admin' => 1}, [], \%shop, {%shop, 'dbname' => 'x'}), undef, 'nothing to gain for administrators';
};

# A sequence is dropped with the table it belongs to (#34)
subtest 'table of a sequence' => sub {
    my $url    = "$db_url/ddl/sequence";
    my %target = ('schema' => 'sales', 'name' => 'seq');
    my $create = sub ($owner) { outcome('post', $url, 'json' => {'values' => {%target, 'owned_by' => $owner}}); };
    my $alter  = sub ($owner, %more) {
        return outcome('patch', $url, 'json' => {'target' => \%target, 'changes' => {'owned_by' => $owner, %more}});
    };
    rules(@browse, ['ddl.create', 'allow'], ['ddl.alter', 'allow']);
    for my $case (['create', $create], ['alter', $alter]) {
        my ($name, $assign) = @{$case};
        is $assign->({'table' => 'orders',     'column' => 'id'}), 'passed',               "$name: visible table, without data.read";
        is $assign->({'table' => 'secret_pay', 'column' => 'id'}), '404 Object not found', "$name: hidden table";
        is $assign->(undef), 'passed', "$name: none";
    }
    is $alter->({'table' => 'secret_pay', 'column' => 'id'}, 'schema' => 'public'), '404 Object not found',
        'the table is in the present schema of the sequence';
    is outcome(
        'patch', $url,
        'json' => {'target' => \%target, 'changes' => {'owned_by' => {'table' => 'secret_pay', 'column' => 'id'}}, 'preview' => \1},
        ),
        '404 Object not found', 'preview';
};

subtest 'object kinds' => sub {
    rules(['tree.browse', 'allow'], ['ddl.drop', 'allow'], ['ddl.drop', 'deny', 'kind' => 'table']);
    is outcome('delete', "$db_url/ddl/index", 'json' => {'target' => {'schema' => 's', 'name' => 'i'}}), 'passed',                'index';
    is outcome('delete', "$db_url/ddl/table", 'json' => {'target' => {'schema' => 's', 'name' => 't'}}), '403 Permission denied', 'table';
    ok decide([{'capability' => 'ddl.drop', 'effect' => 'allow', 'kind' => 'index'}], 'ddl.drop', {'kind' => 'index'}), 'kind alone';
};

# Extensions belong to the database: rights on a part of it are not enough (#6)
subtest 'extensions' => sub {
    my $url     = "$db_url/ddl/extension";
    my $install = sub (%values) { outcome('post', $url, 'json' => {'values' => {'name' => 'citext', %values}}); };
    my $change  = sub (%changes) { outcome('patch', $url, 'json' => {'target' => {'name' => 'citext'}, 'changes' => \%changes}); };
    my $remove  = sub (%options) { outcome('delete', $url, 'json' => {'target' => {'name' => 'citext'}, %options}); };
    my $denied  = '403 Permission denied';
    my @ddl     = qw(ddl.create ddl.alter ddl.drop);

    for my $scope (
        ['schema' => 'sales'], ['schema' => 'sales', 'object' => 'orders'], ['schema' => 'sales', 'kind' => 'extension'],
        ['kind'   => 'table'],
        )
    {
        my $name = "rights with @{$scope}";
        rules(@browse, map { [$_, 'allow', @{$scope}] } @ddl);
        is $install->(),                                                                         $denied, "$name: install";
        is $install->('schema' => 'sales'),                                                      $denied, "$name: install into the schema";
        is outcome('post', $url, 'json' => {'values' => [{'name' => 'citext'}]}),                $denied, "$name: install several";
        is outcome('post', $url, 'json' => {'values' => {'name' => 'citext'}, 'preview' => \1}), $denied, "$name: preview";
        is $change->('version' => undef),                                                        $denied, "$name: update";
        is $change->('schema' => 'sales'),                                                       $denied, "$name: move";
        is $remove->(),                                                                          $denied, "$name: remove";
        is $remove->('cascade' => \1),                                                           $denied, "$name: remove with CASCADE";
    }
    is outcome('get', "$url?name=citext"), 'passed', 'properties stay readable';

    for my $scope ([], ['kind' => 'extension']) {
        my $name = @{$scope} ? 'rights on extensions of the database' : 'rights on the database';
        rules(
            @browse, (map { [$_, 'allow', @{$scope}] } @ddl), ['ddl.create', 'deny', 'schema' => 'audit'],
            ['ddl.alter', 'deny', 'schema' => 'audit'],
        );
        is $install->(), 'passed', "$name: install";
        is $install->('schema' => q{}),     'passed',               "$name: install into the default schema";
        is $install->('schema' => 'sales'), 'passed',               "$name: install into a schema";
        is $install->('schema' => 'hr'),    '404 Schema not found', "$name: not into a hidden schema";
        is $install->('schema' => 'audit'), $denied,                "$name: not into a denied schema";
        is outcome('post', $url, 'json' => {'values' => [{'name' => 'cube'}, {'name' => 'citext', 'schema' => 'hr'}]}),
            '404 Schema not found',
            "$name: every one of several";
        is $change->('version' => undef),   'passed',               "$name: update";
        is $change->('schema'  => 'sales'), 'passed',               "$name: move";
        is $change->('schema'  => 'hr'),    '404 Schema not found', "$name: not to a hidden schema";
        is $change->('schema'  => 'audit'), $denied,                "$name: not to a denied schema";
        is $remove->('cascade' => \1), 'passed', "$name: remove";
    }
};

subtest 'tables to maintain' => sub {
    rules(@browse, ['maintenance.run', 'allow', 'schema' => 'sales', 'object' => 'orders']);
    my $vacuum = sub (%body) { outcome('post', "$db_url/maintenance/vacuum", 'json' => \%body) };
    is $vacuum->('tables' => [['sales', 'orders']]),                     'passed',                'allowed table';
    is $vacuum->('tables' => [['sales', 'orders'], ['sales', 'items']]), '403 Permission denied', 'one denied table fails all';
    is $vacuum->('tables' => [['sales', 'orders'], ['hr', 'staff']]),    '404 Schema not found',  'hidden table';
    is $vacuum->(),                                                      '403 Permission denied', 'whole database needs the right on it';
    is $vacuum->('schema' => 'sales'),                                   '403 Permission denied', 'whole schema needs the right on it';
    rules(@browse, ['maintenance.run', 'allow', 'schema' => 'sales']);
    is $vacuum->('schema' => 'sales'), 'passed', 'schema allowed';
    is outcome('post', "$db_url/maintenance/reindex", 'json' => {'tables' => [['sales',  'secret_x']]}), '404 Object not found',  'REINDEX';
    is outcome('post', "$db_url/maintenance/rewrite", 'json' => {'tables' => [['public', 'x']]}),        '403 Permission denied', 'rewrite';
};

done_testing;

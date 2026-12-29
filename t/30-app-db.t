# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use Mojo::JSON;
use Mojo::File qw(tempdir);

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;

subtest 'database file is created with migrations and restrictive permissions' => sub {
    my $dir  = tempdir;
    my $file = $dir->child('sub', 'app.db');
    my $test = Test::Mojo->new('Gagnastjori', {'app_db' => $file->to_string});

    ok -e $file, 'file created';
    is sprintf('%04o', (stat $file)[2] & oct 777),          '0600', 'file mode 0600';
    is sprintf('%04o', (stat $file->dirname)[2] & oct 777), '0700', 'directory mode 0700';
    is $test->app->sqlite->migrations->name('gagnastjori')->active, 12, 'migrated to the latest version';
    my @tables = map { s/\A"main"\."(.+)"\z/$1/rx } @{$test->app->sqlite->db->tables};
    is_deeply [sort grep { !m/^sqlite_/x } @tables],
        [
        qw(ai_settings audit_log erd_layouts groups login_failures login_sessions mojo_migrations permissions query_history server_access server_credentials servers user_groups users),
        ],
        'tables';

    # Restart on existing file keeps data
    $test->app->users->add('alice', 'hash');
    my $test2 = Test::Mojo->new('Gagnastjori', {'app_db' => $file->to_string});
    is $test2->app->users->count, 1, 'data survives restart';
};

my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'});
my $app  = $test->app;

subtest 'foreign keys enabled' => sub {
    is $app->sqlite->db->query('PRAGMA foreign_keys')->array->[0], 1, 'PRAGMA foreign_keys = ON';
};

my ($alice, $bob);

subtest 'users' => sub {
    my $users = $app->users;
    $alice = $users->add('alice', 'hash-a');
    $bob   = $users->add('bob',   'hash-b');
    ok $alice && $bob, 'ids returned';

    is $users->find($alice)->{'username'},        'alice', 'find';
    is $users->find_by_username('ALICE')->{'id'}, $alice,  'username lookup is case-insensitive';
    like $users->find($alice)->{'created_at'}, qr/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/x, 'ISO timestamp';

    ok !(eval { $users->add('Alice', 'x'); 1 } // 0), 'dies';
    like $@, qr/UNIQUE/, 'duplicate username rejected';

    is $users->set_password_hash($alice, 'hash-a2'), 1,         'password hash updated';
    is $users->find($alice)->{'password_hash'},      'hash-a2', 'new hash stored';
    is $users->find(9999),                           undef,     'unknown id';
};

my $server_id;

subtest 'servers' => sub {
    my $servers = $app->servers;
    $server_id = $servers->add({
            'name'       => 'Prod',
            'host'       => 'db.example.org',
            'created_by' => $alice,
            'id'         => 4711,            # ignored
            'username'   => 'admin',         # belongs to the credentials
        },
    );
    ok $server_id, 'added';
    isnt $server_id, 4711, 'id not settable';

    my $server = $servers->find($server_id);
    is $server->{'created_by'},                $alice,     'creator';
    is $server->{'port'},                      5432,       'default port';
    is $server->{'maintenance_db'},            'postgres', 'default maintenance_db';
    is $server->{'ssl_mode'},                  'prefer',   'default ssl_mode';
    is $servers->find_by_name('PROD')->{'id'}, $server_id, 'name lookup is case-insensitive';

    $servers->add({'name' => 'dev', 'host' => 'localhost'});
    is_deeply [map { $_->{'name'} } @{$servers->list}], ['dev', 'Prod'], 'list sorted by name';

    my $before = $server->{'updated_at'};
    is $servers->update($server_id, {'port' => 6432, 'created_by' => $bob}), 1, 'updated';
    $server = $servers->find($server_id);
    is $server->{'port'},       6432,   'port changed';
    is $server->{'created_by'}, $alice, 'creator kept';
    ok $server->{'updated_at'} ge $before, 'updated_at bumped';
    is $servers->update($server_id, {'bogus' => 1}), 0, 'no writable fields → no-op';

    ok !(eval { $servers->add({'name' => 'x', 'host' => 'h', 'port' => 70000}); 1 } // 0), 'dies';
    like $@, qr/CHECK/, 'port range enforced';
    ok !(eval { $servers->add({'name' => 'y', 'host' => 'h', 'ssl_mode' => 'maybe'}); 1 } // 0), 'dies';
    like $@, qr/CHECK/, 'ssl_mode enforced';
    ok !(eval { $servers->add({'name' => 'prod', 'host' => 'h'}); 1 } // 0), 'dies';
    like $@, qr/UNIQUE/, 'names are unique';
};

subtest 'credentials and assignments' => sub {
    my $credentials = $app->server_credentials;
    my $servers     = $app->servers;
    my $dba_login   = $credentials->add($server_id, {'name' => 'dba',      'username' => 'gs_dba'});
    my $readonly    = $credentials->add($server_id, {'name' => 'readonly', 'username' => 'gs_ro'});
    $credentials->set_password($dba_login, 'v1:ciphertext');
    is $credentials->default_of($server_id)->{'id'}, $dba_login, 'first credential is the default';
    my $found = $credentials->find($server_id, $dba_login);
    is $found->{'has_password'}, 1, 'has_password';
    ok !exists $found->{'encrypted_password'}, 'ciphertext not returned by find';
    is $credentials->find_with_secret($server_id, $dba_login)->{'encrypted_password'}, 'v1:ciphertext', 'find_with_secret';
    is $credentials->find(9999, $dba_login),                                           undef,           'only below its server';
    ok !(eval { $credentials->add($server_id, {'name' => 'DBA', 'username' => 'x'}); 1 } // 0), 'names unique per server';

    $credentials->set_default($server_id, $readonly);
    is $credentials->default_of($server_id)->{'id'}, $readonly, 'default changed';
    is_deeply [map { $_->{'name'} } @{$credentials->list($server_id)}], ['readonly', 'dba'], 'default first';

    my $analysts = $app->groups->add('Analysts');
    my $dbas     = $app->groups->add('DBAs');
    $servers->assign($server_id, $analysts, $readonly);
    $servers->assign($server_id, $dbas, $dba_login, 10);

    my $user = {'id' => $bob, 'is_admin' => 0};
    is $servers->connection_for($user, $server_id), undef, 'not assigned: no connection';
    ok !$servers->assigned($bob, $server_id), 'not assigned';
    is_deeply $servers->list_for_user($bob), [], 'no profiles';

    $app->groups->add_member($analysts, $bob);
    my $connection = $servers->connection_for($user, $server_id);
    is $connection->{'username'}, 'gs_ro',          'credential of the group';
    is $connection->{'host'},     'db.example.org', 'with the profile';
    ok $servers->assigned($bob, $server_id), 'assigned';
    is_deeply [map { $_->{'name'} } @{$servers->list_for_user($bob)}], ['Prod'], 'listed';

    $app->groups->add_member($dbas, $bob);
    $connection = $servers->connection_for($user, $server_id);
    is $connection->{'username'},           'gs_dba',        'highest priority wins';
    is $connection->{'encrypted_password'}, 'v1:ciphertext', 'with the encrypted password';

    $servers->assign($server_id, $dbas, $dba_login, 0);
    is $servers->connection_for($user, $server_id)->{'username'}, 'gs_ro', 'same priority: lower group id wins';
    is_deeply [map { $_->{'group_name'} } @{$servers->access($server_id)}], ['Analysts', 'DBAs'], 'access listed';

    my $admin = {'id' => $alice, 'is_admin' => 1};
    is $servers->connection_for($admin, $server_id)->{'username'},      'gs_ro', 'administrator without assignment: default credential';
    is $servers->connection_for({'id' => $bob, 'is_admin' => 0}, 9999), undef,   'unknown profile';

    $credentials->remove($server_id, $readonly);
    is $credentials->default_of($server_id)->{'id'}, $dba_login, 'default moves to a remaining credential';
    is_deeply [map { $_->{'group_name'} } @{$servers->access($server_id)}], ['DBAs'], 'its assignments are gone';

    $servers->set_access($server_id, [{'group_id' => $analysts, 'credential_id' => $dba_login}]);
    is_deeply [map { [$_->{'group_name'}, $_->{'priority'}] } @{$servers->access($server_id)}], [['Analysts', 0]], 'access replaced';
    is $servers->unassign($server_id, $analysts),   1,     'unassigned';
    is $servers->connection_for($user, $server_id), undef, 'no access any more';
};

subtest 'theme' => sub {
    my $users = $app->users;
    is $users->find($alice)->{'theme'}, undef, 'follows the system by default';
    $users->set_theme($alice, 'dark');
    is $users->find($alice)->{'theme'}, 'dark', 'stored';
    ok !(eval { $users->set_theme($alice, 'pink'); 1 } // 0), 'CHECK constraint refuses other values';
    $users->set_theme($alice, undef);
    is $users->find($alice)->{'theme'}, undef, 'reset';
};

subtest 'ERD layouts' => sub {
    my $layouts = $app->erd_layouts;
    my $other   = $app->servers->add({'name' => 'erd', 'host' => 'h'});
    is $layouts->find($alice, $other, 'db', 'schema:public'), undef, 'nothing saved';
    $layouts->save($alice, $other, 'db', 'schema:public', [{'schema' => 'public', 'name' => 't', 'x' => 1, 'y' => 2}]);
    $layouts->save($alice, $other, 'db', 'schema:public', [{'schema' => 'public', 'name' => 'u', 'x' => 3, 'y' => 4}]);
    is_deeply $layouts->find($alice, $other, 'db', 'schema:public'),
        {'positions' => [{'schema' => 'public', 'name' => 'u', 'x' => 3, 'y' => 4}], 'details' => 1}, 'replaced, details shown by default';
    $layouts->save($alice, $other, 'db', 'schema:public', [{'schema' => 'public', 'name' => 'u', 'x' => 3, 'y' => 4, 'details' => \0}], 0);
    is_deeply $layouts->find($alice, $other, 'db', 'schema:public'),
        {'positions' => [{'schema' => 'public', 'name' => 'u', 'x' => 3, 'y' => 4, 'details' => Mojo::JSON->false}], 'details' => 0},
        'details hidden';
    is $layouts->find($alice, $other, 'other', 'schema:public'), undef, 'per database';
    is $layouts->find($bob,   $other, 'db',    'schema:public'), undef, 'per user';
    is $layouts->remove($alice, $other, 'db', 'schema:public'), 1, 'removed';
    $layouts->save($alice, $other, 'db', 'database', []);
    $app->servers->remove($other);
    is $layouts->find($alice, $other, 'db', 'database'), undef, 'server delete removes its layouts';
};

subtest 'query history' => sub {
    my $history = $app->query_history;
    for my $i (1 .. 5) {
        $history->add({
                'user_id'     => $alice,
                'server_id'   => $server_id,
                'dbname'      => 'postgres',
                'sql'         => "SELECT $i",
                'duration_ms' => 1.5,
                'row_count'   => 1,
            },
        );
    }
    $history->add({'user_id' => $alice, 'server_id' => $server_id, 'dbname' => 'x', 'sql' => 'SELEC', 'error' => 'syntax'});
    $history->add({'user_id' => $bob, 'dbname' => 'postgres', 'sql' => 'SELECT 42', 'ai_prompt' => 'the answer'});
    is $history->list($bob)->[0]{'ai_prompt'}, 'the answer', 'question to the AI assistant stored';

    my $list = $history->list($alice);
    is scalar @{$list},                                          6,        'alice has 6 entries';
    is $list->[0]{'sql'},                                        'SELEC',  'newest first';
    is $list->[0]{'error'},                                      'syntax', 'error stored';
    is scalar @{$history->list($alice, 'dbname' => 'postgres')}, 5,        'filter by dbname';
    is_deeply [map { $_->{'sql'} } @{$history->list($alice, 'limit' => 2, 'offset' => 1)}],
        ['SELECT 5', 'SELECT 4'], 'limit/offset';
    is scalar @{$history->list($alice, 'limit' => 100_000)}, 6, 'limit capped';

    is $history->prune($alice, 3), 3, 'pruned to 3';
    is_deeply [map { $_->{'sql'} } @{$history->list($alice)}], ['SELEC', 'SELECT 5', 'SELECT 4'], 'newest kept';

    $app->servers->remove($server_id);
    is $history->list($alice)->[0]{'server_id'}, undef, 'server delete sets server_id NULL';

    is $history->clear($alice),        3, 'cleared';
    is scalar @{$history->list($bob)}, 1, 'bob untouched';
};

subtest 'AI settings' => sub {
    my $settings = $app->ai_settings;
    is $settings->find($bob), undef, 'nothing saved';
    $settings->save($bob, {});
    is $settings->find($bob), undef, 'no fields, no row';
    $settings->save($bob, {'provider' => 'claude-api', 'api_key_encrypted' => 'v1:x', 'sample_rows' => 1, 'ignored' => 'x'});
    $settings->save($bob, {'model'    => 'claude-opus-5-5'});
    my $found = $settings->find($bob);
    is_deeply [@{$found}{qw(provider model sample_rows has_api_key)}], ['claude-api', 'claude-opus-5-5', 1, 1], 'merged';
    ok !exists $found->{'api_key_encrypted'}, 'key not returned by find';
    is $settings->find_with_secret($bob)->{'api_key_encrypted'}, 'v1:x', 'find_with_secret';
    $settings->save($bob, {'api_key_encrypted' => undef});
    is $settings->find($bob)->{'has_api_key'}, 0, 'key removed';
    my $saved = eval { $settings->save($bob, {'effort' => 'extreme'}); 1 };
    ok !$saved, 'effort checked by the database';
    is $settings->find($alice), undef, 'per user';
};

subtest 'user delete cascades' => sub {
    my $created = $app->servers->add({'name' => 'by bob', 'host' => 'h', 'created_by' => $bob});
    $app->users->remove($bob);
    is $app->ai_settings->find($bob), undef, 'AI settings removed';
    my $kept = $app->servers->find($created);
    ok $kept, 'profiles belong to the installation';
    is $kept->{'created_by'}, undef, 'creator forgotten';
    is_deeply $app->query_history->list($bob), [], 'history removed';
};

done_testing;

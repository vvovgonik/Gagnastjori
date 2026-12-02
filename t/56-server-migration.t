# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Test::Mojo;
use Mojo::File qw(tempdir);
use Mojo::SQLite;
use Gagnastjori::Service::Crypto;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $crypto = Gagnastjori::Service::Crypto->new('master_key' => $ENV{'GAGNASTJORI_MASTER_KEY'});
my $dir    = tempdir;
my $file   = $dir->child('app.db')->to_string;
my $schema = Mojo::File->new(__FILE__)->dirname->sibling('migrations', 'gagnastjori.sql');

# Version 9: personal profiles of alice and bob (both named "Prod")
my $old = Mojo::SQLite->new->from_filename($file);
$old->on('connection' => sub ($sql, $dbh) { $dbh->do('PRAGMA foreign_keys = ON'); });
$old->migrations->name('gagnastjori')->from_file($schema)->migrate(9);
my $database = $old->db;
my $alice    = $database->insert('users', {'username' => 'alice', 'password_hash' => 'x', 'is_admin' => 1})->last_insert_id;
my $bob      = $database->insert('users', {'username' => 'bob',   'password_hash' => 'x'})->last_insert_id;
my %server   = ('host' => 'db.example.org', 'port' => 5433, 'maintenance_db' => 'postgres', 'ssl_mode' => 'require');
my $prod_a   = $database->insert(
    'servers', {
        %server, 'user_id' => $alice, 'name' => 'Prod', 'username' => 'a_login',
        'encrypted_password' => $crypto->encrypt('alice-pw', "user:$alice"),
    },
)->last_insert_id;
my $prod_b = $database->insert(
    'servers', {
        %server, 'user_id' => $bob, 'name' => 'prod', 'username' => 'b_login',
        'encrypted_password' => $crypto->encrypt('bob-pw', "user:$bob"),
    },
)->last_insert_id;
my $broken = $database->insert(
    'servers', {
        %server, 'user_id' => $bob, 'name' => 'Broken', 'username' => 'c',
        'encrypted_password' => 'v1:garbage',
    },
)->last_insert_id;
my $nopw = $database->insert('servers', {%server, 'user_id' => $alice, 'name' => 'Trust', 'username' => 'd'})->last_insert_id;
$database->insert(
    'erd_layouts',
    {'user_id' => $alice, 'server_id' => $prod_a, 'dbname' => 'db', 'scope' => 'database', 'positions' => '[]'},
);
$database->insert('query_history', {'user_id' => $bob, 'server_id' => $prod_b, 'dbname' => 'db', 'sql' => 'SELECT 1', 'ai_prompt' => 'q'});
my $group = $database->select('groups', ['id'], {'name' => 'Viewer'})->hash->{'id'};
$database->insert('permissions', {'group_id' => $group, 'capability' => 'data.read', 'server_id' => $prod_b, 'dbname' => 'db'});
undef $database;
undef $old;

my $app = Test::Mojo->new('Gagnastjori', {'app_db' => $file})->app;

subtest 'profiles' => sub {
    is $app->sqlite->migrations->name('gagnastjori')->active, $app->sqlite->migrations->latest, 'migrated';
    is $app->servers->find($prod_a)->{'name'},                'Prod',                           'first keeps its name';
    is $app->servers->find($prod_b)->{'name'},                'prod (bob)',                     'duplicate gets its owner';
    is $app->servers->find($prod_b)->{'created_by'},          $bob,                             'former owner is the creator';
    is $app->servers->find($prod_a)->{'port'},                5433,                             'fields kept';
};

subtest 'credentials re-encrypted' => sub {
    my $credentials = $app->server_credentials;
    my $login       = $credentials->default_of($prod_a);
    is $login->{'name'},     'default', 'default credential';
    is $login->{'username'}, 'a_login', 'login of the profile';
    my $secret = $credentials->find_with_secret($prod_a, $login->{'id'});
    is $app->crypto->decrypt($secret->{'encrypted_password'}, "credential:$login->{'id'}"), 'alice-pw', 'new key context';
    is $secret->{'legacy_user_id'},                                                         undef,      'legacy marker removed';

    my $bobs = $credentials->default_of($prod_b);
    is $app->crypto->decrypt($credentials->find_with_secret($prod_b, $bobs->{'id'})->{'encrypted_password'}, "credential:$bobs->{'id'}"),
        'bob-pw', 'per credential';
    is $credentials->default_of($broken)->{'has_password'}, 0, 'undecryptable password removed';
    is $credentials->default_of($nopw)->{'has_password'},   0, 'no password stays none';
    is_deeply $credentials->legacy, [], 'nothing left to re-encrypt';
};

subtest 'references kept' => sub {
    my $alice_user = $app->users->find($alice);
    ok $app->erd_layouts->find($alice, $prod_a, 'db', 'database'), 'diagram layout';
    is $app->query_history->list($bob)->[0]{'server_id'}, $prod_b, 'query history';
    is $app->query_history->list($bob)->[0]{'ai_prompt'}, 'q',     'with all columns';
    ok((grep { ($_->{'server_id'} // 0) == $prod_b } @{$app->groups->rules($group)}), 'scoped permission');
    ok $alice_user->{'is_admin'}, 'alice is an administrator';
    is $app->servers->connection_for($alice_user, $prod_b)->{'username'}, 'b_login', 'administrators use every profile';

    $app->servers->remove($prod_a);
    ok !$app->erd_layouts->find($alice, $prod_a, 'db', 'database'), 'foreign keys point to the new table';
    is $app->sqlite->db->query('PRAGMA foreign_key_check')->arrays->size, 0, 'foreign keys consistent';
};

subtest 'down migration' => sub {
    my $migrations = $app->sqlite->migrations;
    $migrations->migrate(9);
    my $row = $app->sqlite->db->select('servers', undef, {'id' => $prod_b})->hash;
    is $row->{'user_id'},                                 $bob,      'back to the creator';
    is $row->{'username'},                                'b_login', 'login back';
    is $app->query_history->list($bob)->[0]{'server_id'}, $prod_b,   'history kept';
    $migrations->migrate;
    is $migrations->active, $migrations->latest, 'up again';
};

done_testing;

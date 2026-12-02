# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

# Permissions per database against a real server: filtered object tree,
# effective permissions of a profile, filtered monitor statistics.

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;
use Mojo::URL;
use Gagnastjori::Model::ServerCredentials;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url    = Mojo::URL->new($ENV{'TEST_ONLINE'});
my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $shown  = "gagnastjori_test_$$";
my $hidden = "gagnastjori_test_${$}_hidden";
$admin->db->query(qq{CREATE DATABASE "$_"}) for $shown, $hidden;

my $app = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
        'connections' => {'allow_pgpass' => defined $url->password ? 0 : 1},
    },
)->app;

my $server = $app->add_server({
        'name'           => 'local',
        'host'           => $url->host || 'localhost',
        'port'           => $url->port || 5432,
        'maintenance_db' => $url->path->parts->[0] // 'postgres',
    },
    {'username' => $url->username // $ENV{'USER'}},
);
if (defined $url->password) {
    my $credential = $app->server_credentials->default_of($server);
    $app->server_credentials->set_password(
        $credential->{'id'},
        $app->crypto->encrypt($url->password, Gagnastjori::Model::ServerCredentials->key_context($credential->{'id'})),
    );
}

my $group = $app->groups->add('Scoped');
$app->servers->assign($server, $group, $app->server_credentials->default_of($server)->{'id'});
$app->groups->add_member($group, $app->users->add('carol', $app->passwords->hash('carol-password-123')));
$app->groups->set_rule($group, 'tree.browse',  'allow', {'server_id' => $server});
$app->groups->set_rule($group, 'tree.browse',  'deny',  {'server_id' => $server, 'dbname' => $hidden});
$app->groups->set_rule($group, 'monitor.view', 'allow', {'server_id' => $server});
$app->groups->set_rule($group, 'query.run',    'allow', {'server_id' => $server, 'dbname' => $shown});
$app->users->add('alice', $app->passwords->hash('alice-password-123'), 'is_admin' => 1);

sub login ($name) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => "$name-password-123"})->status_is(200);
    return $client;
}
my $carol = login('carol');
my $alice = login('alice');
my $base  = "/api/connections/$server";

subtest 'object tree' => sub {
    $carol->get_ok("$base/databases")->status_is(200);
    my %names = map { $_->{'label'} => 1 } @{$carol->tx->res->json};
    ok $names{$shown},   'visible database listed';
    ok !$names{$hidden}, 'hidden database left out';
    $carol->get_ok("$base/db/$shown/schemas")->status_is(200);
    $carol->get_ok("$base/db/$hidden/schemas")->status_is(404)->json_is('/error' => 'Database not found');

    $alice->get_ok("$base/databases")->status_is(200);
    ok((grep { $_->{'label'} eq $hidden } @{$alice->tx->res->json}), 'administrators see every database');
};

subtest 'permissions of the profile' => sub {
    $carol->get_ok("$base/permissions")
        ->status_is(200)
        ->json_is('/conn_id' => $server)
        ->json_is('/server'  => [qw(tree.browse monitor.view)]);
    my $databases = $carol->tx->res->json('/databases');
    is_deeply $databases->{$shown}, [qw(tree.browse query.run monitor.view)], 'capabilities within the database';
    ok !exists $databases->{$hidden},                       'hidden database not listed';
    ok !(grep { m/\Atemplate[01]\z/x } keys %{$databases}), 'no templates';

    $alice->get_ok("$base/permissions")->status_is(200);
    ok exists $alice->tx->res->json('/databases')->{$hidden},                'administrators: every database';
    ok !(grep { $_ eq 'terminal.use' } @{$alice->tx->res->json('/server')}), 'capped by the configuration';
};

# [Mojo::Pg, its connection, backend pid] of a session in a database
sub session_in ($dbname) {
    my $postgres = Mojo::Pg->new($ENV{'TEST_ONLINE'});
    $postgres->dsn($postgres->dsn =~ s/dbname=[^;]+/dbname=$dbname/rx);
    my $database = $postgres->db;
    return [$postgres, $database, $database->pid];
}

subtest 'monitor statistics' => sub {
    my @sessions = map { session_in($_) } $shown, $hidden;

    $carol->get_ok("$base/stats")->status_is(200);
    my $stats = $carol->tx->res->json;
    my %pids  = map { $_->{'pid'} => 1 } @{$stats->{'activity'}};
    ok $pids{$sessions[0][2]},  'session in the visible database';
    ok !$pids{$sessions[1][2]}, 'session in the hidden database left out';
    ok !(grep { ($_->{'datname'} // q{}) eq $hidden } @{$stats->{'activity'}}, @{$stats->{'maintenance'} // []}), 'nothing of it';
    my %databases = map { $_->{'datname'} => 1 } @{$stats->{'databases'}};
    ok $databases{$shown} && !$databases{$hidden}, 'database statistics filtered';

    $alice->get_ok("$base/stats")->status_is(200);
    ok((grep { $_->{'pid'} == $sessions[1][2] } @{$alice->tx->res->json('/activity')}), 'administrators see all sessions');
    undef @sessions;
};

$app->connmgr->invalidate_server($server);
undef $carol;
undef $alice;
$admin->db->query(qq{DROP DATABASE "$_" WITH (FORCE)}) for $shown, $hidden;

done_testing;

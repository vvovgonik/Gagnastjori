# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use MIME::Base64 qw(decode_base64);
use Mojo::JSON   qw(encode_json);
use Mojo::Pg;
use Mojo::URL;
use Mojo::Util qw(encode url_escape);
use Test::Mojo;

use Gagnastjori::Service::DDL::Role;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url = Mojo::URL->new($ENV{'TEST_ONLINE'});

my $admin = Mojo::Pg->new($ENV{'TEST_ONLINE'});

my $test = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
        'connections' => {'allow_pgpass' => defined $url->password ? 0 : 1},
    },
);
my $app = $test->app;
$app->users->add('alice', $app->passwords->hash('alice-password-123'), 'is_admin' => 1);

# bob may use everything but the profiles of this test are not assigned to him
$app->groups->add_member($app->groups->find_by_name('DBA')->{'id'}, $app->users->add('bob', $app->passwords->hash('bob-password-123')));

# Everything the app logs and answers is checked for passwords at the end
my @log;
$app->log->level('trace');
$app->log->unsubscribe('message')->on('message' => sub ($log, $level, @lines) { push @log, join q{ }, @lines; });
my @answers;

sub login ($name) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => "$name-password-123"})->status_is(200);
    $client->ua->on(
        'start' => sub ($user_agent, $transaction) {
            $transaction->on('finish' => sub ($transaction) { push @answers, $transaction->res->body; });
        },
    );
    return ($client, {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')});
}
my ($alice, $alice_headers) = login('alice');
my ($bob,   $bob_headers)   = login('bob');

my $maintenance = $url->path->parts->[0] // 'postgres';
$alice->post_ok(
    '/api/admin/servers' => $alice_headers => 'json' => {
        'ssl_mode'       => 'prefer', # the test server may have no TLS
        'name'           => 'local',
        'host'           => $url->host || 'localhost',
        'port'           => $url->port || 5432,
        'maintenance_db' => $maintenance,
        'username'       => $url->username // $ENV{'USER'},
        'password'       => $url->password,
    },
)->status_is(201);
my $srv  = '/api/connections/' . $alice->tx->res->json('/id');
my $ddl  = "$srv/ddl/role";
my $self = $admin->db->query('SELECT current_user')->array->[0];

my $user     = qq{gs Nutzer "$$"};
my $renamed  = "gs_renamed_$$";
my $group    = "gs_group_$$";
my $other    = "gs_other_$$";
my $prehash  = "gs_prehash_$$";
my $owner    = "gs_owner_$$";
my @roles    = ($user, $renamed, $group, $other, $prehash, $owner);
my $password = "Geh3im-$$-Passwort";
my $changed  = "Neu-$$-Kennwort";
my $unicode  = "pässwörd-$$-ñ";
my @secrets  = ($password, $changed, $unicode);

sub role_row ($name) {
    return $admin->db->query('SELECT rolpassword, rolcanlogin, rolconnlimit FROM pg_authid WHERE rolname = $1', $name)->hash;
}

# The stored SCRAM verifier belongs to the password
sub verifies ($name, $plain) {
    my $stored = role_row($name)->{'rolpassword'} // '';
    my ($salt) = $stored =~ m/\ASCRAM-SHA-256\$4096:([^\$]+)\$/x or return 0;
    return Gagnastjori::Service::DDL::Role->scram_verifier(encode('UTF-8', $plain), decode_base64($salt)) eq $stored;
}

sub role_url ($name) { return "$ddl?name=" . url_escape($name); }

subtest 'options' => sub {
    $alice->get_ok("$ddl/options")->status_is(200)->json_is('/current_role' => $self)->json_has('/server_version_num');
};

subtest 'create' => sub {
    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => {'name' => $group, 'comment' => 'Gruppe'}})
        ->status_is(200)
        ->json_is('/sql' => [qq{CREATE ROLE "$group"}, qq{COMMENT ON ROLE "$group" IS 'Gruppe'}]);

    my %values = (
        'name'        => $user,        'password'  => $password, 'login'   => \1, 'createdb' => \1, 'connection_limit' => 2,
        'valid_until' => '2099-12-31', 'member_of' => [$group],  'comment' => q{it's me},
    );
    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => \%values, 'preview' => 1})
        ->status_is(200)
        ->json_is('/executed' => 0)
        ->json_is(
        '/sql/0' => qq{CREATE ROLE "gs Nutzer ""$$""" WITH LOGIN CREATEDB CONNECTION LIMIT 2 VALID UNTIL '2099-12-31' PASSWORD '***'},)
        ->json_is('/sql/1' => qq{GRANT "$group" TO "gs Nutzer ""$$"""});
    is role_row($user), undef, 'preview does not execute';

    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => \%values})
        ->status_is(200)
        ->json_is('/executed' => 1)
        ->json_like('/sql/0' => qr/PASSWORD\ '\*\*\*'\z/x);
    ok verifies($user, $password), 'stored as SCRAM verifier of the password';
    $alice->get_ok(role_url($user))
        ->status_is(200)
        ->json_is('/login'            => 1)
        ->json_is('/createdb'         => 1)
        ->json_is('/superuser'        => 0)
        ->json_is('/inherit'          => 1)
        ->json_is('/connection_limit' => 2)
        ->json_like('/valid_until' => qr/\A2099-12-31/x)
        ->json_is('/comment'      => q{it's me})
        ->json_is('/member_of'    => [{'name' => $group, 'admin_option' => 0}])
        ->json_is('/members'      => [])
        ->json_is('/is_current'   => 0)
        ->json_is('/dependencies' => []);
    $alice->get_ok("$ddl?name=$group")->json_is('/members' => [{'name' => $user, 'admin_option' => 0}])->json_is('/login' => 0);

    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => {'name' => $user}})->status_is(422)->json_is('/sqlstate' => '42710');
    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => {'name' => 'pg_mine'}})->status_is(422)->json_has('/fields/name');
    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => {'name' => 'x', 'valid_until' => q{2030'; DROP}}})
        ->status_is(422)
        ->json_has('/fields/valid_until');
    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => {'name' => 'x', 'password' => 'md5' . ('a' x 32)}})
        ->status_is(422)
        ->json_has('/fields/password');
    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => {'name' => 'x', 'member_of' => ['']}})
        ->status_is(422)
        ->json_has('/fields/member_of.0');
};

subtest 'passwords' => sub {

    # Not ASCII: PostgreSQL computes the verifier (SASLprep)
    $alice->patch_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $user}, 'changes' => {'password' => $unicode}})
        ->status_is(200)
        ->json_is('/sql' => [qq{ALTER ROLE "gs Nutzer ""$$""" WITH PASSWORD '***'}]);
    like role_row($user)->{'rolpassword'}, qr/\ASCRAM-SHA-256\$/x, 'hashed by PostgreSQL';

    $alice->patch_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $user}, 'changes' => {'password' => $changed}})
        ->status_is(200);
    ok verifies($user, $changed), 'changed';

    $alice->patch_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $user}, 'changes' => {'password' => undef}})
        ->status_is(200)
        ->json_is('/sql' => [qq{ALTER ROLE "gs Nutzer ""$$""" WITH PASSWORD NULL}]);
    is role_row($user)->{'rolpassword'}, undef, 'removed';

    # A verifier computed by the client is stored as is
    my $verifier = Gagnastjori::Service::DDL::Role->scram_verifier('client-side', 's' x 16);
    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => {'name' => $prehash, 'login' => \1, 'password' => $verifier}})
        ->status_is(200)
        ->json_is('/sql/0' => qq{CREATE ROLE "$prehash" WITH LOGIN PASSWORD '***'});
    is role_row($prehash)->{'rolpassword'}, $verifier, 'pre-hashed';

    # A failing statement does not show the password either
    $alice->post_ok($ddl => $alice_headers => 'json' => {'values' => {'name' => $prehash, 'password' => $password}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42710')
        ->json_like('/sql/0' => qr/PASSWORD\ '\*\*\*'/x);
};

subtest 'alter' => sub {
    my %target = ('target' => {'name' => $user});
    $alice->patch_ok($ddl => $alice_headers => 'json' =>
            {%target, 'changes' => {'createdb' => \0, 'createrole' => \1, 'connection_limit' => undef, 'valid_until' => undef}},)
        ->status_is(200)
        ->json_is('/sql' => [qq{ALTER ROLE "gs Nutzer ""$$""" WITH NOCREATEDB CREATEROLE CONNECTION LIMIT -1 VALID UNTIL 'infinity'}]);
    $alice->get_ok(role_url($user))
        ->json_is('/createdb'         => 0)
        ->json_is('/createrole'       => 1)
        ->json_is('/connection_limit' => -1)
        ->json_is('/valid_until'      => undef);

    $alice->patch_ok($ddl => $alice_headers => 'json' => {%target, 'changes' => {'name' => $renamed, 'comment' => undef}})
        ->status_is(200)
        ->json_is('/sql' => [qq{COMMENT ON ROLE "gs Nutzer ""$$""" IS NULL}, qq{ALTER ROLE "gs Nutzer ""$$""" RENAME TO "$renamed"}]);
    $alice->get_ok("$ddl?name=$renamed")->status_is(200)->json_is('/comment' => undef);
    $alice->get_ok(role_url($user))->status_is(404);
    $alice->patch_ok($ddl => $alice_headers => 'json' => {%target, 'changes' => {}})
        ->status_is(422)
        ->json_is('/error' => 'Nothing to change');
};

subtest 'memberships' => sub {
    $admin->db->query(qq{CREATE ROLE "$other"});
    my $action = sub ($name, $operation, $options) {
        return $alice->post_ok(
            "$ddl/action/$operation" => $alice_headers => 'json' => {'target' => {'name' => $name}, 'options' => $options},);
    };
    $action->($other, 'grant', {'role' => $group, 'admin_option' => \1})
        ->status_is(200)
        ->json_is('/sql' => [qq{GRANT "$group" TO "$other" WITH ADMIN OPTION}]);
    $alice->get_ok("$ddl?name=$other")->json_is('/member_of' => [{'name' => $group, 'admin_option' => 1}]);
    $action->($other, 'revoke', {'role' => $group, 'admin_option_only' => \1})
        ->status_is(200)
        ->json_is('/sql' => [qq{REVOKE ADMIN OPTION FOR "$group" FROM "$other"}]);
    $alice->get_ok("$ddl?name=$other")->json_is('/member_of' => [{'name' => $group, 'admin_option' => 0}]);
    $action->($other, 'revoke', {'role' => $group})->status_is(200);
    $alice->get_ok("$ddl?name=$other")->json_is('/member_of' => []);

    $action->($group, 'add_member', {'member' => $other})->status_is(200)->json_is('/sql' => [qq{GRANT "$group" TO "$other"}]);
    $alice->get_ok("$ddl?name=$group")
        ->json_is('/members' => [{'name' => $other, 'admin_option' => 0}, {'name' => $renamed, 'admin_option' => 0}]);
    $action->($group, 'remove_member', {'member' => $other})->status_is(200)->json_is('/sql' => [qq{REVOKE "$group" FROM "$other"}]);
    $alice->get_ok("$ddl?name=$group")->json_is('/members' => [{'name' => $renamed, 'admin_option' => 0}]);

    $action->($other, 'grant',    {'role' => "gs_missing_$$"})->status_is(422)->json_is('/sqlstate' => '42704');
    $action->($other, 'nonsense', {})->status_is(404);
};

subtest 'tree' => sub {
    $alice->get_ok("$srv/tree/roles")->status_is(200);
    my %nodes = map { $_->{'label'} => $_ } @{$alice->tx->res->json};
    is $nodes{$renamed}{'type'}, 'login_role',                                       'login role';
    is $nodes{$group}{'type'},   'group_role',                                       'group';
    is $nodes{$renamed}{'id'},   q{conn/} . ($srv =~ s{.*/}{}xr) . "/role/$renamed", 'node id';
    is_deeply $nodes{$renamed}{'metadata'}{'member_of'}, [$group], 'member of';
    is $nodes{$self}{'metadata'}{'is_current'}, 1, 'own role marked';
    ok !grep({ m/\Apg_/x; } keys %nodes), 'no predefined roles';
};

subtest 'own role' => sub {
    $alice->delete_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $self}})
        ->status_is(422)
        ->json_is('/error' => 'The role of this connection cannot be dropped');
    $alice->patch_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $self}, 'changes' => {'superuser' => \0}})
        ->status_is(422)
        ->json_has('/fields/superuser');
    $alice->patch_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $self}, 'changes' => {'login' => \0}})
        ->status_is(422)
        ->json_has('/fields/login');
    $alice->patch_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $self}, 'changes' => {'name' => 'x'}})
        ->status_is(422)
        ->json_has('/fields/name');
    $alice->get_ok("$ddl?name=$self")->status_is(200)->json_is('/is_current' => 1)->json_is('/superuser' => 1);
};

subtest 'drop with owned objects' => sub {
    $admin->db->query(qq{CREATE ROLE "$owner"});
    $admin->db->query(qq{CREATE TABLE "gs_owned_$$" ()});
    $admin->db->query(qq{ALTER TABLE "gs_owned_$$" OWNER TO "$owner"});
    $admin->db->query(qq{CREATE TABLE "gs_granted_$$" ()});
    $admin->db->query(qq{GRANT SELECT ON "gs_granted_$$" TO "$owner"});
    $alice->get_ok("$ddl?name=$owner")
        ->json_is('/dependencies' => [{'database' => $maintenance, 'owned' => 1, 'privileges' => 1, 'is_current' => 1}]);

    $alice->delete_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $owner}})
        ->status_is(422)
        ->json_is('/sqlstate' => '2BP01');
    $alice->post_ok(
        "$ddl/action/reassign_owned" => $alice_headers => 'json' => {'target' => {'name' => $owner}, 'options' => {'new_owner' => $self}},)
        ->status_is(200)
        ->json_is('/sql' => [qq{REASSIGN OWNED BY "$owner" TO "$self"}]);
    is $admin->db->query(q{SELECT pg_get_userbyid(relowner) FROM pg_class WHERE relname = $1}, "gs_owned_$$")->array->[0], $self,
        'reassigned';

    $alice->delete_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $owner}, 'drop_owned' => 1, 'preview' => 1})
        ->status_is(200)
        ->json_is('/sql' => [qq{DROP OWNED BY "$owner"}, qq{DROP ROLE "$owner"}]);
    $alice->delete_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $owner}, 'drop_owned' => 1})->status_is(200);
    is role_row($owner), undef, 'dropped';
    $admin->db->query(qq{DROP TABLE "gs_owned_$$", "gs_granted_$$"});

    $alice->delete_ok($ddl => $alice_headers => 'json' => {'target' => {'name' => $renamed}})
        ->status_is(200)
        ->json_is('/sql' => [qq{DROP ROLE "$renamed"}]);
    is role_row($renamed), undef, 'dropped';
};

subtest 'access' => sub {
    $alice->post_ok("$srv/db/$maintenance/ddl/role" => $alice_headers => 'json' => {'values' => {'name' => 'x'}})
        ->status_is(404, 'roles only on server level');
    $alice->post_ok($ddl => 'json' => {'values' => {'name' => "gs_csrf_$$"}})->status_is(403, 'CSRF token required');
    $bob->post_ok($ddl => $bob_headers => 'json' => {'values' => {'name' => "gs_bob_$$"}})->status_is(404, 'foreign server');
    $bob->get_ok("$srv/tree/roles")->status_is(404);
    is role_row("gs_csrf_$$") // role_row("gs_bob_$$"), undef, 'nothing created';
};

subtest 'no password in history, log and answers' => sub {
    $alice->get_ok("$srv/db/$maintenance/history?limit=100")->status_is(200);
    my $history = encode_json($alice->tx->res->json);
    like $history, qr/PASSWORD\ '\*\*\*'/x, 'history has the masked statements';
    my $log     = join "\n", @log;
    my $answers = join "\n", @answers;
    cmp_ok scalar @log,     q{>}, 50, 'log recorded';
    cmp_ok scalar @answers, q{>}, 50, 'answers recorded';
    like $answers, qr/PASSWORD\ '\*\*\*'/x, 'answers have the masked statements';

    for my $index (0 .. $#secrets + 1) {
        my $secret = $secrets[$index] // 'SCRAM-SHA-256$';
        my $json   = encode_json($secret) =~ s/\A"|"\z//gxr;
        unlike $history, qr/\Q$json\E/x,   "history: no secret $index";
        unlike $log,     qr/\Q$secret\E/x, "log: no secret $index";
        unlike $answers, qr/\Q$json\E/x,   "answers: no secret $index";
    }
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP TABLE IF EXISTS "gs_owned_$$", "gs_granted_$$"});
$admin->db->query(qq{DROP ROLE IF EXISTS "$_"}) for map { s/"/""/gxr } reverse @roles;

done_testing;

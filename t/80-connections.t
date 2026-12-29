# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use Mojo::JSON;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}});
my $app  = $test->app;

# alice administers, bob uses what his group is assigned
$app->users->add('alice', $app->passwords->hash('alice-password-123'), 'is_admin' => 1);
my $bob_id  = $app->users->add('bob', $app->passwords->hash('bob-password-123'));
my $readers = $app->groups->add('Readers');
$app->groups->add_member($readers, $bob_id);
$app->groups->set_rule($readers, 'tree.browse', 'allow');

sub login ($name) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => "$name-password-123"})->status_is(200);
    return ($client, {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')});
}

my ($alice, $alice_headers) = login('alice');
my ($bob,   $bob_headers)   = login('bob');

my $admin = '/api/admin/servers';

my %profile = (
    'name'     => 'Produktion',
    'host'     => 'db.example.org',
    'port'     => 5433,
    'username' => 'admin',
    'password' => 'Sup3r-Secret!',
    'ssl_mode' => 'require',
);

sub credential ($id, $name) {
    my ($found) = grep { $_->{'name'} eq $name } @{$app->server_credentials->list($id)};
    return $found ? $app->server_credentials->find_with_secret($id, $found->{'id'}) : undef;
}

subtest 'authentication, CSRF and administrators only' => sub {
    my $anon = Test::Mojo->new($app);
    $anon->get_ok('/api/connections')->status_is(401)->json_is('/error' => 'Authentication required');
    $anon->post_ok($admin => 'json' => \%profile)->status_is(401);
    $alice->post_ok($admin => 'json' => \%profile)->status_is(403, 'no CSRF token');
    $bob->get_ok($admin)->status_is(403)->json_is('/permission' => 'app.admin');
    $bob->post_ok($admin             => $bob_headers => 'json' => \%profile)->status_is(403);
    $bob->post_ok("$admin/test"      => $bob_headers => 'json' => \%profile)->status_is(403);
    $bob->post_ok('/api/connections' => $bob_headers => 'json' => \%profile)->status_is(404, 'old route is gone');
};

my $id;

subtest 'create' => sub {
    $alice->post_ok($admin => $alice_headers => 'json' => {%profile, 'name' => 'Rewrite', 'maintenance_db' => 'x db=y'})
        ->status_is(422)
        ->json_like('/fields/maintenance_db' => qr/db=/x, 'DBD::Pg rewrite text refused');
    $alice->post_ok($admin => $alice_headers => 'json' => {%profile, 'name' => 'Rewrite', 'host' => 'database=z'})
        ->status_is(422)
        ->json_like('/fields/host' => qr/database=/x, 'host refused');
    $alice->post_ok($admin => $alice_headers => 'json' => \%profile)
        ->status_is(201)
        ->header_like('Location' => qr{/api/admin/servers/\d+\z}x)
        ->json_is('/name'                     => 'Produktion')
        ->json_is('/port'                     => 5433)
        ->json_is('/maintenance_db'           => 'postgres', 'default maintenance_db')
        ->json_is('/ssl_mode'                 => 'require')
        ->json_is('/username'                 => 'admin')
        ->json_is('/has_password'             => Mojo::JSON->true)
        ->json_is('/credentials/0/name'       => 'default')
        ->json_is('/credentials/0/is_default' => Mojo::JSON->true)
        ->json_is('/access'                   => [])
        ->json_hasnt('/password')
        ->json_hasnt('/encrypted_password');
    $id = $alice->tx->res->json('/id');
    unlike $alice->tx->res->body, qr/Sup3r|v1:/x, 'no password or ciphertext in body';

    my $row = credential($id, 'default');
    like $row->{'encrypted_password'},   qr/\Av1:/x, 'stored encrypted';
    unlike $row->{'encrypted_password'}, qr/Sup3r/,  'not plaintext';
    is $app->crypto->decrypt($row->{'encrypted_password'}, "credential:$row->{'id'}"), 'Sup3r-Secret!', 'credential key context';

    $alice->post_ok($admin => $alice_headers => 'json' => {%profile, 'name' => 'ohne pw', 'password' => undef})
        ->status_is(201)
        ->json_is('/has_password' => Mojo::JSON->false);
    $alice->post_ok($admin => $alice_headers => 'json' => {%profile, 'name' => '  Dev  ', 'port' => '6432'})
        ->status_is(201)
        ->json_is('/name' => 'Dev', 'trimmed')
        ->json_is('/port' => 6432,  'numeric port');
};

subtest 'encryption is the default of new profiles' => sub {
    my %plain = %profile;
    delete $plain{'ssl_mode'};
    $alice->post_ok($admin => $alice_headers => 'json' => {%plain, 'name' => 'default'})->status_is(201)->json_is('/ssl_mode' => 'require');
    $app->servers->remove($alice->tx->res->json('/id'));
};

subtest 'validation' => sub {
    $alice->post_ok($admin => $alice_headers => 'json' => {})
        ->status_is(422)
        ->json_is('/error'           => 'Validation failed')
        ->json_is('/fields/name'     => 'is required')
        ->json_is('/fields/host'     => 'is required')
        ->json_is('/fields/username' => 'is required');

    my %cases = (
        'port 0'          => [{'port'     => 0},         'port'],
        'port 70000'      => [{'port'     => 70000},     'port'],
        'port text'       => [{'port'     => '54x'},     'port'],
        'port fraction'   => [{'port'     => '5432.5'},  'port'],
        'bad ssl_mode'    => [{'ssl_mode' => 'maybe'},   'ssl_mode'],
        'host whitespace' => [{'host'     => 'a b'},     'host'],
        'unix socket'     => [{'host'     => '/run/pg'}, 'host'],
        'control char'    => [{'name'     => "x\ty"},    'name'],
        'name too long'   => [{'name'     => 'n' x 101}, 'name'],
        'array value'     => [{'username' => ['a']},     'username'],
        'password object' => [{'password' => {}},        'password'],
    );
    for my $case (sort keys %cases) {
        my ($override, $field) = @{$cases{$case}};
        $alice->post_ok($admin => $alice_headers => 'json' => {%profile, 'name' => "case $case", %{$override}})
            ->status_is(422, $case)
            ->json_has("/fields/$field");
    }

    $alice->post_ok($admin => $alice_headers => 'json' => {%profile, 'name' => 'PRODUKTION'})
        ->status_is(422)
        ->json_is('/fields/name' => 'already exists', 'name unique (case-insensitive)');
    $alice->post_ok($admin => $alice_headers => 'json' => [1])->status_is(400);
};

subtest 'list and show' => sub {
    $alice->get_ok('/api/connections')
        ->status_is(200)
        ->json_is('/0/name' => 'Dev')
        ->json_is('/1/name' => 'ohne pw')
        ->json_is('/2/name' => 'Produktion')
        ->json_hasnt('/0/username', 'no login in the user view');
    is scalar @{$alice->tx->res->json}, 3, 'administrators see every profile';
    $alice->get_ok($admin)->status_is(200)->json_is('/2/username' => 'admin', 'administrator view with login');
    unlike $alice->tx->res->body, qr/Sup3r|encrypted|v1:/x, 'no secrets in list';

    $bob->get_ok('/api/connections')->status_is(200)->json_is('' => [], 'bob sees nothing unassigned');
    $bob->get_ok("/api/connections/$id")->status_is(404)->json_is('/error' => 'Server not found');
    $alice->get_ok("/api/connections/$id")->status_is(200)->json_is('/id' => $id)->json_hasnt('/password');
    $alice->get_ok('/api/connections/99999')->status_is(404);
    $alice->get_ok('/api/connections/abc')->status_is(404);
};

my ($default_id, $readonly_id);

subtest 'credentials' => sub {
    $alice->post_ok(
        "$admin/$id/credentials" => $alice_headers => 'json' => {'name' => 'readonly', 'username' => 'gs_ro', 'password' => 'ro-pw'},)
        ->status_is(201)
        ->json_is('/credentials/0/name'         => 'default', 'default first')
        ->json_is('/credentials/1/name'         => 'readonly')
        ->json_is('/credentials/1/has_password' => Mojo::JSON->true);
    $default_id  = $alice->tx->res->json('/credentials/0/id');
    $readonly_id = $alice->tx->res->json('/credentials/1/id');
    is $app->crypto->decrypt(credential($id, 'readonly')->{'encrypted_password'}, "credential:$readonly_id"), 'ro-pw', 'own key context';

    $alice->post_ok("$admin/$id/credentials" => $alice_headers => 'json' => {'name' => 'READONLY', 'username' => 'x'})
        ->status_is(422)
        ->json_is('/fields/name' => 'already exists');
    $alice->post_ok("$admin/$id/credentials" => $alice_headers => 'json' => {'name' => 'x'})
        ->status_is(422)
        ->json_is('/fields/username' => 'is required');
    $alice->post_ok("$admin/$id/credentials" => $alice_headers => 'json' => {'name' => 'x', 'username' => 'y', 'is_default' => 'yes'})
        ->status_is(422)
        ->json_has('/fields/is_default');
    $alice->post_ok("$admin/99999/credentials" => $alice_headers => 'json' => {'name' => 'x', 'username' => 'y'})->status_is(404);

    $alice->put_ok("$admin/$id/credentials/$readonly_id" => $alice_headers => 'json' => {'password' => undef, 'username' => 'gs_reader'})
        ->status_is(200)
        ->json_is('/credentials/1/username'     => 'gs_reader')
        ->json_is('/credentials/1/has_password' => Mojo::JSON->false, 'password removed');
    $alice->put_ok("$admin/$id/credentials/$readonly_id" => $alice_headers => 'json' => {'password' => 'ro-pw-2', 'is_default' => \1})
        ->status_is(200)
        ->json_is('/credentials/0/name' => 'readonly', 'is the default now')
        ->json_is('/username'           => 'gs_reader');
    $alice->put_ok("$admin/$id/credentials/$default_id" => $alice_headers => 'json' => {'is_default' => \1})->status_is(200);
    $alice->put_ok("$admin/$id/credentials/99999"       => $alice_headers => 'json' => {})
        ->status_is(404)
        ->json_is('/error' => 'Credential not found');
};

subtest 'assignments' => sub {
    $alice->put_ok(
        "$admin/$id/access" => $alice_headers => 'json' => [{'group_id' => $readers, 'credential_id' => $readonly_id, 'priority' => 5}],)
        ->status_is(200)
        ->json_is('/access/0/group'      => 'Readers')
        ->json_is('/access/0/credential' => 'readonly')
        ->json_is('/access/0/priority'   => 5);

    $bob->get_ok('/api/connections')->status_is(200)->json_is('/0/id' => $id, 'bob sees the assigned profile')->json_hasnt('/0/username');
    $bob->get_ok("/api/connections/$id")->status_is(200);
    is $app->connmgr->connection($bob_id, $id)->{'username'}, 'gs_reader', 'bob connects with the readonly login';

    my %bad = (
        'not an array'       => [{},                                                                                400],
        'unknown group'      => [[{'group_id' => 999, 'credential_id' => $readonly_id}],                            422],
        'foreign credential' => [[{'group_id' => $readers, 'credential_id' => 999}],                                422],
        'twice'              => [[map { {'group_id' => $readers, 'credential_id' => $readonly_id} } 1 .. 2],        422],
        'priority text'      => [[{'group_id' => $readers, 'credential_id' => $readonly_id, 'priority' => 'high'}], 422],
    );
    for my $case (sort keys %bad) {
        my ($body, $status) = @{$bad{$case}};
        $alice->put_ok("$admin/$id/access" => $alice_headers => 'json' => $body)->status_is($status, $case);
    }
    $bob->get_ok('/api/connections')->json_is('/0/id' => $id, 'failed changes keep the assignments');
};

subtest 'update' => sub {
    my $alice_id = $app->users->find_by_username('alice')->{'id'};
    my $cipher   = credential($id, 'default')->{'encrypted_password'};

    $app->connmgr->pool('some-session', $alice_id, $id);
    $app->connmgr->pool('bob-session',  $bob_id,   $id);
    is scalar @{$app->connmgr->stats}, 2, 'pools exist';

    $alice->put_ok("$admin/$id" => $alice_headers => 'json' => {'maintenance_db' => 'app', 'port' => 5433})
        ->status_is(200)
        ->json_is('/maintenance_db' => 'app')
        ->json_is('/host'           => 'db.example.org', 'other fields kept')
        ->json_is('/has_password'   => Mojo::JSON->true);
    is credential($id, 'default')->{'encrypted_password'}, $cipher, 'password kept when absent';
    is_deeply $app->connmgr->stats, [], 'pools of every user invalidated on update';

    $alice->put_ok("$admin/$id" => $alice_headers => 'json' => {'password' => 'neu-geheim', 'username' => 'root'})
        ->status_is(200)
        ->json_is('/username' => 'root');
    my $row = credential($id, 'default');
    isnt $row->{'encrypted_password'},                                                 $cipher,      'password replaced';
    is $app->crypto->decrypt($row->{'encrypted_password'}, "credential:$row->{'id'}"), 'neu-geheim', 'new password stored';

    $alice->put_ok("$admin/$id" => $alice_headers => 'json' => {'password' => undef})
        ->status_is(200)
        ->json_is('/has_password' => Mojo::JSON->false, 'password removed');

    $alice->put_ok("$admin/$id" => $alice_headers => 'json' => {'name' => 'Dev'})
        ->status_is(422)
        ->json_is('/fields/name' => 'already exists');
    $alice->put_ok("$admin/$id"   => $alice_headers => 'json' => {'name'     => 'Produktion'})->status_is(200, 'own name ok');
    $alice->put_ok("$admin/$id"   => $alice_headers => 'json' => {'ssl_mode' => 'nope'})->status_is(422);
    $alice->put_ok("$admin/$id"   => 'json'         => {'port' => 1})->status_is(403, 'CSRF');
    $alice->put_ok("$admin/99999" => $alice_headers => 'json' => {'port' => 1})->status_is(404);

    my ($entry) = @{$app->audit_log->list('action' => 'admin.server_update', 'limit' => 1)};
    is $entry->{'user_id'}, $alice_id, 'changes are audited';
};

# A stored password is only sent to the server it was entered for (#12)
subtest 'changed target needs the passwords again' => sub {
    my $again = 'is required again when host, port or ssl_mode changes';
    $app->set_credential_password($default_id, 'Sup3r-Secret!');
    my $stored = sub { return {%{$app->servers->find($id)}{qw(host port ssl_mode)}}; };
    my $secret = sub ($name) {
        my $row = credential($id, $name);
        return
            defined $row->{'encrypted_password'} ? $app->crypto->decrypt($row->{'encrypted_password'}, "credential:$row->{'id'}") : undef;
    };
    my $before = $stored->();
    my $other  = "credential_passwords.$readonly_id";

    for my $change ({'host' => 'evil.example.org'}, {'port' => 5999}, {'ssl_mode' => 'disable'}) {
        my ($field) = keys %{$change};
        $alice->put_ok("$admin/$id" => $alice_headers => 'json' => $change)
            ->status_is(422, "update: $field")
            ->json_is('/fields' => {'password' => $again, $other => $again});
        $alice->post_ok("$admin/test" => $alice_headers => 'json' => {'id' => $id, %{$change}})
            ->status_is(422, "test: $field")
            ->json_is('/fields' => {'password' => $again});
        $alice->post_ok("$admin/test" => $alice_headers => 'json' => {'id' => $id, 'credential_id' => $readonly_id, %{$change}})
            ->status_is(422, "test with another login: $field");
    }
    $alice->put_ok("$admin/$id" => $alice_headers => 'json' => {'host' => 'new.example.org', 'password' => 'new-pw'})
        ->status_is(422)
        ->json_is('/fields' => {$other => $again}, 'the other logins need theirs, too');
    is_deeply $stored->(), $before, 'nothing is changed';
    is $secret->('default'), 'Sup3r-Secret!', 'nor the password';

    for my $bad ([], {$readonly_id => []}, {$default_id => 'x'}, {'999' => 'x'}) {
        $alice->put_ok("$admin/$id" => $alice_headers => 'json' => {'credential_passwords' => $bad})->status_is(422);
    }

    $alice->put_ok(
        "$admin/$id" => $alice_headers => 'json' =>
            {'host' => 'new.example.org', 'password' => 'new-pw', 'credential_passwords' => {$readonly_id => 'new-ro'}},
    )->status_is(200)->json_is('/host' => 'new.example.org');
    is $secret->('default'),  'new-pw', 'new password';
    is $secret->('readonly'), 'new-ro', 'new password of the other login';

    $alice->put_ok("$admin/$id" => $alice_headers => 'json' => {%{$stored->()}, 'name' => 'Produktion', 'port' => '5433'})
        ->status_is(200, 'same target: no password needed');
    is $secret->('default'), 'new-pw', 'kept';

    $alice->put_ok(
        "$admin/$id" => $alice_headers => 'json' =>
            {'port' => 5434, 'password' => undef, 'credential_passwords' => {$readonly_id => undef}},
    )->status_is(200, 'or they are removed');
    is_deeply [map { $secret->($_) } qw(default readonly)], [undef, undef], 'no password left';
    $alice->put_ok("$admin/$id" => $alice_headers => 'json' => {'port' => 5435})->status_is(200, 'nothing stored, nothing needed');
};

subtest 'remove a credential' => sub {
    $alice->delete_ok("$admin/$id/credentials/$readonly_id" => $alice_headers)
        ->status_is(200)
        ->json_is('/access'             => [], 'its assignments are gone')
        ->json_is('/credentials/0/name' => 'default');
    $bob->get_ok("/api/connections/$id")->status_is(404, 'bob lost access');
};

subtest 'delete' => sub {
    my $alice_id = $app->users->find_by_username('alice')->{'id'};
    $app->connmgr->pool('some-session', $alice_id, $id);

    $alice->delete_ok("$admin/$id")->status_is(403, 'CSRF');
    $alice->delete_ok("$admin/$id" => $alice_headers)->status_is(204);
    is_deeply $app->connmgr->stats, [], 'pools closed';
    $alice->get_ok("/api/connections/$id")->status_is(404);
    $alice->delete_ok("$admin/$id" => $alice_headers)->status_is(404);
    is_deeply $app->server_credentials->list($id), [], 'credentials deleted with it';
};

subtest 'connection test errors' => sub {
    $alice->post_ok("$admin/test" => $alice_headers => 'json' => {'host' => 'localhost', 'port' => 1, 'username' => 'x'})
        ->status_is(400)
        ->json_is('/error' => 'Could not connect to database server')
        ->json_like('/detail' => qr/\S/x);
    $alice->post_ok("$admin/test" => $alice_headers => 'json' => {'host' => 'h'})
        ->status_is(422)
        ->json_is('/fields/username' => 'is required')
        ->json_hasnt('/fields/name');
    $alice->post_ok("$admin/test" => $alice_headers => 'json' => {'id' => 99999})->status_is(404);
    my $other = $app->add_server({'name' => 'local', 'host' => 'localhost', 'port' => 1}, {'username' => 'x'});
    $alice->post_ok("$admin/test" => $alice_headers => 'json' => {'id' => $other})->status_is(400, 'stored profile and login');
    $alice->post_ok("$admin/test" => $alice_headers => 'json' => {'id' => $other, 'credential_id' => 999})
        ->status_is(404)
        ->json_is('/error' => 'Credential not found');
    $alice->post_ok("$admin/test" => 'json' => {'host' => 'h', 'username' => 'u'})->status_is(403);
};

done_testing;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use Mojo::File;
use Mojo::Promise;
use Mojo::Util qw(b64_decode);
use Gagnastjori::Service::Password;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;

# Cheap Argon2 parameters keep the test fast
my %FAST = ('t_cost' => 1, 'm_cost' => '1M');
my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {%FAST}});
my $app  = $test->app;

my $alice = $app->users->add('alice', $app->passwords->hash('alice-password-1'), 'is_admin' => 1);
my $bob   = $app->users->add('bob',   $app->passwords->hash('bob-password-123'), 'is_admin' => 1);

# Test-only routes behind authentication
my $auth = $app->routes->find('authenticated');
$auth->get(
    '/test/protected' => {'perm' => 'authenticated'} => sub ($c) { $c->render('json' => {'user' => $c->current_user->{'username'}}); },);
$auth->post('/test/protected' => {'perm' => 'authenticated'} => sub ($c) { $c->render('json' => {'session_id' => $c->session_id}); });

my @logouts;
$app->hook('after_logout' => sub ($c, $session_id) { push @logouts, $session_id; });

sub login_ok ($test, $username, $password) {
    return $test->post_ok('/api/login' => 'json' => {'username' => $username, 'password' => $password});
}

subtest 'unauthenticated access' => sub {
    $test->get_ok('/api/me')->status_is(401)->json_is('/error' => 'Authentication required');
    $test->get_ok('/api/test/protected')->status_is(401);
    $test->post_ok('/api/logout')->status_is(401);
    $test->get_ok('/api/health')->status_is(200, 'health stays public');
};

subtest 'login validation' => sub {
    $test->post_ok('/api/login' => {'Content-Type' => 'text/plain'} => '{"username":"alice","password":"alice-password-1"}')
        ->status_is(415, 'non-JSON content type rejected (login CSRF)');
    $test->post_ok('/api/login' => 'json' => {'username' => 'alice'})->status_is(400);
    $test->post_ok('/api/login' => 'json' => {'username' => ['alice'], 'password' => 'x'})->status_is(400);
    $test->post_ok('/api/login' => 'json' => [])->status_is(400);

    login_ok($test, 'alice',  'wrong')->status_is(401)->json_is('/error' => 'Invalid username or password');
    login_ok($test, 'nobody', 'wrong')->status_is(401)->json_is(
        '/error' => 'Invalid username or password',
        'same message for unknown user',
    );
    $test->get_ok('/api/me')->status_is(401, 'still logged out');
    $app->login_failures->clear;
};

my ($csrf, $session_id);

subtest 'login' => sub {
    login_ok($test, 'ALICE', 'alice-password-1')
        ->status_is(200)
        ->json_is('/id'       => $alice)
        ->json_is('/username' => 'alice')
        ->json_like('/csrf_token' => qr/\A[A-Za-z0-9_-]{43}\z/x);
    $csrf = $test->tx->res->json('/csrf_token');

    my $cookie = $test->tx->res->cookie('gagnastjori');
    is $cookie->name,     'gagnastjori', 'cookie name';
    is $cookie->samesite, 'Strict',      'SameSite=Strict';
    ok $cookie->httponly, 'HttpOnly';
    my ($payload) = split m/--/x, $cookie->value;
    unlike b64_decode($payload =~ tr/-_/+\//r) // '', qr/user_id|csrf_token/x, 'session content encrypted';

    $test->get_ok('/api/me')->status_is(200)->json_is('/username' => 'alice')->json_is('/csrf_token' => $csrf);
    $test->get_ok('/api/test/protected')->status_is(200)->json_is('/user' => 'alice');
};

subtest 'CSRF protection' => sub {
    $test->post_ok('/api/test/protected')->status_is(403)->json_is('/error' => 'Invalid or missing CSRF token');
    $test->post_ok('/api/test/protected' => {'X-CSRF-Token' => 'forged'})->status_is(403);
    $test->post_ok('/api/test/protected' => {'X-CSRF-Token' => $csrf})->status_is(200)->json_like('/session_id' => qr/\S{43}/x);
    $session_id = $test->tx->res->json('/session_id');
};

subtest 'theme preference' => sub {
    my $client = Test::Mojo->new($app);
    $client->get_ok('/')
        ->status_is(200)
        ->attr_is('html', 'data-theme' => 'auto', 'automatic before login')
        ->attr_is('meta[name="color-scheme"]', 'content' => 'light dark');
    login_ok($client, 'bob', 'bob-password-123')->status_is(200)->json_is('/theme' => undef);
    my $token_header = {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')};

    $client->put_ok('/api/me/theme' => $token_header => 'json' => {'theme' => 'dark'})->status_is(200)->json_is('/theme' => 'dark');
    $client->get_ok('/api/me')->json_is('/theme' => 'dark');
    $client->get_ok('/')
        ->attr_is('html', 'data-theme' => 'dark', 'rendered into the page')
        ->attr_is('meta[name="color-scheme"]', 'content' => 'dark');
    $client->put_ok('/api/me/theme' => $token_header => 'json' => {'theme' => 'light'})->status_is(200)->json_is('/theme' => 'light');
    $client->get_ok('/')->attr_is('html', 'data-theme' => 'light');

    $client->put_ok('/api/me/theme' => $token_header => 'json' => {'theme' => 'blue'})->status_is(422)->json_has('/fields/theme');
    $client->put_ok('/api/me/theme' => $token_header => 'json' => {'theme' => ['dark']})->status_is(422);
    $client->put_ok('/api/me/theme' => $token_header => 'json' => {})->status_is(400);
    $client->put_ok('/api/me/theme' => 'json'        => {'theme' => 'dark'})->status_is(403, 'CSRF token required');
    Test::Mojo->new($app)->put_ok('/api/me/theme' => 'json' => {'theme' => 'dark'})->status_is(401);
    $client->get_ok('/api/me')->json_is('/theme' => 'light', 'unchanged by invalid requests');

    $client->put_ok('/api/me/theme' => $token_header => 'json' => {'theme' => undef})->status_is(200)->json_is('/theme' => undef);
    $client->get_ok('/')->attr_is('html', 'data-theme' => 'auto', 'back to the system');
    is $app->users->find($alice)->{'theme'}, undef, 'other users unchanged';
};

subtest 'logout' => sub {
    $test->post_ok('/api/logout')->status_is(403, 'logout needs CSRF token');
    $test->post_ok('/api/logout' => {'X-CSRF-Token' => $csrf})->status_is(204);
    is_deeply \@logouts, [$session_id], 'after_logout hook received session id';
    $test->get_ok('/api/me')->status_is(401, 'logged out');
};

subtest 'new login gets new session id and token' => sub {
    login_ok($test, 'alice', 'alice-password-1')->status_is(200);
    isnt $test->tx->res->json('/csrf_token'), $csrf, 'new CSRF token';
    $csrf = $test->tx->res->json('/csrf_token');
    $test->post_ok('/api/test/protected' => {'X-CSRF-Token' => $csrf})->status_is(200);
    isnt $test->tx->res->json('/session_id'), $session_id, 'new session id';
};

subtest 'sessions are per user' => sub {
    my $test2 = Test::Mojo->new($app);
    login_ok($test2, 'bob', 'bob-password-123')->status_is(200)->json_is('/id' => $bob);
    $test2->get_ok('/api/me')->json_is('/username' => 'bob');
    $test->get_ok('/api/me')->json_is('/username' => 'alice', 'other client unaffected');
};

subtest 'deleted user loses access' => sub {
    my $id    = $app->users->add('carol', $app->passwords->hash('carol-password-1'), 'is_admin' => 1);
    my $test3 = Test::Mojo->new($app);
    login_ok($test3, 'carol', 'carol-password-1')->status_is(200);
    $app->users->remove($id);
    $test3->get_ok('/api/me')->status_is(401);
};

# Another client with the cookies of $client, as if they had been copied
sub copy_of ($client) {
    my $copy = Test::Mojo->new($client->app);
    $copy->ua->cookie_jar->add(@{$client->ua->cookie_jar->all});
    return $copy;
}

# The cookie alone does not make a session: it must not have been ended (#7)
subtest 'a copied cookie is worthless after logout' => sub {
    my $client = Test::Mojo->new($app);
    login_ok($client, 'bob', 'bob-password-123')->status_is(200);
    my $token = $client->tx->res->json('/csrf_token');
    my $copy  = copy_of($client);
    $copy->get_ok('/api/me')->status_is(200, 'valid before');
    my $late  = copy_of($client);
    my $other = Test::Mojo->new($app);
    login_ok($other, 'bob', 'bob-password-123')->status_is(200);

    $client->post_ok('/api/logout' => {'X-CSRF-Token' => $token})->status_is(204);
    @logouts = ();
    $late->get_ok('/')->status_is(200); # renews the cookie, not the session
    $late->get_ok('/api/me')->status_is(401, 'copy ended')->json_is('/error' => 'Authentication required');
    is scalar @logouts, 1, 'connections of the ended session released';
    $copy->post_ok('/api/test/protected' => {'X-CSRF-Token' => $token})->status_is(401, 'also with the CSRF token');
    $other->get_ok('/api/me')->status_is(200, 'other session of the user goes on');
};

subtest 'sessions end with the password and when disabled' => sub {
    my $id     = $app->users->add('gina', $app->passwords->hash('gina-password-12'));
    my $client = Test::Mojo->new($app);
    login_ok($client, 'gina', 'gina-password-12')->status_is(200);
    $app->users->set_password_hash($id, $app->passwords->hash('gina-password-12'));
    $client->get_ok('/api/me')->status_is(200, 'new hash of the same password (login)');
    $app->users->change_password($id, $app->passwords->hash('gina-password-34'));
    $client->get_ok('/api/me')->status_is(401, 'password changed');

    login_ok($client, 'gina', 'gina-password-34')->status_is(200);
    $app->users->set_disabled($id, 1);
    $app->users->set_disabled($id, 0);
    $client->get_ok('/api/me')->status_is(401, 'stays ended when enabled again');
    login_ok($client, 'gina', 'gina-password-34')->status_is(200);
    $app->users->set_disabled($id, 0);
    $client->get_ok('/api/me')->status_is(200, 'enabling an enabled user changes nothing');
};

subtest 'list of sessions' => sub {
    my $sessions = $app->login_sessions;
    my $user     = $app->users->find($bob);
    my ($now, $max) = (time, $sessions->expiration);
    is $max, 8 * 3600, 'configured session_expiration';
    ok $sessions->start('s1', $user, $now), 'started';
    ok $sessions->is_open('s1',   $bob,   $now),                 'open';
    ok !$sessions->is_open('s1',  $alice, $now),                 'not for another user';
    ok !$sessions->is_open('s2',  $bob,   $now),                 'unknown';
    ok !$sessions->is_open(undef, $bob,   $now),                 'without id';
    ok $sessions->is_open('s1',   $bob,   $now + $max - 60),     'used again';
    ok $sessions->is_open('s1',   $bob,   $now + 2 * $max - 90), 'as long as it is used';
    ok !$sessions->is_open('s1',  $bob,   $now + 4 * $max),      'expired';

    $sessions->start('s3', $user, $now + 4 * $max);
    is $app->sqlite->db->query(q{SELECT count(*) FROM login_sessions WHERE session_id = 's1'})->array->[0], 0, 'expired ones removed';
    $app->sqlite->db->delete('login_sessions', {'session_id' => 's3'});
    ok !$sessions->start('s4', {%{$user}, 'password_hash' => 'old'}, $now), 'password changed during the login';
    ok !$sessions->is_open('s4', $bob, $now),                               'not started';
};

subtest 'brute-force throttling' => sub {
    $app->login_failures->clear;
    my $test4 = Test::Mojo->new($app);
    login_ok($test4, 'bob', "wrong-$_")->status_is(401) for 1 .. 5;
    login_ok($test4, 'bob', 'bob-password-123')
        ->status_is(429, 'blocked even with correct password')
        ->header_like('Retry-After' => qr/\A\d+\z/x);
    login_ok($test4, 'alice', 'alice-password-1')->status_is(200, 'other user not affected');
    $app->login_failures->clear;
    login_ok($test4, 'bob', 'bob-password-123')->status_is(200, 'allowed after reset');
};

subtest 'throttle per client address, shared and bounded' => sub {
    my $failures = $app->login_failures;
    $failures->clear;
    my $now = time;
    $failures->add("user$_", '192.0.2.1', $now) for 1 .. 29;
    is $failures->retry_after('fresh', '192.0.2.1', $now), 0, 'below the limit per address';
    $failures->add('user30', '192.0.2.1', $now);
    ok $failures->retry_after('fresh', '192.0.2.1', $now) > 0, 'many user names from one address: blocked';
    is $failures->retry_after('fresh', '192.0.2.2', $now),                     0, 'other address not affected';
    is $failures->retry_after('fresh', '192.0.2.1', $now + $failures->window), 0, 'allowed after the window';

    $failures->add('late', '192.0.2.3', $now + $failures->window + 1);
    is $app->sqlite->db->query('SELECT count(*) FROM login_failures')->array->[0], 1, 'expired failures removed';
    $failures->clear;

    # One account from many addresses
    $failures->add('Dana', "192.0.2.$_", $now) for 1 .. 49;
    is $failures->retry_after('dana', '198.51.100.1', $now), 0, 'below the limit per account';
    $failures->add('dana', '192.0.2.50', $now);
    ok $failures->retry_after('dana', '198.51.100.1', $now) > 0, 'one account from many addresses: blocked';
    is $failures->retry_after('dana', '198.51.100.1', $now, 1), 0, 'but not in a browser that has logged in before';
    is $failures->retry_after('erin', '198.51.100.1', $now), 0, 'other account not affected';
    $failures->clear;

    # An IPv6 client has a whole /64
    $failures->add('dana', "2001:db8:1:2::$_", $now) for 1 .. 5;
    ok $failures->retry_after('dana', '2001:DB8:1:2:ffff:1:2:3', $now) > 0, 'IPv6: same /64';
    is $failures->retry_after('dana', '2001:db8:1:3::1', $now), 0, 'IPv6: another one';
    $failures->add('erin', "::ffff:192.0.2.$_", $now) for (1) x 5;
    ok $failures->retry_after('erin', '192.0.2.1', $now) > 0, 'IPv4-mapped address';
    is $failures->retry_after('erin', '::ffff:192.0.2.2', $now), 0, 'counted as IPv4';
    $failures->clear;

    # A second application (another worker) on the same database
    my $dir      = Mojo::File::tempdir();
    my %config   = ('app_db' => $dir->child('app.db')->to_string, 'argon2' => {%FAST});
    my $worker_a = Test::Mojo->new('Gagnastjori', {%config});
    $worker_a->app->users->add('erin', $worker_a->app->passwords->hash('erin-password-12'), 'is_admin' => 1);
    my $worker_b = Test::Mojo->new('Gagnastjori', {%config});
    login_ok($worker_a, 'erin', "wrong-$_")->status_is(401) for 1 .. 3;
    login_ok($worker_b, 'erin', "wrong-$_")->status_is(401) for 4 .. 5;
    login_ok($worker_b, 'erin', 'erin-password-12')->status_is(429, 'failures of both workers count');
    login_ok($worker_a, 'erin', 'erin-password-12')->status_is(429, 'in both');

    # Sessions too: one process ends what the other started
    $worker_a->app->login_failures->clear;
    login_ok($worker_a, 'erin', 'erin-password-12')->status_is(200);
    my $erin = $worker_a->tx->res->json('/id');
    $worker_b->app->users->change_password($erin, $worker_b->app->passwords->hash('erin-password-34'));
    $worker_a->get_ok('/api/me')->status_is(401, 'session ended by another process');
};

subtest 'attack on one account' => sub {
    my $failures = $app->login_failures;
    $failures->clear;
    my ($known, $other) = map { Test::Mojo->new($app) } 1 .. 2;
    login_ok($known, 'bob',   'bob-password-123')->status_is(200);
    login_ok($other, 'alice', 'alice-password-1')->status_is(200);
    $failures->add('bob', "192.0.2.$_") for 1 .. 50;
    login_ok(Test::Mojo->new($app), 'bob', 'bob-password-123')->status_is(429, 'refused from anywhere');
    login_ok($other,                'bob', 'bob-password-123')->status_is(429, 'also with the cookie of another account');
    login_ok($known,                'bob', 'bob-password-123')->status_is(200, 'the own browser still gets in');
    login_ok($known,                'bob', "wrong-$_")->status_is(401) for 1 .. 5;
    login_ok($known,                'bob', 'bob-password-123')->status_is(429, 'with the limit per address');
    $failures->clear;
};

# Statuses of logins sent at the same time: [username, password], ...
sub parallel ($client, @logins) {
    my $agent = $client->ua->max_connections(0);
    my @codes;
    Mojo::Promise->all(
        map {
            $agent->post_p('/api/login' => 'json' => {'username' => $_->[0], 'password' => $_->[1]})->then(sub ($transaction) {
                push @codes, $transaction->res->code;
            })
        } @logins,
    )->wait;
    return [sort @codes];
}

subtest 'logins at the same time' => sub {
    my $slow   = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 4, 'm_cost' => '64M'}});
    my $hasher = $slow->app->passwords;
    $slow->app->users->add('gina', $hasher->hash('gina-password-12'), 'is_admin' => 1);

    my @order;
    my $agent = $slow->ua;
    Mojo::Promise->all(
        $agent->post_p('/api/login' => 'json' => {'username' => 'gina', 'password' => 'gina-password-12'})->then(sub ($transaction) {
            push @order, 'login ' . $transaction->res->code;
        }),
        Mojo::Promise->timer(0.02)->then(sub { return $agent->get_p('/api/health'); })->then(sub { push @order, 'health'; }),
    )->wait;
    is_deeply \@order, ['health', 'login 200'], 'others are served while a password is checked';

    is_deeply parallel($slow, map { ['gina', "wrong-$_"] } 1 .. 8), [(401) x 5, (429) x 3], 'the throttle counts attempts under way';
    $slow->app->login_failures->clear;

    $hasher->max_parallel(1)->max_waiting(1);
    is_deeply parallel($slow, map { ["user$_", 'wrong'] } 1 .. 4), [401, 401, 503, 503], 'overload';
    is $slow->app->sqlite->db->query('SELECT count(*) FROM login_failures')->array->[0], 2, 'unchecked passwords do not count';
};

subtest 'X-Forwarded-For without proxy support is logged' => sub {
    my @warnings;
    my $level = $app->log->level;
    $app->log->level('warn');
    my $subscriber = $app->log->on('message' => sub ($log, $level, @lines) { push @warnings, "@lines" if $level eq 'warn'; });
    $test->post_ok('/api/login' => {'X-Forwarded-For' => '198.51.100.7'} => 'json' => {'username' => 'nobody', 'password' => 'x'})
        ->status_is(401);
    $app->log->unsubscribe('message' => $subscriber)->level($level);
    like "@warnings", qr/reverse\ proxy\ support\ is\ off/x, 'warning';
    my $failure = $app->sqlite->db->select('login_failures', undef, {'username' => 'nobody'})->hash;
    is $failure->{'address'}, '127.0.0.1', 'counted for the proxy address (header not trusted)';
    $app->login_failures->clear;
};

subtest 'Secure flag of the session cookie' => sub {
    my $flag = sub ($config, %headers) {
        my $client = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {%FAST}, %{$config}});
        $client->app->users->add('frank', $client->app->passwords->hash('frank-password-1'), 'is_admin' => 1);
        $client->post_ok('/api/login' => \%headers => 'json' => {'username' => 'frank', 'password' => 'frank-password-1'})->status_is(200);
        my $cookie = $client->tx->res->cookie('gagnastjori');
        return ($cookie->secure ? 1 : 0, $client->tx->res->headers->header('Strict-Transport-Security'));
    };
    is_deeply [$flag->({})], [0, undef], 'auto over HTTP: no Secure, no HSTS';
    {
        local $ENV{'MOJO_REVERSE_PROXY'} = 1;
        is_deeply [$flag->({}, 'X-Forwarded-Proto' => 'https')], [1, 'max-age=31536000'], 'auto over HTTPS (proxy): Secure and HSTS';
        is_deeply [$flag->({'hsts' => 0}, 'X-Forwarded-Proto' => 'https')], [1, undef],   'hsts: 0';
        is_deeply [($flag->({'secure_cookies' => 0}, 'X-Forwarded-Proto' => 'https'))[0]], [0], 'secure_cookies: 0 never';
    }
    is_deeply [($flag->({'secure_cookies' => 1}))[0]],            [1], 'secure_cookies: 1 always';
    is_deeply [($flag->({}, 'X-Forwarded-Proto' => 'https'))[0]], [0], 'X-Forwarded-Proto not trusted without proxy support';
};

subtest 'outdated hash is upgraded on login' => sub {
    my $weak = Gagnastjori::Service::Password->new('t_cost' => 1, 'm_cost' => '512k');
    my $id   = $app->users->add('dave', $weak->hash('dave-password-12'), 'is_admin' => 1);
    ok $app->passwords->needs_rehash($app->users->find($id)->{'password_hash'}), 'weak hash detected';
    login_ok(Test::Mojo->new($app), 'dave', 'dave-password-12')->status_is(200);
    my $hash = $app->users->find($id)->{'password_hash'};
    ok !$app->passwords->needs_rehash($hash),              'rehashed with current parameters';
    ok $app->passwords->verify($hash, 'dave-password-12'), 'new hash verifies';
};

done_testing;

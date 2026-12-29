# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use DBI;
use DBD::Pg; ## no critic (ProhibitUnusedImport) - loaded first: the login stub below must not be replaced by the XS load
use Mojo::Util qw(steady_time);
use Gagnastjori::Service::ConnMgr;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $test    = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}});
my $app     = $test->app;
my $connmgr = $app->connmgr;

my $alice = $app->users->add('alice', 'x', 'is_admin' => 1);
my $bob   = $app->users->add('bob',   'x');
my $srv   = $app->add_server({
        'name'           => 'local',
        'host'           => 'db.example.org',
        'port'           => 5433,
        'maintenance_db' => 'postgres',
        'ssl_mode'       => 'require',
    },
    {'username' => 'admin', 'password' => 's3cret'},
);
my ($admin_login) = @{$app->server_credentials->list($srv)};

sub throws ($code, $status, $error_re, $name) {
    my $ok    = eval { $code->(); 1 };
    my $error = $@;
    subtest $name => sub {
        ok !$ok, 'died';
        isa_ok $error, 'Gagnastjori::Exception';
        is $error->status, $status, "status $status" if ref $error;
        like $error->error, $error_re, 'error' if ref $error;
    };
    return $error;
}

subtest 'DSN' => sub {
    my $server = $connmgr->connection($alice, $srv);
    is $connmgr->dsn_for($server),
        q{dbi:Pg:host='db.example.org';port='5433';dbname='postgres';sslmode='require';} .
        q{application_name='Gagnastjori';connect_timeout='10';passfile='/nonexistent/gagnastjori-no-pgpass'}, 'quoted DSN';
    like $connmgr->dsn_for($server, 'other'), qr/dbname='other'/x, 'explicit database';

    my $evil = {%{$server}, 'host' => q{h' sslmode}};
    like $connmgr->dsn_for($evil, q{x';host}), qr/host='h\\'\ sslmode'.*dbname='x\\';host'/x,
        'quotes and backslashes escaped';
    like $connmgr->dsn_for({%{$server}, 'host' => 'a;b'}), qr/host='a;b'/x, 'semicolon stays inside quotes';

    # DBD::Pg rewrites "db=", "database=" and dbname="..." in the DSN: such values are refused
    throws(sub { $connmgr->dsn_for($server, 'shop db=other'); },               400, qr/Invalid/, 'db= in database name');
    throws(sub { $connmgr->dsn_for($server, 'dbname="x"'); },                  400, qr/Invalid/, 'dbname="..." in database name');
    throws(sub { $connmgr->dsn_for({%{$server}, 'host' => 'x database=y'}); }, 400, qr/Invalid/, 'database= in host');
    throws(sub { $connmgr->dsn_for($server, "\xFFdb=x"); }, 400, qr/Invalid/, 'db= after a byte DBD::Pg reads as a boundary');

    throws(
        sub { $connmgr->dsn_for({%{$server}, 'host' => '/run/postgresql'}); }, 400, qr/Invalid server profile/,
        'unix socket rejected',
    );
    throws(sub { $connmgr->dsn_for({%{$server}, 'host'     => ''}); },       400, qr/Invalid/, 'empty host');
    throws(sub { $connmgr->dsn_for({%{$server}, 'port'     => '5432;x'}); }, 400, qr/Invalid/, 'bad port');
    throws(sub { $connmgr->dsn_for({%{$server}, 'port'     => 0}); },        400, qr/Invalid/, 'port 0');
    throws(sub { $connmgr->dsn_for({%{$server}, 'ssl_mode' => 'maybe'}); },  400, qr/Invalid/, 'bad ssl_mode');
    throws(sub { $connmgr->dsn_for($server, "db\0x"); }, 400, qr/Invalid/, 'NUL rejected');

    my $relaxed = Gagnastjori::Service::ConnMgr->new('allow_unix_sockets' => 1, 'allow_pgpass' => 1);
    my $dsn     = $relaxed->dsn_for({%{$server}, 'host' => '/run/postgresql'});
    like $dsn,   qr{host='/run/postgresql'}x, 'unix socket allowed by option';
    unlike $dsn, qr/passfile/,                'pgpass allowed by option';
};

# DBD::Pg's connect rewrites the DSN before libpq sees it: check what it
# hands over (login stubbed, no server needed) is exactly what was built
subtest 'DBD::Pg passes the DSN to libpq unchanged' => sub {
    my $connection = $connmgr->connection($alice, $srv);
    my $seen;
    no warnings 'redefine';                                        ## no critic (ProhibitNoWarnings) - replaced for the test only
    local *DBD::Pg::db::_login = sub { $seen = $_[1]; return 0; }; ## no critic (ProtectPrivateVars, RequireExplicitInclusion)
    for my $dbname ('shop', 'my shop', q{it's}, 'a;b', 'db_x', 'dbname_y', 'x db', 'gs Neu "1"', q{x" host='evil'}) {
        my $dsn = $connmgr->dsn_for($connection, $dbname);
        undef $seen;
        DBI->connect($dsn, 'user', 'pw', {'RaiseError' => 0, 'PrintError' => 0});
        is $seen, $dsn =~ s{\Adbi:Pg:}{}rx, "database $dbname";
    }
};

subtest 'build_pg decrypts with the credential context' => sub {
    my $connection = $connmgr->connection($alice, $srv);
    my $postgres   = $connmgr->build_pg($connection);
    is $postgres->username,        'admin',  'username';
    is $postgres->password,        's3cret', 'password decrypted';
    is $postgres->max_connections, 2,        'idle handle limit';
    unlike $postgres->dsn, qr/s3cret|admin/x, 'credentials not in DSN';
    is $connmgr->resolve($alice, $srv)->{'password'}, 's3cret', 'resolve decrypts';

    throws(
        sub { $connmgr->build_pg({%{$connection}, 'credential_id' => 999}); }, 500, qr/cannot\ be\ decrypted/x,
        'ciphertext bound to its credential',
    );
};

subtest 'credential per user' => sub {
    throws(sub { $connmgr->connection($bob, $srv); }, 404, qr/Server not found/, 'not assigned');
    my $readonly = $app->server_credentials->add($srv, {'name' => 'readonly', 'username' => 'gs_ro'});
    $app->set_credential_password($readonly, 'ro-secret');
    my $group = $app->groups->add('Readers');
    $app->groups->add_member($group, $bob);
    $app->servers->assign($srv, $group, $readonly);
    my $resolved = $connmgr->resolve($bob, $srv);
    is $resolved->{'username'},                       'gs_ro',     'login of the assignment';
    is $resolved->{'password'},                       'ro-secret', 'its password';
    is $connmgr->resolve($alice, $srv)->{'username'}, 'admin',     'administrator: default credential';

    my $pool = $connmgr->pool('sess-b', $bob, $srv);
    is $pool->username, 'gs_ro', 'pool connects with it';
    $app->servers->assign($srv, $group, $admin_login->{'id'});
    isnt $connmgr->pool('sess-b', $bob, $srv),         $pool,   'changed assignment: new pool';
    is $connmgr->pool('sess-b', $bob, $srv)->username, 'admin', 'with the new login';

    $app->users->set_disabled($bob, 1);
    throws(sub { $connmgr->pool('sess-b', $bob, $srv); }, 404, qr/Server not found/, 'disabled user');
    $app->users->set_disabled($bob, 0);
    $app->servers->unassign($srv, $group);
    throws(sub { $connmgr->pool('sess-b', $bob, $srv); }, 404, qr/Server not found/, 'unassigned');

    my $empty = $app->servers->add({'name' => 'empty', 'host' => 'h'});
    throws(sub { $connmgr->pool('sess-b', $alice, $empty); }, 400, qr/No login/, 'profile without credential');
    is $connmgr->release_session('sess-b'), 2, 'cleanup';
};

subtest 'pools are per session' => sub {
    my $pool1 = $connmgr->pool('sess-1', $alice, $srv);
    is $connmgr->pool('sess-1', $alice, $srv),              $pool1, 'same session reuses pool';
    isnt $connmgr->pool('sess-2', $alice, $srv),            $pool1, 'other session gets own pool';
    isnt $connmgr->pool('sess-1', $alice, $srv, 'otherdb'), $pool1, 'other database gets own pool';
    like $connmgr->pool('sess-1', $alice, $srv, 'otherdb')->dsn, qr/dbname='otherdb'/x, 'database in DSN';
    is scalar @{$connmgr->stats}, 3, 'three pools';

    throws(sub { $connmgr->pool('sess-3', $bob,   $srv); }, 404, qr/Server not found/, 'server not assigned');
    throws(sub { $connmgr->pool('sess-1', $bob,   $srv); }, 404, qr/Server not found/, 'not assigned, existing pool of another user');
    throws(sub { $connmgr->pool('sess-1', $alice, 999); },  404, qr/Server not found/, 'unknown server');
    throws(sub { $connmgr->pool('',       $alice, $srv); }, 401, qr/No session/,       'no session');
};

subtest 'release and invalidate' => sub {
    my @closed;
    my $callback = $connmgr->on('close' => sub ($connmgr, $entry) { push @closed, $entry->{'dbname'}; });

    is $connmgr->release_session('sess-2'), 1, 'session released';
    is $connmgr->release_session('sess-2'), 0, 'idempotent';
    is scalar @{$connmgr->stats},           2, 'other pools kept';

    $connmgr->pool('sess-2', $alice, $srv);
    is $connmgr->invalidate_user($bob),   0, 'pools of another user kept';
    is $connmgr->invalidate_server(999),  0, 'other server';
    is $connmgr->invalidate_server($srv), 3, 'all pools of server closed';
    is_deeply $connmgr->stats, [],                                       'nothing left';
    is_deeply [sort @closed],  [qw(otherdb postgres postgres postgres)], 'close events';
    $connmgr->unsubscribe('close' => $callback);
};

subtest 'idle sweep and LRU eviction' => sub {
    my $now = steady_time();
    $connmgr->pool('sess-1', $alice, $srv);
    is $connmgr->sweep($now + 10),                         0, 'fresh pool kept';
    is $connmgr->sweep($now + $connmgr->idle_timeout + 1), 1, 'idle pool closed';
    is_deeply $connmgr->stats, [], 'empty';

    my $small =
        Gagnastjori::Service::ConnMgr->new('servers' => $app->servers, 'users' => $app->users, 'crypto' => $app->crypto, 'max_pools' => 2);
    $small->pool('s', $alice, $srv, 'a');
    $small->pool('s', $alice, $srv, 'b');
    $small->{'pools'}{'s'}{"$srv\0$admin_login->{'id'}\0a"}{'last_used'} -= 100; # make "a" the oldest
    $small->pool('s', $alice, $srv, 'c');
    is_deeply [sort map { $_->{'dbname'} } @{$small->stats}], ['b', 'c'], 'least recently used evicted';
};

subtest 'logout releases pools' => sub {
    my $id     = $app->users->add('carol', $app->passwords->hash('carol-password-1'), 'is_admin' => 1);
    my $added  = $app->add_server({'name' => 'x', 'host' => 'h'}, {'username' => 'u'});
    my $client = Test::Mojo->new($app);
    $app->routes->find('authenticated')->get(
        '/test/pool' => {'perm' => 'authenticated'} => sub ($c) {
            $c->connmgr->pool($c->session_id, $c->current_user->{'id'}, $added);
            $c->render('json' => {'pools' => scalar @{$c->connmgr->stats}});
        },
    );

    $client->post_ok('/api/login' => 'json' => {'username' => 'carol', 'password' => 'carol-password-1'})->status_is(200);
    my $csrf = $client->tx->res->json('/csrf_token');
    $client->get_ok('/api/test/pool')->json_is('/pools' => 1);
    $client->post_ok('/api/logout' => {'X-CSRF-Token' => $csrf})->status_is(204);
    is_deeply $connmgr->stats, [], 'pool released on logout';
};

done_testing;

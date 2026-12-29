# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use Mojo::Log;
use FindBin    qw($RealBin);
use Mojo::File qw(path tempdir);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(steady_time);

use Gagnastjori::Command::group;
use Gagnastjori::Service::Terminal;
use Gagnastjori::Service::Terminal::Process;

# psql terminal without a database: t/bin/fake-psql stands in for psql and
# shows its environment, passfile and terminal size.

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
local $SIG{'ALRM'}                   = sub { die "test timed out\n"; };
alarm 120;

my $FAKE_PSQL = "$RealBin/bin/fake-psql";

sub app ($terminal = {}, $app_db = ':temp:') {
    my $test = Test::Mojo->new(
        'Gagnastjori', {
            'app_db'   => $app_db,
            'argon2'   => {'t_cost' => 1, 'm_cost' => '1M'},
            'terminal' => $terminal,
        },
    );
    return $test;
}

sub login ($test, $username) {
    $test->app->users->add($username, $test->app->passwords->hash("$username-password-123"), 'is_admin' => 1);
    $test->post_ok('/api/login' => 'json' => {'username' => $username, 'password' => "$username-password-123"})->status_is(200);
    return $test->tx->res->json('/csrf_token');
}

sub add_server ($app, $name, %fields) {
    return $app->add_server({
            'name'           => $name,
            'host'           => 'db.example.org',
            'port'           => 5433,
            'maintenance_db' => 'postgres',
            'ssl_mode'       => 'require',
            %fields,
        },
        {'username' => 'admin', 'password' => 's3:cr\\et'},
    );
}

sub origin ($test) { return $test->ua->server->url->to_abs->path('')->to_string =~ s{/\z}{}xr; }

# Terminal output (binary messages) until $pattern matches; control
# messages are collected in @{$controls}.
sub read_until ($test, $pattern, $controls = []) {
    my $output = '';
    while (($output =~ s/\r//gxr) !~ $pattern) {
        $test->message_ok            or last;
        my $message = $test->message or last;
        if ($message->[0] eq 'binary') { $output .= $message->[1]; }
        else                           { push @{$controls}, decode_json($message->[1]); last if $controls->[-1]{'type'} ne 'started'; }
    }
    return $output =~ s/\r//gxr;
}

# WebSocket handshake that must be refused with $status.
sub refused ($test, @args) {
    my $name        = pop @args;
    my $status      = pop @args;
    my $transaction = $test->ua->start($test->ua->build_websocket_tx(@args));
    ok !$transaction->is_websocket, "$name: not upgraded";
    return is $transaction->res->code, $status, "$name: $status";
}

sub next_control ($test) {
    my $message;
    while ($test->message_ok && ($message = $test->message)) {
        return decode_json($message->[1]) if $message->[0] eq 'text';
    }
    return;
}

# Wait until a process has exited; returns its exit information.
sub wait_exit ($process) {
    my $info;
    $process->on('exit' => sub ($process, $exit) { $info = $exit; Mojo::IOLoop->stop; });
    my $timer = Mojo::IOLoop->timer(15 => sub ($loop) { $loop->stop; });
    Mojo::IOLoop->start if $process->is_running;
    Mojo::IOLoop->remove($timer);
    return $info // $process->exit_info;
}

subtest 'environment and command' => sub {
    my $test      = app({'enabled' => 1, 'psql' => $FAKE_PSQL, 'sandbox' => 'none'});
    my $terminals = $test->app->terminals;
    my $server    = {'host' => 'db.example.org', 'port' => 5433, 'username' => 'admin', 'ssl_mode' => 'require'};

    my ($argv, $env) = $terminals->command($server, 'sales', {'home' => '/tmp/x/home', 'passfile' => '/tmp/x/pgpass'});
    is_deeply $argv, [$FAKE_PSQL], 'psql without arguments: no password on the command line';
    is $env->{'PGHOST'},       'db.example.org', 'PGHOST';
    is $env->{'PGPORT'},       5433,             'PGPORT';
    is $env->{'PGUSER'},       'admin',          'PGUSER';
    is $env->{'PGDATABASE'},   'sales',          'PGDATABASE';
    is $env->{'PGSSLMODE'},    'require',        'PGSSLMODE';
    is $env->{'PGPASSFILE'},   '/tmp/x/pgpass',  'PGPASSFILE';
    is $env->{'PSQLRC'},       '/dev/null',      'no psqlrc';
    is $env->{'PSQL_HISTORY'}, '/dev/null',      'no history';
    is $env->{'HOME'},         '/tmp/x/home',    'private HOME';
    ok !exists $env->{'PGPASSWORD'},                       'no PGPASSWORD';
    ok !grep({ m/GAGNASTJORI|ANTHROPIC/x; } keys %{$env}), 'no application secrets';

    my (undef, $nopass) = $terminals->command($server, 'sales', {});
    like $nopass->{'PGPASSFILE'}, qr{\A/nonexistent/}x, 'no passfile: none of the app user';

    my $sandboxed = Gagnastjori::Service::Terminal->new(
        'connmgr' => $test->app->connmgr, 'psql' => $FAKE_PSQL, 'sandbox' => 'bwrap', 'bwrap' => 'sh',
    );
    ($argv, $env) = $sandboxed->command(
        $server, 'sales', {
            'home' => '/tmp/x/home', 'passfile' => '/tmp/x/pgpass', 'history' => '/data/h/user-1', 'psqlrc' => '/etc/rc',
        },
    );
    like $argv->[0], qr{/sh\z}x, 'bwrap first';
    is_deeply [@{$argv}[-2, -1]], ['--', $FAKE_PSQL], 'then psql';
    my $args = join ' ', @{$argv};
    like $args,   qr{--unshare-all\ --share-net}x,                          'own namespaces, network shared';
    like $args,   qr{--ro-bind\ /tmp/x/pgpass\ /run/gagnastjori/passfile}x, 'passfile read-only';
    like $args,   qr{--bind\ /data/h/user-1\ /run/gagnastjori/history}x,    'history writable';
    like $args,   qr{--ro-bind\ /etc/rc\ /run/gagnastjori/psqlrc}x,         'psqlrc read-only';
    like $args,   qr{--tmpfs\ /tmp}x,                                       'fresh /tmp';
    unlike $args, qr{--bind\ /\ }x,                                         'no root bind';
    is $env->{'PGPASSFILE'},   '/run/gagnastjori/passfile', 'paths inside the sandbox';
    is $env->{'PSQL_HISTORY'}, '/run/gagnastjori/history',  'history inside the sandbox';
    is $env->{'HOME'},         '/tmp',                      'HOME in the sandbox';
    is $env->{'PSQL_PAGER'},   q{},                         'no pager without a shell';
    my @shells = $sandboxed->shells;
    ok @shells, 'a shell to mask: ' . join ', ', @shells;
    like $args, qr{--ro-bind\ /dev/null\ \Q$shells[0]\E}x, '/bin/sh replaced by /dev/null';
    ok index($args, '--ro-bind /dev/null') > index($args, '--ro-bind /usr /usr'), 'mask after the system directories';

    for my $dir (grep { -l } qw(/bin /lib /lib64 /sbin)) {
        like $args, qr{--symlink\ \S+\ \Q$dir\E\b}x, "$dir recreated as a link";
    }
    is Gagnastjori::Service::Terminal->new->sandbox, 'bwrap', 'sandbox by default';

    my $missing = Gagnastjori::Service::Terminal->new('connmgr' => $test->app->connmgr, 'psql' => 'no-such-psql-program');
    ok !(eval { $missing->command($server, 'sales', {}); 1 } // 0), 'psql missing refused';
    is $@->status, 503,              'psql missing: 503';
    is $@->error,  'psql not found', 'error text';

    for my $bad ({'sandbox' => 'docker'}, {'idle_timeout' => 0}, {'max_sessions' => 'x'}) {
        my ($name) = keys %{$bad};
        ok !(eval { Gagnastjori::Service::Terminal->new(%{$bad})->validate; 1 } // 0), "invalid $name refused";
        like $@, qr/terminal\.\Q$name\E/x, "message names $name";
    }

    ok !(eval { Gagnastjori::Service::Terminal->new('enabled' => 1, 'bwrap' => 'no-such-bwrap')->validate; 1 } // 0),
        'enabled without bubblewrap refused';
    like $@, qr/needs\ bubblewrap/x, 'message';
    my $checked = eval { Gagnastjori::Service::Terminal->new('bwrap' => 'no-such-bwrap')->validate; 1 } // 0;
    ok $checked, 'switched off: no check';
    my @warnings;
    my $log = Mojo::Log->new('level' => 'warn');
    $log->on('message' => sub ($log, $level, @lines) { push @warnings, "@lines"; });
    my $accepted = eval { Gagnastjori::Service::Terminal->new('enabled' => 1, 'sandbox' => 'none', 'log' => $log)->validate; 1 } // 0;
    ok $accepted, 'sandbox: none accepted';
    like "@warnings", qr/without\ sandbox/x, 'sandbox: none is logged as a warning';
};

subtest 'switched off by default' => sub {
    my $test = app();
    my $csrf = login($test, 'alice');
    $test->get_ok('/api/me')->json_is('/terminal' => Mojo::JSON->false);
    my $server = add_server($test->app, 'local');
    refused($test, "/api/connections/$server/db/postgres/terminal" => {'Origin' => origin($test)}, 404, 'no terminal route');
};

my $test = app({'enabled' => 1, 'psql' => $FAKE_PSQL, 'max_sessions' => 2, 'sandbox' => 'none'});
my $app  = $test->app;

subtest 'handshake' => sub {
    my $path = '/api/connections/1/db/postgres/terminal';
    refused($test, $path => {'Origin' => origin($test)}, 401, 'login required');
};

my $csrf   = login($test, 'alice');
my $alice  = $app->users->find_by_username('alice')->{'id'};
my $server = add_server($app, 'local');
my $other  = add_server($app, 'other');
my $bob    = $app->users->add('bob', 'x', 'is_admin' => 1);

# alice: no administrator, the terminal through a group that uses only $server
$app->users->set_admin($alice, 0);
my $terminal_group = $app->groups->add('Terminal');
$app->groups->set_rule($terminal_group, 'terminal.use', 'allow');
$app->groups->add_member($terminal_group, $alice);
$app->servers->assign($server, $terminal_group, $app->server_credentials->default_of($server)->{'id'});
my $path = "/api/connections/$server/db/sales/terminal";

subtest 'handshake checks' => sub {
    $test->get_ok('/api/me')->json_is('/terminal' => Mojo::JSON->true);
    refused($test, $path => {'Origin' => 'https://evil.example'}, 403, 'foreign origin');
    refused($test, $path, 403, 'no origin');
    refused($test, "/api/connections/$other/db/sales/terminal" => {'Origin' => origin($test)}, 404, 'server not assigned');
    refused($test, '/api/connections/999/db/sales/terminal'    => {'Origin' => origin($test)}, 404, 'unknown server');
};

subtest 'start message' => sub {
    $test->websocket_ok($path => {'Origin' => origin($test)})
        ->send_ok({'text' => encode_json({'type' => 'start', 'cols' => 80, 'rows' => 24})});
    my $error = next_control($test);
    is $error->{'type'},   'error', 'error';
    is $error->{'status'}, 403,     'without CSRF token';
    $test->finished_ok(1008);

    $test->websocket_ok($path => {'Origin' => origin($test)})
        ->send_ok({'text' => encode_json({'type' => 'start', 'cols' => 80, 'rows' => 0, 'csrf_token' => $csrf})});
    is next_control($test)->{'status'}, 400, 'invalid size';
    $test->finished_ok(1008);

    $test->websocket_ok($path => {'Origin' => origin($test)})->send_ok({'text' => 'not json'});
    is next_control($test)->{'error'}, 'Invalid control message', 'not JSON';
    $test->finished_ok(1008);
};

subtest 'terminal session' => sub {
    $test->websocket_ok($path => {'Origin' => origin($test)})
        ->send_ok({'text' => encode_json({'type' => 'start', 'cols' => 100, 'rows' => 30, 'csrf_token' => $csrf})});
    is next_control($test)->{'type'}, 'started', 'started';

    my $output = read_until($test, qr/SIZE=\d+\ \d+\n/x);
    my ($conn) = $output =~ m/^CONN=(.*)$/mx;
    is $conn, 'db.example.org|5433|admin|sales|require|Gagnastjori psql', 'connection via PG* variables';
    like $output, qr/^SECRET=none$/mx,                                           'master key not inherited';
    like $output, qr/^PASSFILE=db\.example\.org:5433:\*:admin:s3\\:cr\\\\et$/mx, 'passfile, quoted';
    like $output, qr/^ARGS=0$/mx,                                                'no arguments';
    like $output, qr/^SIZE=30\ 100$/mx,                                          'terminal size';

    $test->send_ok({'binary' => "hello wörld\r"});
    like read_until($test, qr/ECHO=.*\n/x), qr/ECHO=hello\ w/x, 'input reaches the program';

    $test->send_ok({'text' => encode_json({'type' => 'resize', 'cols' => 120, 'rows' => 40})})
        ->send_ok({'text' => encode_json({'type' => 'ping'})})
        ->send_ok({'binary' => "size\r"});
    like read_until($test, qr/SIZE=.*\n/x), qr/SIZE=40\ 120/x, 'resized';

    $test->send_ok({'binary' => "passfile\r"});
    like read_until($test, qr/PASSFILE_NOW=.*\n/x), qr/PASSFILE_NOW=\|/x, 'passfile emptied after connecting';

    $test->send_ok({'binary' => "quit\r"});
    my $controls = [];
    read_until($test, qr/(?!)/x, $controls);
    is_deeply $controls->[-1], {'type' => 'exit', 'code' => 7, 'signal' => undef, 'reason' => 'exit'}, 'exit code';
    $test->finish_ok(1000);
    is $app->terminals->count, 0, 'no terminal left';
};

subtest 'closing the WebSocket ends psql' => sub {
    $test->websocket_ok($path => {'Origin' => origin($test)})
        ->send_ok({'text' => encode_json({'type' => 'start', 'cols' => 80, 'rows' => 24, 'csrf_token' => $csrf})});
    is next_control($test)->{'type'}, 'started', 'started';
    read_until($test, qr/SIZE=/x);
    my ($process) = values %{$app->terminals->{'terminals'}};
    $test->finish_ok;
    my $info = wait_exit($process);
    is $info->{'reason'},      'closed', 'ended with the WebSocket';
    is $app->terminals->count, 0,        'unregistered';
};

$app->sqlite->db->insert('login_sessions', {'session_id' => $_, 'user_id' => $alice, 'created_at' => time, 'seen_at' => time})
    for qw(session-a session-b);

sub open_direct (%args) {
    return $app->terminals->open_terminal(
        'session_id' => 'session-a', 'user_id' => $alice, 'server_id' => $server, 'dbname' => 'sales', %args,
    );
}

subtest 'limits and endings' => sub {
    my @running = (open_direct(), open_direct());
    ok !(eval { open_direct(); 1 } // 0), 'third terminal refused';
    is $@->status,                             429,              '429';
    is $app->terminals->close_server($other),  0,                'other server: none ended';
    is $app->terminals->close_server($server), 2,                'server changed: both ended';
    is wait_exit($_)->{'reason'},              'server_changed', 'reason server_changed' for @running;

    my $process = open_direct();
    my $dir     = $process->dir->to_string;
    ok -f "$dir/pgpass", 'passfile exists while psql runs';
    is((stat "$dir/pgpass")[2] & oct 777, oct 600, 'passfile mode 0600');
    is $app->terminals->sweep(steady_time + 10),   0,      'not idle yet';
    is $app->terminals->sweep(steady_time + 1801), 1,      'idle';
    is wait_exit($process)->{'reason'},            'idle', 'reason idle';
    undef $process;
    ok !-e $dir, 'temporary directory removed';

    $process = open_direct();
    $app->plugins->emit_hook('after_logout' => undef, 'session-a');
    is wait_exit($process)->{'reason'}, 'logout', 'logout ends terminals of the session';

    # Session ended by another process (command line): found by the sweeper
    my $kept = open_direct('session_id' => 'session-b');
    $process = open_direct();
    is $app->terminals->sweep_access, 0, 'both sessions open';
    $app->sqlite->db->delete('login_sessions', {'session_id' => 'session-a'});
    is $app->terminals->sweep_access,   1,        'one ended';
    is wait_exit($process)->{'reason'}, 'logout', 'its terminal ends';
    ok $kept->is_running, 'the other goes on';
    $app->terminals->close_user($alice);
    wait_exit($kept);
    ok !(eval { open_direct(); 1 } // 0), 'no new terminal in the ended session';
    is $@->status, 401, 'session ended: 401';
    $app->sqlite->db->insert('login_sessions', {'session_id' => 'session-a', 'user_id' => $alice, 'created_at' => time, 'seen_at' => time});

    $process = open_direct();
    $app->users->set_admin($alice, 1);
    $test->put_ok("/api/admin/servers/$server" => {'X-CSRF-Token' => $csrf} => 'json' => {'name' => 'renamed'})->status_is(200);
    $app->users->set_admin($alice, 0);
    is wait_exit($process)->{'reason'}, 'server_changed', 'profile change ends terminals';

    ok !(eval { open_direct('server_id' => $other); 1 } // 0), 'server not assigned: refused';
    is $@->status, 404, 'server not assigned: 404';
};

# Rights taken away by another process (command line) reach a running terminal
# with the sweeper (#11)
subtest 'rights taken away' => sub {
    $app->sqlite->db->insert('login_sessions', {'session_id' => 'session-c', 'user_id' => $bob, 'created_at' => time, 'seen_at' => time});
    my $default  = $app->server_credentials->default_of($server)->{'id'};
    my $readonly = $app->server_credentials->add($server, {'name' => 'readonly', 'username' => 'reader'});
    my $assign   = sub ($credential) { $app->servers->assign($server, $terminal_group, $credential); };
    my %changes  = (
        'permission removed' => [
            sub { $app->groups->remove_rule($terminal_group, 'terminal.use'); },
            sub { $app->groups->set_rule($terminal_group, 'terminal.use', 'allow'); },
        ],
        'permission denied on the server' => [
            sub { $app->groups->set_rule($terminal_group, 'terminal.use', 'deny', {'server_id' => $server}); },
            sub { $app->groups->remove_rule($terminal_group, 'terminal.use', {'server_id' => $server}); },
        ],
        'left the group' => [
            sub { $app->groups->remove_member($terminal_group, $alice); }, sub { $app->groups->add_member($terminal_group, $alice); },
        ],
        'server not assigned any more' => [sub { $app->servers->unassign($server, $terminal_group); }, sub { $assign->($default); }],
        'other login assigned'         => [sub { $assign->($readonly); },                              sub { $assign->($default); }],
        'other host'                   => [
            sub { $app->servers->update($server, {'host' => 'other.example.org'}); },
            sub { $app->servers->update($server, {'host' => 'db.example.org'}); },
        ],
    );
    my $admin = open_direct('session_id' => 'session-c', 'user_id' => $bob, 'server_id' => $other);
    for my $what (sort keys %changes) {
        my ($change, $undo) = @{$changes{$what}};
        my $process = open_direct();
        is $app->terminals->sweep_access, 0, "before: $what";
        $change->();
        is $app->terminals->sweep_access,   1,                "ended: $what";
        is wait_exit($process)->{'reason'}, 'server_changed', 'reason';
        $undo->();
    }

    # Taken away between the handshake and the start message
    $test->websocket_ok($path => {'Origin' => origin($test)});
    $changes{'permission removed'}[0]->();
    $test->send_ok({'text' => encode_json({'type' => 'start', 'cols' => 80, 'rows' => 24, 'csrf_token' => $csrf})});
    is next_control($test)->{'status'}, 403, 'not started without the permission';
    $test->finished_ok(1008);
    $changes{'permission removed'}[1]->();

    my $process = open_direct();
    $app->servers->update($server, {'name' => 'other name'});
    $app->groups->set_rule($terminal_group, 'data.read', 'allow');
    is $app->terminals->sweep_access, 0, 'other changes do not matter';
    $app->terminals->close_terminal($process);
    wait_exit($process);

    ok $admin->is_running, 'terminals of others go on';
    $app->users->set_admin($bob, 0);
    is $app->terminals->sweep_access, 1,                'no administrator any more';
    is wait_exit($admin)->{'reason'}, 'server_changed', 'reason';
    $app->users->set_admin($bob, 1);
};

# The whole way: the command changes the database, the timer finds it
subtest 'group command ends a running terminal' => sub {
    my $dir     = tempdir;
    my $app_db  = $dir->child('app.db')->to_string;
    my $web     = app({'enabled' => 1, 'psql' => $FAKE_PSQL, 'sandbox' => 'none', 'idle_timeout' => 30}, $app_db);
    my $token   = login($web, 'carol');
    my $carol   = $web->app->users->find_by_username('carol')->{'id'};
    my $profile = add_server($web->app, 'local');
    my $group   = $web->app->groups->add('Terminal');
    $web->app->users->set_admin($carol, 0);
    $web->app->groups->set_rule($group, 'terminal.use', 'allow');
    $web->app->groups->add_member($group, $carol);
    $web->app->servers->assign($profile, $group, $web->app->server_credentials->default_of($profile)->{'id'});

    $web->websocket_ok("/api/connections/$profile/db/sales/terminal" => {'Origin' => origin($web)})
        ->send_ok({'text' => encode_json({'type' => 'start', 'cols' => 80, 'rows' => 24, 'csrf_token' => $token})});
    is next_control($web)->{'type'}, 'started', 'started';

    my $cli     = app({}, $app_db);                                    # another process
    my $command = Gagnastjori::Command::group->new('app' => $cli->app);
    open(my $output, '>', \my $text) or die "Cannot capture output: $!\n";
    my $stdout = select $output;                                       ## no critic (ProhibitOneArgSelect) - the command prints to the selected handle
    $command->run('leave', 'Terminal', 'carol');
    select $stdout;                                                    ## no critic (ProhibitOneArgSelect)
    close $output;

    my $exit = next_control($web);
    is $exit->{'type'},   'exit',           'terminal ended';
    is $exit->{'reason'}, 'server_changed', 'reason';
    $web->finish_ok;
};

subtest 'process group' => sub {
    my $process = Gagnastjori::Service::Terminal::Process->new(
        'argv'       => ['/bin/sh', '-c', 'trap "" HUP; echo ready; sleep 30'],
        'env'        => {'PATH' => '/usr/bin:/bin'},
        'dir'        => '/',
        'kill_grace' => 0.5,
    );
    my $output = '';
    $process->on('output' => sub ($process, $bytes) { $output .= $bytes; Mojo::IOLoop->stop if $output =~ m/ready/x; });
    $process->start(80, 24);
    my $timer = Mojo::IOLoop->timer(10 => sub ($loop) { $loop->stop; });
    Mojo::IOLoop->start;
    Mojo::IOLoop->remove($timer);
    like $output, qr/ready/x, 'SIGHUP ignored';
    $process->stop('closed');
    my $info = wait_exit($process);
    is $info->{'signal'},      9, 'SIGKILL after the grace period when SIGHUP is ignored';
    is kill(0, $process->pid), 0, 'gone';

    $process = Gagnastjori::Service::Terminal::Process->new(
        'argv' => ['/bin/sh', '-c', 'sleep 30 & echo $! > job; exit 3'],
        'env'  => {'PATH' => '/usr/bin:/bin'},
        'dir'  => tempdir(),
    );
    $process->start(80, 24);
    $info = wait_exit($process);
    is $info->{'code'}, 3, 'exit code';
    my $job = path($process->dir, 'job')->slurp =~ s/\s+//gxr;
    ok $job, "background job $job";
    my $deadline = steady_time + 5;
    while (kill(0, $job) && steady_time < $deadline) {
        Mojo::IOLoop->timer(0.05 => sub ($loop) { $loop->stop; });
        Mojo::IOLoop->start;
    }
    is kill(0, $job), 0, 'background job ended with the terminal';
};

alarm 0;
done_testing;

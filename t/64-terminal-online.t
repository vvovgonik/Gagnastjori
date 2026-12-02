# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Pg;
use Mojo::URL;

use Gagnastjori::Service::Terminal;

# psql terminal against a real server: psql connects with the stored
# password (passfile, emptied once connected), runs queries, checks the
# shell escapes and ends with \q - without and, if bubblewrap works here,
# with the sandbox.

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
local $SIG{'ALRM'}                   = sub { die "test timed out\n"; };
alarm 180;

plan 'skip_all' => 'psql not found' unless Gagnastjori::Service::Terminal->new->program('psql');

my $url   = Mojo::URL->new($ENV{'TEST_ONLINE'});
my $admin = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $role  = "gagnastjori_term_$$";
$admin->db->query(qq{CREATE ROLE "$role" LOGIN PASSWORD 'term:test\\pass'});

sub origin ($test) { return $test->ua->server->url->to_abs->path('')->to_string =~ s{/\z}{}xr; }

sub read_until ($test, $pattern, $controls = []) {
    my $output = '';
    while (($output =~ s/\r//gxr) !~ $pattern) {
        $test->message_ok            or last;
        my $message = $test->message or last;
        if ($message->[0] eq 'binary') { $output .= $message->[1]; next; }
        push @{$controls}, decode_json($message->[1]);
        last if $controls->[-1]{'type'} ne 'started';
    }
    return $output =~ s/\r//gxr;
}

sub bwrap_works () {
    my $bwrap = Gagnastjori::Service::Terminal->new->program('bwrap') or return 0;
    return system(
        $bwrap,
        qw(--unshare-all --ro-bind /usr /usr --ro-bind-try /lib /lib --ro-bind-try /lib64 /lib64 --ro-bind-try /bin /bin /usr/bin/true),
    ) == 0;
}

for my $sandbox ('none', 'bwrap') {
    subtest "sandbox $sandbox" => sub {
        plan 'skip_all' => 'bubblewrap not usable here' if $sandbox eq 'bwrap' && !bwrap_works();

        my $test = Test::Mojo->new(
            'Gagnastjori', {
                'app_db'   => ':temp:',
                'argon2'   => {'t_cost'  => 1, 'm_cost'  => '1M'},
                'terminal' => {'enabled' => 1, 'sandbox' => $sandbox},
            },
        );
        $test->app->users->add('alice', $test->app->passwords->hash('alice-password-123'), 'is_admin' => 1);
        $test->post_ok('/api/login' => 'json' => {'username' => 'alice', 'password' => 'alice-password-123'})->status_is(200);
        my $csrf = $test->tx->res->json('/csrf_token');
        $test->post_ok(
            '/api/admin/servers' => {'X-CSRF-Token' => $csrf} => 'json' => {
                'name'           => 'term',
                'host'           => $url->host || 'localhost',
                'port'           => $url->port || 5432,
                'maintenance_db' => $url->path->parts->[0] // 'postgres',
                'username'       => $role,
                'password'       => 'term:test\\pass',
                'ssl_mode'       => 'prefer',
            },
        )->status_is(201);
        my $id = $test->tx->res->json('/id');

        $test->websocket_ok("/api/connections/$id/db/postgres/terminal" => {'Origin' => origin($test)})
            ->send_ok({'text' => encode_json({'type' => 'start', 'cols' => 120, 'rows' => 40, 'csrf_token' => $csrf})});
        my $controls = [];
        my $output   = read_until($test, qr/postgres=>\ \z/x, $controls);
        is $controls->[0]{'type'}, 'started', 'started';
        like $output, qr/psql\ \(\d+/x, 'psql banner';

        $test->send_ok({
                'binary' => "SELECT current_user || '/' || application_name AS who FROM pg_stat_activity WHERE pid = pg_backend_pid();\r",
            },
        );
        like read_until($test, qr/\(1\ row\).*=>\ \z/sx), qr/\Q$role\E\/Gagnastjori\ psql/x,
            'connected as the profile user, with application_name';

        # The passfile is empty once psql is connected
        $test->send_ok({'binary' => "CREATE TEMP TABLE pf (line text);\r"});
        read_until($test, qr/CREATE\ TABLE.*=>\ \z/sx);
        my ($process) = values %{$test->app->terminals->{'terminals'}};
        my $passfile = $sandbox eq 'bwrap' ? '/run/gagnastjori/passfile' : $process->dir->child('pgpass')->to_string;
        $test->send_ok({'binary' => "\\copy pf from '$passfile'\r"});
        like read_until($test, qr/(?:COPY\ \d+|error).*=>\ \z/sx), qr/COPY\ 0/x, 'passfile empty after connecting';

        # Shell escapes: only without sandbox
        $test->send_ok({'binary' => "\\! echo ESCAPE-\$((6*7))\r\\echo done-escape\r"});
        my $escape = read_until($test, qr/done-escape.*=>\ \z/sx);
        if ($sandbox eq 'bwrap') {
            unlike $escape, qr/ESCAPE-42/x, 'no shell in the sandbox';
            $test->send_ok({'binary' => "\\copy (SELECT 1) to program 'id'\r"});
            like read_until($test, qr/=>\ \z/x), qr/could\ not\ execute|Permission\ denied/x, 'no program for \\copy';
        } else {
            like $escape, qr/ESCAPE-42/x, 'sandbox none: shell commands run (explicit opt-in)';
        }

        $test->send_ok({'binary' => "\\echo :ENCODING\r"});
        like read_until($test, qr/=>\ \z/x), qr/UTF8/x, 'client encoding UTF8';

        $test->send_ok({'binary' => "\\q\r"});
        $controls = [];
        read_until($test, qr/(?!)/x, $controls);
        is $controls->[-1]{'type'}, 'exit', 'exit';
        is $controls->[-1]{'code'}, 0,      'exit code 0';
        $test->finish_ok(1000);
    };
}

$admin->db->query(qq{DROP ROLE "$role"});
alarm 0;
done_testing;

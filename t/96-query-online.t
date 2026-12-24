# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;
use Mojo::Promise;
use Mojo::URL;
use Mojo::Util qw(steady_time);

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url = Mojo::URL->new($ENV{'TEST_ONLINE'});

my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb = "gagnastjori_test_$$";
$admin->db->query(qq{CREATE DATABASE "$testdb"});

my %config = (
    'app_db'      => ':temp:',
    'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
    'connections' => {'allow_pgpass' => defined $url->password ? 0 : 1},
);

sub setup ($extra = {}) {
    my $test = Test::Mojo->new('Gagnastjori', {%config, %{$extra}});
    my $app  = $test->app;
    $app->users->add('alice', $app->passwords->hash('alice-password-123'), 'is_admin' => 1);
    $test->post_ok('/api/login' => 'json' => {'username' => 'alice', 'password' => 'alice-password-123'})->status_is(200);
    my $headers = {'X-CSRF-Token' => $test->tx->res->json('/csrf_token')};
    $test->post_ok(
        '/api/admin/servers' => $headers => 'json' => {
            'ssl_mode'       => 'prefer', # the test server may have no TLS
            'name'           => 'local',
            'host'           => $url->host || 'localhost',
            'port'           => $url->port || 5432,
            'maintenance_db' => $url->path->parts->[0] // 'postgres',
            'username'       => $url->username         // $ENV{'USER'},
            'password'       => $url->password,
        },
    )->status_is(201);
    return ($test, $headers, '/api/connections/' . $test->tx->res->json('/id') . "/db/$testdb");
}

my ($test, $headers, $base) = setup();
my $app = $test->app;
sub q_ok ($sql) { return $test->post_ok("$base/query" => $headers => 'json' => {'sql' => $sql}); }

FIXTURE: {
    q_ok('CREATE TABLE items (id int PRIMARY KEY, name text, ok boolean, price numeric(8,2), blob bytea, tags text[], doc jsonb)')
        ->status_is(200);
}

subtest 'select with types' => sub {
    q_ok(q{INSERT INTO items VALUES (1, 'eins', true, 1.50, '\xdeadbeef', '{a,b}', '{"k":1}'), (2, NULL, false, NULL, NULL, NULL, NULL)})
        ->status_is(200)
        ->json_is('/command'       => 'INSERT 0 2')
        ->json_is('/rows_affected' => 2)
        ->json_is('/columns'       => []);

    q_ok('SELECT * FROM items ORDER BY id')
        ->status_is(200)
        ->json_is('/columns/0'       => {'name' => 'id', 'type' => 'int4'})
        ->json_is('/columns/3/type'  => 'numeric')
        ->json_is('/row_count'       => 2)
        ->json_is('/truncated'       => 0)
        ->json_is('/rows/0/0'        => 1)
        ->json_is('/rows/0/1'        => 'eins')
        ->json_is('/rows/0/2'        => 1,            'boolean true')
        ->json_is('/rows/1/2'        => 0,            'boolean false')
        ->json_is('/rows/0/3'        => '1.50',       'numeric keeps precision as string')
        ->json_is('/rows/0/4'        => '\xdeadbeef', 'bytea as hex')
        ->json_is('/rows/0/5'        => ['a', 'b'],   'array')
        ->json_is('/rows/0/6'        => '{"k": 1}',   'jsonb as text')
        ->json_is('/rows/1/1'        => undef,        'NULL')
        ->json_is('/command'         => 'SELECT 2')
        ->json_is('/statement_count' => 1)
        ->json_has('/duration_ms');
    like $test->tx->res->json('/duration_ms'), qr/\A\d+(\.\d)?\z/x, 'duration in ms';
    is ref $test->tx->res->json('/rows/0/2'), 'JSON::PP::Boolean', 'real JSON boolean';
};

subtest 'operators that look like placeholders' => sub {
    q_ok(q{SELECT '{"a":1}'::jsonb ? 'a' AS has_a, (ARRAY[1,2,3])[2:3] AS slice, 'x'::text AS cast})
        ->status_is(200)
        ->json_is('/rows/0' => [1, [2, 3], 'x']);
};

subtest 'safety limit' => sub {
    q_ok('SELECT g FROM generate_series(1, 5000) g')
        ->status_is(200)
        ->json_is('/row_count'  => 1000)
        ->json_is('/truncated'  => 1)
        ->json_is('/command'    => 'SELECT 1000+')
        ->json_is('/rows/999/0' => 1000);
    q_ok('SELECT g FROM generate_series(1, 1000) g')->json_is('/row_count' => 1000)->json_is('/truncated' => 0);
    q_ok('VALUES (1), (2)')->json_is('/row_count' => 2);
    q_ok('WITH x AS (SELECT 1 AS a) SELECT * FROM x')->json_is('/rows' => [[1]]);
    q_ok('SELECT 1 AS a, 2 AS a')->status_is(200)->json_is('/columns/1/name' => 'a', 'duplicate names fine');
    q_ok('SELECT g FROM generate_series(1, 2000) g ORDER BY g DESC')->json_is('/rows/0/0' => 2000, 'order kept');
};

subtest 'non-query statements' => sub {
    q_ok('EXPLAIN SELECT * FROM items')->status_is(200)->json_like('/rows/0/0' => qr/Seq\ Scan|Index/x);
    q_ok('SHOW server_version_num')->status_is(200)->json_like('/rows/0/0' => qr/\A\d+\z/x);
    q_ok(q{INSERT INTO items (id, name) VALUES (3, 'drei') RETURNING id, name})
        ->status_is(200)
        ->json_is('/rows'    => [[3, 'drei']])
        ->json_is('/command' => 'INSERT 0 1');
    q_ok(q{WITH d AS (DELETE FROM items WHERE id = 3 RETURNING id) SELECT * FROM d})
        ->status_is(200)
        ->json_is('/rows' => [[3]], 'data-modifying CTE runs without cursor');
    q_ok(q{DO $$ BEGIN PERFORM 1; END $$})->status_is(200)->json_is('/command' => 'DO');
    q_ok('VACUUM items')->status_is(200, 'VACUUM (no transaction block)')->json_is('/command' => 'VACUUM');
};

subtest 'multiple statements' => sub {
    q_ok("CREATE TABLE multi (x int);\nINSERT INTO multi VALUES (1), (2);\nSELECT count(*) FROM multi;")
        ->status_is(200)
        ->json_is('/statement_count' => 3)
        ->json_is('/rows'            => [[2]]);
    q_ok("SELECT 1, 2, 3;\nSELECT 4;\nSELECT 5 AS a, 6 AS b")
        ->status_is(200, 'queries with different column counts')
        ->json_is('/rows' => [[5, 6]]);
};

subtest 'errors' => sub {
    my $sql = "SELECT 1;\n-- comment\nSELEC 2";
    q_ok($sql)
        ->status_is(422)
        ->json_is('/sqlstate'  => '42601')
        ->json_is('/statement' => 2)
        ->json_is('/position'  => index($sql, 'SELEC 2') + 1, 'position in script')
        ->json_has('/duration_ms');

    $sql = "SELECT 1;\n  SELECT * FROM nope_table";
    q_ok($sql)
        ->status_is(422)
        ->json_is('/sqlstate' => '42P01')
        ->json_like('/error' => qr/nope_table/)
        ->json_is('/position' => index($sql, 'nope_table') + 1, 'position corrected for cursor prefix');

    q_ok('SELECT 1/0')->status_is(422)->json_is('/sqlstate' => '22012')->json_hasnt('/statement');

    q_ok("INSERT INTO multi VALUES (10);\nSELECT 1/0;\nINSERT INTO multi VALUES (11);")->status_is(422)->json_is('/statement' => 2);
    q_ok('SELECT array_agg(x ORDER BY x) FROM multi')->json_is('/rows/0/0' => [1, 2, 10], 'stops at error, autocommit kept 10');

    q_ok('SELECT 1')->status_is(200, 'connection usable after error');
};

subtest 'transactions' => sub {
    q_ok("BEGIN;\nINSERT INTO multi VALUES (20);")->status_is(200)->json_like('/notices/0' => qr/rolled back/);
    q_ok('SELECT count(*) FROM multi WHERE x = 20')->json_is('/rows/0/0' => 0, 'open transaction rolled back');

    q_ok("BEGIN;\nINSERT INTO multi VALUES (21);\nSELECT count(*) FROM multi WHERE x = 21;\nCOMMIT;")
        ->status_is(200)
        ->json_is('/notices' => []);
    q_ok('SELECT count(*) FROM multi WHERE x = 21')->json_is('/rows/0/0' => 1, 'committed');

    q_ok("BEGIN;\nSELECT g FROM generate_series(1, 3000) g;")->status_is(200)->json_is(
        '/truncated' => 1,
        'cursor inside user transaction',
    );

    q_ok("BEGIN;\nINSERT INTO multi VALUES (22);\nSELECT 1/0;\nCOMMIT;")->status_is(422);
    q_ok('SELECT count(*) FROM multi WHERE x = 22')->json_is('/rows/0/0' => 0, 'failed transaction rolled back');
};

subtest 'validation' => sub {
    q_ok('')->status_is(422)->json_is('/error' => 'No SQL statement to execute');
    q_ok("-- nur Kommentar\n;")->status_is(422);
    $test->post_ok("$base/query" => $headers => 'json' => {'sql' => ['x']})->status_is(400);
    $test->post_ok("$base/query" => 'json' => {'sql' => 'SELECT 1'})->status_is(403, 'CSRF');
    Test::Mojo->new($app)->post_ok("$base/query" => 'json' => {'sql' => 'SELECT 1'})->status_is(401);
    $test->post_ok('/api/connections/9999/db/postgres/query' => $headers => 'json' => {'sql' => 'SELECT 1'})->status_is(404);
};

subtest 'history' => sub {
    $test->get_ok("$base/history?limit=3")->status_is(200);
    my $entries = $test->tx->res->json;
    is scalar @{$entries}, 3, 'limit';
    like $entries->[0]{'sql'}, qr/x\ =\ 22/x, 'newest first';
    ok defined $entries->[0]{'row_count'}, 'row count stored';
    like $entries->[1]{'sql'}, qr/BEGIN;\nINSERT\ INTO\ multi\ VALUES\ \(22\)/x, 'failed script stored';
    ok length $entries->[1]{'error'}, 'error stored';
    $test->get_ok('/api/connections/9999/db/x/history')->status_is(404);
};

subtest 'question to the AI assistant' => sub {
    $test->post_ok("$base/query" => $headers => 'json' => {'sql' => 'SELECT 7 AS ai', 'ai_prompt' => 'the number seven'})->status_is(200);
    $test->get_ok("$base/history?limit=1")
        ->status_is(200)
        ->json_is('/0/sql'       => 'SELECT 7 AS ai')
        ->json_is('/0/ai_prompt' => 'the number seven');
    $test->post_ok("$base/query" => $headers => 'json' => {'sql' => 'SELEC 9', 'ai_prompt' => 'nine'})->status_is(422);
    $test->get_ok("$base/history?limit=1")->json_is('/0/ai_prompt' => 'nine', 'stored with failed SQL')->json_like('/0/error' => qr/\S/x);
    $test->post_ok("$base/query" => $headers => 'json' => {'sql' => 'SELECT 8', 'ai_prompt' => '  '})->status_is(200);
    $test->get_ok("$base/history?limit=1")->json_is('/0/ai_prompt' => undef, 'blank prompt not stored');
    $test->post_ok("$base/query" => $headers => 'json' => {'sql' => 'SELECT 8'})->status_is(200);
    $test->get_ok("$base/history?limit=1")->json_is('/0/ai_prompt' => undef, 'ordinary entry');
    $test->post_ok("$base/query" => $headers => 'json' => {'sql' => 'SELECT 8', 'ai_prompt' => ['x']})
        ->status_is(422)
        ->json_is('/error' => 'Invalid ai_prompt');
    $test->post_ok("$base/query" => $headers => 'json' => {'sql' => 'SELECT 8', 'ai_prompt' => 'x' x 10_001})
        ->status_is(422)
        ->json_is('/error' => 'Invalid ai_prompt');
};

subtest 'passwords' => sub {
    my $role   = "gs_qpw_$$";
    my $secret = "Klartext-$$-geheim";

    # Record everything the app logs meanwhile (instead of printing it)
    my @log;
    my ($level, $printers) = ($app->log->level, $app->log->subscribers('message'));
    $app->log->unsubscribe('message')->level('trace')->on('message' => sub ($log, $level, @lines) { push @log, join q{ }, @lines; });

    q_ok(qq{CREATE ROLE $role; ALTER ROLE $role PASSWORD '$secret'})->status_is(200)->json_is(
        '/notices/0' =>
'The password was sent to PostgreSQL in plain text and may show up in its server log; the role dialog sends a SCRAM-SHA-256 hash instead',
    );
    like $admin->db->query('SELECT rolpassword FROM pg_authid WHERE rolname = $1', $role)->array->[0], qr/\ASCRAM-SHA-256\$/x,
        'password set';

    # Failing statement whose error quotes it (libpq LINE context without pg_error_field)
    q_ok(qq{ALTER ROLE $role PASSWORD '$secret' VALID UNTIL 'nonsense'})->status_is(422)->json_is('/sqlstate' => '22007');
    unlike $test->tx->res->body, qr/\Q$secret\E/x, 'error answer without the password';

    q_ok(qq{SELECT 'host=h password=$secret' AS conninfo})
        ->status_is(200)
        ->json_is('/rows/0/0' => "host=h password=$secret", 'results are not masked');

    # PASSWORD '***' copied from the history would set that password
    q_ok(qq{SELECT 1; ALTER ROLE $role PASSWORD '***'})->status_is(422)->json_is('/error' => 'Masked password')->json_is('/statement' => 2);
    q_ok(q{SELECT '***' AS password})->status_is(200, 'other statements may contain the mask');

    $test->get_ok("$base/history?limit=10")->status_is(200);
    my $history = $test->tx->res->body;
    like $history,           qr/ALTER\ ROLE\ $role\ PASSWORD\ '\*\*\*'/x, 'history masked';
    like $history,           qr/password=\*\*\*/x,                        'connection string masked';
    unlike $history,         qr/\Q$secret\E/x,                            'no password in the history';
    unlike join("\n", @log), qr/\Q$secret\E/x,                            'no password in the log';
    ok scalar @log, 'log recorded';

    $app->log->unsubscribe('message')->level($level);
    $app->log->on('message' => $_) for @{$printers};
    q_ok(qq{DROP ROLE $role})->status_is(200);
};

subtest 'statement timeout' => sub {
    my ($test2, $headers2, $base2) = setup({'query' => {'statement_timeout_ms' => 200}});
    $test2->post_ok("$base2/query" => $headers2 => 'json' => {'sql' => 'SELECT pg_sleep(2)'})
        ->status_is(422)
        ->json_is('/sqlstate' => '57014');
    $test2->post_ok("$base2/query" => $headers2 => 'json' => {'sql' => 'SHOW statement_timeout'})->json_is('/rows/0/0' => '200ms');
};

subtest 'long query does not block other requests' => sub {
    my $user_agent = $test->ua;
    my %done;
    my $started = steady_time;
    my $slow    = $user_agent->post_p("$base/query" => $headers => 'json' => {'sql' => 'SELECT pg_sleep(1.5)'})->then(sub ($transaction) {
        $done{'slow'} = steady_time - $started;
        is $transaction->res->code, 200, 'slow query ok';
    });
    my $fast = Mojo::Promise->timer(0.2)->then(sub {
        return Mojo::Promise->all(
            $user_agent->get_p('/api/health')->then(sub ($transaction) {
                $done{'health'} = steady_time - $started;
            }),
            $user_agent->post_p("$base/query" => $headers => 'json' => {'sql' => 'SELECT 1'})->then(sub ($transaction) {
                $done{'query'} = steady_time - $started;
                is $transaction->res->code, 200, 'parallel query ok';
            }),
        );
    });
    Mojo::Promise->all($slow, $fast)->wait;
    ok $done{'health'} < 1.0, sprintf('health answered after %.2fs while slow query runs', $done{'health'});
    ok $done{'query'} < 1.0,  sprintf('second query answered after %.2fs',                 $done{'query'});
    ok $done{'slow'} >= 1.5,  sprintf('slow query took %.2fs',                             $done{'slow'});
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});
$admin->db->query(qq{DROP ROLE IF EXISTS "gs_qpw_$$"});

done_testing;

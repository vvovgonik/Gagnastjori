# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::IOLoop;
use Mojo::Pg;
use Mojo::Promise;
use Mojo::Server::Daemon;
use Mojo::URL;
use Mojolicious;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
delete local $ENV{'GAGNASTJORI_ANTHROPIC_API_KEY'};
my $url = Mojo::URL->new($ENV{'TEST_ONLINE'});

# Stand-in for the Claude Messages API
my %mock = ('answer' => "```sql\nSELECT name FROM public.customer;\n```\nAll names.");
my $mock = Mojolicious->new;
$mock->log->level('fatal');
$mock->routes->post(
    '/v1/messages' => sub ($c) {
        $mock{'request'} = $c->req->json;
        my %answer = (
            'model'       => 'claude-opus-5-5',
            'stop_reason' => 'end_turn',
            'content'     => [{'type' => 'text', 'text' => $mock{'answer'}}],
            'usage'       => {'input_tokens' => 10, 'output_tokens' => 5},
        );
        return $c->render('json' => \%answer) if !$mock{'delay'};
        $c->render_later;
        return Mojo::IOLoop->timer($mock{'delay'} => sub { $c->render('json' => \%answer) if $c->tx; });
    },
);
my $daemon = Mojo::Server::Daemon->new('app' => $mock, 'listen' => ['http://127.0.0.1'], 'silent' => 1)->start;

my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb = "gagnastjori_test_$$";
$admin->db->query(qq{CREATE DATABASE "$testdb"});

my $test = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
        'connections' => {'allow_pgpass' => defined $url->password ? 0 : 1},
        'ai'          => {'api_url'      => 'http://127.0.0.1:' . $daemon->ports->[0] . '/v1/messages', 'timeout' => 5},
    },
);
my $app = $test->app;
$app->log->level('fatal');
$app->users->add('alice', $app->passwords->hash('alice-password-123'), 'is_admin' => 1);

# bob may use everything but the profiles of this test are not assigned to him
$app->groups->add_member($app->groups->find_by_name('DBA')->{'id'}, $app->users->add('bob', $app->passwords->hash('bob-password-123')));

sub login ($name) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => "$name-password-123"})->status_is(200);
    return ($client, {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')});
}

# Does $text contain the line $line?
sub has_line ($text, $line, $name) {
    return ok scalar(grep { $_ eq $line } split m/\n/x, $text), $name;
}

my ($alice, $alice_headers) = login('alice');
my ($bob,   $bob_headers)   = login('bob');

$alice->post_ok(
    '/api/admin/servers' => $alice_headers => 'json' => {
        'ssl_mode'       => 'prefer', # the test server may have no TLS
        'name'           => 'local',
        'host'           => $url->host || 'localhost',
        'port'           => $url->port || 5432,
        'maintenance_db' => $url->path->parts->[0] // 'postgres',
        'username'       => $url->username         // $ENV{'USER'},
        'password'       => $url->password,
    },
)->status_is(201);
my $db_url = '/api/connections/' . $alice->tx->res->json('/id') . "/db/$testdb";
$alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => <<~'SQL'})->status_is(200);
  CREATE TABLE customer (id int PRIMARY KEY, name text NOT NULL, email text UNIQUE, password_hash text, api_token text);
  COMMENT ON TABLE customer IS 'People who order';
  CREATE TABLE orders (id int PRIMARY KEY, customer_id int NOT NULL REFERENCES customer ON DELETE CASCADE, total numeric);
  CREATE VIEW big_orders AS SELECT * FROM orders WHERE total > 100;
  CREATE SCHEMA other;
  CREATE TABLE other.thing (id int PRIMARY KEY);
  INSERT INTO customer VALUES (1, 'Alice ' || repeat('x', 60), 'a@example.com', 'secret-hash', 'tok-1'), (2, 'Bob', NULL, NULL, NULL);
  SQL

my $ai_url = "$db_url/ai";

subtest 'consent and key' => sub {
    $alice->post_ok("$ai_url/sql" => $alice_headers => 'json' => {'question' => 'names'})
        ->status_is(409)
        ->json_is('/error' => 'Data notice not accepted');
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'consent' => \1})->status_is(200);
    $alice->post_ok("$ai_url/sql" => $alice_headers => 'json' => {'question' => 'names'})
        ->status_is(422)
        ->json_is('/error' => 'No API key for the Claude API');
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'api_key' => 'sk-test'})->status_is(200);
};

subtest 'SQL from a question' => sub {
    $alice->post_ok("$ai_url/sql" => $alice_headers => 'json' => {'question' => 'all customer names', 'schema' => 'public'})
        ->status_is(200)
        ->json_is('/sql' => 'SELECT name FROM public.customer;')
        ->json_like('/answer' => qr/All names/)
        ->json_is('/statements'        => 1)
        ->json_is('/modifying'         => 0)
        ->json_is('/truncated'         => 0)
        ->json_is('/provider'          => 'claude-api')
        ->json_is('/context/tables'    => 2)
        ->json_is('/context/views'     => 1)
        ->json_is('/context/truncated' => 0)
        ->json_has('/duration_ms');
    my $request = $mock{'request'};
    like $request->{'system'}[0]{'text'}, qr/SQL\ assistant\ of\ Gagnastjóri/x, 'system prompt';
    is_deeply $request->{'system'}[1]{'cache_control'}, {'type' => 'ephemeral'}, 'context is the cached prefix';
    my $context = $request->{'system'}[1]{'text'};
    like $context, qr/^PostgreSQL\ \d+\.\d+$/mx, 'server version';
    ok index($context, "\nTABLE public.customer(id integer PK, name text NOT NULL, email text UNIQUE,") >= 0, 'table with keys';
    like $context, qr/--\ People\ who\ order$/mx, 'comment';
    has_line $context, 'VIEW public.big_orders(id integer, customer_id integer, total numeric)', 'view';
    has_line $context, 'public.orders(customer_id) -> public.customer(id) ON DELETE CASCADE',    'foreign key';
    unlike $context,                           qr/other\.thing/x,                                  'only the schema';
    unlike $context,                           qr/Sample\ rows/x,                                  'no sample rows by default';
    like $request->{'messages'}[0]{'content'}, qr{<question>\nall\ customer\ names\n</question>}x, 'question';

    $alice->post_ok(
        "$ai_url/sql" => $alice_headers => 'json' => {
            'question' => 'only Bob', 'sql' => 'SELECT name FROM customer',
            'history'  => [{'question' => 'all names', 'sql' => 'SELECT name FROM customer'}],
        },
    )->status_is(200)->json_is('/context/tables' => 3, 'whole database without schema');
    like $mock{'request'}{'messages'}[0]{'content'}, qr{<previous>.*<sql>.*<question>\nonly\ Bob}xs, 'refinement';
    like $mock{'request'}{'system'}[1]{'text'},      qr/^TABLE\ other\.thing/mx,                     'all schemas';

    # Conversation as sent by the query tool panel: earlier turns with their SQL
    my @turns = (
        {'question' => 'customers', 'sql' => 'SELECT * FROM public.customer'},
        {'question' => 'which tables are there?'},
        {
            'question' => 'with their orders',
            'sql'      => 'SELECT c.name, o.id FROM public.customer c JOIN public.orders o ON o.customer_id = c.id',
        },
    );
    $alice->post_ok("$ai_url/sql" => $alice_headers => 'json' => {'question' => 'only Bob', 'schema' => 'public', 'history' => \@turns})
        ->status_is(200)
        ->json_is('/sql' => 'SELECT name FROM public.customer;');
    my $content  = $mock{'request'}{'messages'}[0]{'content'};
    my @previous = $content =~ m{<previous>\n(.*?)\n</previous>}gxs;
    is scalar @previous, 3,                                           'all earlier turns';
    is $previous[1],     "Question: which tables are there?\nNo SQL", 'turn without SQL';
    ok index($previous[2], 'SQL:' . "\n" . $turns[2]{'sql'}) >= 0, 'last SQL sent along';
    ok index($content, "</previous>\n\n<question>\nonly Bob\n</question>\n\nWrite the SQL query for the question, refining") >= 0,
        'refinement asked for';
    ok index($mock{'request'}{'system'}[1]{'text'}, "\nTABLE public.orders(") >= 0, 'schema context with the follow-up';

    $alice->post_ok("$ai_url/sql" => $alice_headers => 'json' => {'question' => 'orders', 'tables' => [['public', 'orders']]})
        ->status_is(200)
        ->json_is('/context/tables' => 1);
    my $chosen = $mock{'request'}{'system'}[1]{'text'};
    like $chosen,   qr/^TABLE\ public\.orders/mx,    'chosen table';
    unlike $chosen, qr/^TABLE\ public\.customer/mx,  'others left out';
    like $chosen,   qr/->\ public\.customer\(id\)/x, 'its foreign keys stay';

    local $mock{'answer'} = "```sql\nDELETE FROM orders;\nSELECT 1;\n```";
    $alice->post_ok("$ai_url/sql" => $alice_headers => 'json' => {'question' => 'clean up'})
        ->status_is(200)
        ->json_is('/statements' => 2)
        ->json_is('/modifying'  => 1);
    local $mock{'answer'} = 'There is no table for invoices.';
    $alice->post_ok("$ai_url/sql" => $alice_headers => 'json' => {'question' => 'invoices'})
        ->status_is(200)
        ->json_is('/sql'        => undef)
        ->json_is('/statements' => 0);
};

subtest 'sample rows' => sub {
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'sample_rows' => \1})->status_is(200);
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' =>
            {'sql' => 'SELECT * FROM customer c JOIN orders o ON o.customer_id = c.id', 'schema' => 'public'},)->status_is(200);
    my $context = $mock{'request'}{'system'}[1]{'text'};
    like $context,   qr/^public\.customer\ \(id,\ name\):$/mx, 'sensitive columns left out (secrets, e-mail)';
    like $context,   qr/\["1","Alice\ x{33}…"\]/x,             'values cut to 40 characters';
    unlike $context, qr/a\@example\.com/x,                     'no e-mail addresses';
    unlike $context, qr/secret-hash|tok-1/x,                   'no secrets';
    like $context,   qr/^public\.orders/mx,                    'empty tables have no samples';
    $alice->post_ok("$ai_url/relations" => $alice_headers => 'json' => {'schema' => 'public'})->status_is(200);
    unlike $mock{'request'}{'system'}[1]{'text'}, qr/Sample\ rows/x, 'not for relation suggestions';

    # Without data.read no rows reach the AI provider
    my $alice_id = $app->users->find_by_username('alice')->{'id'};
    my ($server) = $db_url =~ m{/connections/(\d+)/}x;
    my $group    = $app->groups->add('AI only');
    $app->groups->set_rule($group, $_, 'allow') for qw(ai.use ai.sample_rows tree.browse);
    $app->groups->add_member($group, $alice_id);
    $app->servers->assign($server, $group, $app->server_credentials->default_of($server)->{'id'});
    $app->users->set_admin($alice_id, 0);
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => 'SELECT * FROM customer', 'schema' => 'public'})
        ->status_is(200);
    unlike $mock{'request'}{'system'}[1]{'text'}, qr/^public\.customer\ \(/mx, 'no samples without data.read';
    $app->groups->set_rule($group, 'data.read', 'allow');
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => 'SELECT * FROM customer', 'schema' => 'public'})
        ->status_is(200);
    like $mock{'request'}{'system'}[1]{'text'}, qr/^public\.customer\ \(/mx, 'samples with data.read';
    $app->users->set_admin($alice_id, 1);
    $app->groups->remove($group);
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'sample_rows' => \0})->status_is(200);
};

subtest 'explain' => sub {
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' =>
            {'sql' => 'SELECT c.name, count(*) FROM Customer c JOIN "orders" o ON o.customer_id = c.id GROUP BY 1'},)
        ->status_is(200)
        ->json_is('/context/tables'  => 2)
        ->json_is('/context/views'   => 0)
        ->json_is('/context/matched' => 1)
        ->json_hasnt('/statement');
    my $context = $mock{'request'}{'system'}[1]{'text'};
    ok index($context, "\nTABLE public.customer(") >= 0, 'named table';
    ok index($context, "\nTABLE public.orders(") >= 0,   'quoted name';
    unlike $context, qr/^(?:TABLE\ other\.thing|VIEW\ public\.big_orders)/mx, 'others not described';
    has_line $context, 'Other tables and views of the database (not described above): other.thing, public.big_orders', 'but listed';
    has_line $context, 'public.orders(customer_id) -> public.customer(id) ON DELETE CASCADE',                          'foreign key';

    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => 'SELECT * FROM invoices'})
        ->status_is(200)
        ->json_is('/context/matched' => 0)
        ->json_is('/context/tables'  => 3, 'unknown table: everything described');
    unlike $mock{'request'}{'system'}[1]{'text'},    qr/Other\ tables/x,                     'no list of others';
    like $mock{'request'}{'messages'}[0]{'content'}, qr/is\ not\ there,\ say\ so\ clearly/x, 'asked to point out unknown names';

    # statement at the cursor
    my $script = "SELECT 1;\n\n-- the view\nSELECT * FROM big_orders;\nSELECT 3";
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => $script, 'cursor' => 25})
        ->status_is(200)
        ->json_is('/statement'     => {'offset' => 11, 'length' => 36, 'number' => 2, 'count' => 3})
        ->json_is('/context/views' => 1);
    my $content = $mock{'request'}{'messages'}[0]{'content'};
    ok index($content, "<sql>\n-- the view\nSELECT * FROM big_orders\n</sql>") >= 0, 'only that statement';
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => $script, 'cursor' => length $script})
        ->status_is(200)
        ->json_is('/statement/number' => 3);
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => $script, 'cursor' => 9})
        ->status_is(200)
        ->json_is('/statement/number' => 1, 'after the semicolon');

    # definition of an object
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' =>
            {'sql' => 'SELECT * FROM orders WHERE total > 100', 'source' => 'view', 'name' => 'public.big_orders', 'detail' => 'full'},)
        ->status_is(200);
    $content = $mock{'request'}{'messages'}[0]{'content'};
    has_line $content, 'The SQL is the defining query of the view <name> public.big_orders </name>.', 'source and name';
    like $content, qr/quoting\ short\ fragments/x, 'refers to parts of the SQL';
};

subtest 'tasks' => sub {
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => 'SELECT 1', 'detail' => 'full'})->status_is(200);
    like $mock{'request'}{'messages'}[0]{'content'}, qr/step\ by\ step/x, 'explain';
    $alice->post_ok("$ai_url/fix" => $alice_headers => 'json' =>
            {'sql' => 'SELEC 1', 'error' => {'message' => 'syntax error', 'sqlstate' => '42601', 'position' => 1}},)->status_is(200);
    like $mock{'request'}{'messages'}[0]{'content'}, qr/SQLSTATE:\ 42601/x, 'fix';
};

subtest 'fix an error' => sub {
    local $mock{'answer'} = "The keyword is misspelt.\n\n```sql\nSELECT name FROM customer\n```";
    my $script = "SELECT 1;\n\n-- names\nSELEC name FROM customer;\nSELECT 3";

    # position 21: "SELEC" in the script (1-based), statement 2 starts at offset 11
    $alice->post_ok(
        "$ai_url/fix" => $alice_headers => 'json' => {
            'sql'   => $script, 'statement' => 2,
            'error' => {'message' => 'syntax error at or near "SELEC"', 'sqlstate' => '42601', 'position' => 21, 'hint' => 'check it'},
        },
        )
        ->status_is(200)
        ->json_is('/suggestion'     => 1)
        ->json_is('/sql'            => 'SELECT name FROM customer')
        ->json_is('/statement'      => {'offset' => 11, 'length' => 33, 'number' => 2, 'count' => 3})
        ->json_is('/context/tables' => 1);
    my $content = $mock{'request'}{'messages'}[0]{'content'};
    ok index($content, "<sql>\n-- names\nSELEC name FROM customer\n</sql>") >= 0, 'only the failed statement';
    ok index($content, "Message: syntax error at or near \"SELEC\"\nSQLSTATE: 42601\nHint: check it\nPosition (character): 10\n") >= 0,
        'message, SQLSTATE, hint and the position within the statement';
    has_line $mock{'request'}{'system'}[1]{'text'},
        'Other tables and views of the database (not described above): other.thing, public.big_orders, public.orders',
        'context of the tables involved';

    $alice->post_ok(
        "$ai_url/fix" => $alice_headers => 'json' => {'sql' => $script, 'statement' => 3, 'error' => {'message' => 'x', 'position' => 5}},)
        ->status_is(200)
        ->json_is('/statement/number' => 3);
    unlike $mock{'request'}{'messages'}[0]{'content'}, qr/Position/x, 'position outside the statement dropped';

    $alice->post_ok("$ai_url/fix" => $alice_headers => 'json' =>
            {'sql' => 'SELECT * FROM customer', 'error' => {'message' => 'permission denied for table customer', 'sqlstate' => '42501'}},)
        ->status_is(200)
        ->json_is('/suggestion' => 0)
        ->json_is('/sql'        => undef, 'no SQL proposal for missing privileges')
        ->json_is('/statements' => 0)
        ->json_like('/answer' => qr/misspelt/x)
        ->json_hasnt('/statement');
    like $mock{'request'}{'messages'}[0]{'content'}, qr/Do\ not\ give\ any\ SQL/x, 'asked for no SQL';
    $alice->post_ok("$ai_url/relations" => $alice_headers => 'json' => {})->status_is(200);
    like $mock{'request'}{'messages'}[0]{'content'}, qr/FOREIGN\ KEY/x, 'relations';
};

subtest 'optimize' => sub {
    $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => <<~'SQL'})->status_is(200);
      CREATE INDEX orders_customer_idx ON orders (customer_id);
      INSERT INTO orders SELECT g, 1 + g % 2, g FROM generate_series(1, 50) g;
      ANALYZE orders;
      SQL
    local $mock{'answer'} = <<~'TEXT';
      - Seq Scan on orders: the filter on total has no index.

      ```sql
      SELECT id, total FROM orders WHERE total > 10 ORDER BY id
      ```

      ```sql
      -- the filter on total
      CREATE INDEX ON orders (total DESC NULLS LAST) WHERE total IS NOT NULL;
      -- case-insensitive search
      CREATE INDEX orders_lower_idx ON public.orders USING btree (lower(total::text)) INCLUDE (customer_id);
      CREATE INDEX ON orders (total text_pattern_ops);
      ```
      TEXT
    my $script = "SELECT 1;\nSELECT * FROM orders WHERE total > 10 ORDER BY id;";
    $alice->post_ok("$ai_url/optimize" => $alice_headers => 'json' => {'sql' => $script, 'cursor' => 15})
        ->status_is(200)
        ->json_is('/kind'                  => 'query')
        ->json_is('/plan_mode'             => 'explain')
        ->json_is('/plan/0/Plan/Node Type' => 'Sort')
        ->json_hasnt('/plan/0/Execution Time', 'not executed')
        ->json_is('/statement'             => {'offset' => 10, 'length' => 49, 'number' => 2, 'count' => 2})
        ->json_is('/sql'                   => 'SELECT id, total FROM orders WHERE total > 10 ORDER BY id')
        ->json_is('/statements'            => 1)
        ->json_is('/modifying'             => 0)
        ->json_is('/indexes/0/schema'      => 'public', 'schema of an unqualified table from the context')
        ->json_is('/indexes/0/table'       => 'orders')
        ->json_is('/indexes/0/key_lines'   => ['total DESC NULLS LAST'])
        ->json_is('/indexes/0/where'       => 'total IS NOT NULL')
        ->json_is('/indexes/0/reason'      => 'the filter on total')
        ->json_is('/indexes/0/dialog'      => 1)
        ->json_is('/indexes/1/name'        => 'orders_lower_idx')
        ->json_is('/indexes/1/method'      => 'btree')
        ->json_is('/indexes/1/key_lines'   => ['(lower(total::text))'])
        ->json_is('/indexes/1/include'     => ['customer_id'])
        ->json_is('/indexes/2/dialog'      => 0)
        ->json_is('/indexes/2/unsupported' => ['operator class']);
    my $request = $mock{'request'};
    is $request->{'output_config'}{'effort'}, 'medium', 'higher effort by default';
    my $content = $request->{'messages'}[0]{'content'};
    ok index($content, "<sql>\nSELECT * FROM orders WHERE total > 10 ORDER BY id\n</sql>") >= 0, 'the statement at the cursor';
    like $content, qr/<plan>\n\[\{"Plan":\{.*"Node\ Type":"Sort"/xs, 'plan as JSON';
    like $content, qr/without\ ANALYZE/x,                            'estimates only';
    like $content, qr/CREATE\ INDEX\ statements/x,                   'asks for index suggestions';
    my $context      = $request->{'system'}[1]{'text'};
    my ($statistics) = grep { index($_, 'public.orders: ') == 0 } split m/\n/x, $context;
    like $statistics, qr/\A\S+\ ~50\ rows,\ /x,                        'estimated rows';
    like $statistics, qr/\d+\ sequential\ scans,\ \d+\ index\ scans/x, 'scans';
    like $statistics, qr/last\ analyzed\ \d{4}-/x,                     'last analyzed';
    ok index($context, "\n  INDEX CREATE UNIQUE INDEX orders_pkey ON public.orders USING btree (id) -- ") >= 0, 'primary key index';
    like $context, qr/primary\ key$/mx, 'marked as primary key';
    ok index($context, "\n  INDEX CREATE INDEX orders_customer_idx ON public.orders USING btree (customer_id) -- ") >= 0,
        'index definition';
    ok index($context, "\n  Columns: id null_frac=0.00 n_distinct=-1.00") >= 0, 'column statistics';
    ok index($context, '; customer_id null_frac=0.00 n_distinct=2.00') >= 0,    'distinct values';

    # nothing is executed without ANALYZE, data changes are rolled back with it
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'optimize_effort' => 'high'})
        ->status_is(200)
        ->json_is('/optimize_effort' => 'high');
    my $rows = sub {
        my $postgres = Mojo::Pg->new($url->clone->path("/$testdb")->to_unsafe_string);
        $postgres->db->query('SELECT count(*) FROM orders')->array->[0];
    };
    $alice->post_ok(
        "$ai_url/optimize" => $alice_headers => 'json' => {'sql' => 'INSERT INTO orders SELECT g, 1, g FROM generate_series(100, 199) g'},)
        ->status_is(200)
        ->json_is('/kind'                  => 'dml')
        ->json_is('/plan/0/Plan/Node Type' => 'ModifyTable')
        ->json_hasnt('/plan/0/Plan/Actual Rows');
    is $rows->(),                                   50,     'EXPLAIN did not insert';
    is $mock{'request'}{'output_config'}{'effort'}, 'high', 'own effort for optimizing';
    like $mock{'request'}{'messages'}[0]{'content'}, qr/changes\ data/x, 'told that it changes data';
    $alice->post_ok(
        "$ai_url/optimize" => $alice_headers => 'json' => {'sql' => 'DELETE FROM orders WHERE id > 25', 'plan_mode' => 'analyze'},)
        ->status_is(200)
        ->json_is('/plan_mode' => 'analyze')
        ->json_has('/plan/0/Execution Time')
        ->json_is('/plan/0/Plan/Plans/0/Actual Rows' => 25);
    is $rows->(), 50, 'EXPLAIN ANALYZE rolled back';
    like $mock{'request'}{'messages'}[0]{'content'}, qr/actual\ times/x, 'actual numbers';
    $alice->post_ok("$ai_url/optimize" => $alice_headers => 'json' => {'sql' => 'SELECT * FROM orders', 'plan_mode' => 'none'})
        ->status_is(200)
        ->json_is('/plan' => undef);
    unlike $mock{'request'}{'messages'}[0]{'content'}, qr/<plan>/x, 'without plan';

    # a query that writes fails in the read-only transaction
    $alice->post_ok("$db_url/query" => $alice_headers => 'json' =>
            {'sql' => q{CREATE FUNCTION wipe() RETURNS int LANGUAGE sql AS 'DELETE FROM orders RETURNING 1'}},)->status_is(200);
    $alice->post_ok("$ai_url/optimize" => $alice_headers => 'json' => {'sql' => 'SELECT wipe()', 'plan_mode' => 'analyze'})
        ->status_is(422)
        ->json_is('/sqlstate' => '25006');
    is $rows->(), 50, 'nothing deleted';
    $alice->post_ok("$ai_url/optimize" => $alice_headers => 'json' => {'sql' => "SELECT *\n  FROM nothing_here"})
        ->status_is(422)
        ->json_is('/sqlstate' => '42P01')
        ->json_is('/position' => 17, 'position within the statement');
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => 'SELECT 1'})->status_is(200, 'connection usable afterwards');
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'optimize_effort' => undef})->status_is(200);
};

subtest 'relations' => sub {
    $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => <<~'SQL'})->status_is(200);
      CREATE TABLE invoice (id int PRIMARY KEY, order_id bigint, customer_email text, note text);
      INSERT INTO invoice VALUES (1, 1, 'a@example.com', 'x'), (2, 999, NULL, 'y'), (3, NULL, NULL, 'z');
      SQL
    local $mock{'answer'} = <<~'TEXT';
      Missing foreign keys:

      ```sql
      -- invoices belong to orders
      ALTER TABLE public.invoice ADD CONSTRAINT invoice_order_fk FOREIGN KEY (order_id) REFERENCES public.orders (id);
      -- by e-mail
      ALTER TABLE invoice ADD CONSTRAINT invoice_customer_fk FOREIGN KEY (customer_email) REFERENCES customer (email) ON DELETE SET NULL;
      -- there already
      ALTER TABLE public.orders ADD FOREIGN KEY (customer_id) REFERENCES public.customer (id);
      -- wrong type
      ALTER TABLE public.invoice ADD FOREIGN KEY (note) REFERENCES public.orders (id);
      -- no such column
      ALTER TABLE public.invoice ADD FOREIGN KEY (customer_id) REFERENCES public.customer;
      ```
      TEXT
    $alice->post_ok("$ai_url/relations" => $alice_headers => 'json' => {'schema' => 'public'})
        ->status_is(200)
        ->json_is('/relations/0/valid'           => 1)
        ->json_is('/relations/0/name'            => 'invoice_order_fk')
        ->json_is('/relations/0/reason'          => 'invoices belong to orders')
        ->json_is('/relations/0/violations'      => 1, 'order 999 does not exist; NULL is no violation')
        ->json_is('/relations/0/violations_more' => 0)
        ->json_is('/relations/1/valid'           => 1)
        ->json_is('/relations/1/schema'          => 'public')
        ->json_is('/relations/1/target_schema'   => 'public')
        ->json_is('/relations/1/on_delete'       => 'set_null')
        ->json_is('/relations/1/violations'      => 0)
        ->json_is('/relations/2/valid'           => 0)
        ->json_is('/relations/2/problem'         => 'exists')
        ->json_is('/relations/2/problem_detail'  => 'orders_customer_id_fkey')
        ->json_hasnt('/relations/2/violations')
        ->json_is('/relations/3/problem'        => 'type_mismatch')
        ->json_is('/relations/3/problem_detail' => 'note text → id integer')
        ->json_is('/relations/4/problem'        => 'column_not_found');
    my $content = $mock{'request'}{'messages'}[0]{'content'};
    like $content, qr/ADD\ CONSTRAINT\ name\ FOREIGN\ KEY/x, 'asked for ALTER TABLE ... FOREIGN KEY';
    like $mock{'request'}{'system'}[1]{'text'}, qr/^public\.orders\(customer_id\)\ ->\ public\.customer\(id\)/mx,
        'existing foreign keys in the context';
    like $mock{'request'}{'system'}[1]{'text'}, qr/^TABLE\ public\.invoice\(id\ integer\ PK,/mx, 'tables with keys';

    $alice->post_ok("$ai_url/relations" => $alice_headers => 'json' => {'tables' => [['public', 'invoice']], 'check_data' => \0})
        ->status_is(200)
        ->json_is('/relations/0/valid' => 1)
        ->json_hasnt('/relations/0/violations', 'data not checked');

    # Counting orphan rows reads the tables: not without data.read
    my $alice_id = $app->users->find_by_username('alice')->{'id'};
    my ($server) = $db_url =~ m{/connections/(\d+)/}x;
    my $group    = $app->groups->add('AI relations');
    $app->groups->set_rule($group, $_, 'allow') for qw(ai.use tree.browse);
    $app->groups->add_member($group, $alice_id);
    $app->servers->assign($server, $group, $app->server_credentials->default_of($server)->{'id'});
    $app->users->set_admin($alice_id, 0);
    $alice->post_ok("$ai_url/relations" => $alice_headers => 'json' => {'tables' => [['public', 'invoice']]})
        ->status_is(200)
        ->json_is('/relations/0/valid' => 1)
        ->json_hasnt('/relations/0/violations', 'no row count without data.read');
    $app->users->set_admin($alice_id, 1);
    $app->groups->remove($group);

    # applied together in one transaction through the constraint DDL
    my %order = (
        'schema'     => 'public', 'table' => 'invoice',    'name' => 'invoice_order_fk', 'type' => 'foreign_key', 'columns' => ['order_id'],
        'ref_schema' => 'public', 'ref_table' => 'orders', 'ref_columns' => ['id'],      'not_valid' => \1,
    );
    my %email = (
        'schema'     => 'public', 'table' => 'invoice', 'name' => 'invoice_customer_fk', 'type' => 'foreign_key',
        'columns'    => ['customer_email'],
        'ref_schema' => 'public', 'ref_table' => 'customer', 'ref_columns' => ['email'], 'on_delete' => 'set_null',
    );
    my %wrong = (%email, 'name' => 'invoice_note_fk', 'columns' => ['note'], 'ref_table' => 'orders', 'ref_columns' => ['id']);
    $alice->post_ok("$db_url/ddl/constraint" => $alice_headers => 'json' => {'values' => [\%order, \%email], 'preview' => \1})
        ->status_is(200)
        ->json_is('/executed' => 0)
        ->json_is('/sql/1' => 'ALTER TABLE "public"."invoice" ADD CONSTRAINT "invoice_customer_fk" FOREIGN KEY ("customer_email") ' .
            'REFERENCES "public"."customer" ("email") ON DELETE SET NULL',);
    $alice->post_ok("$db_url/ddl/constraint" => $alice_headers => 'json' => {'values' => [\%email, \%wrong]})
        ->status_is(422)
        ->json_is('/statement' => 2)
        ->json_is('/sqlstate'  => '42804');
    my $keys = sub {
        my $postgres = Mojo::Pg->new($url->clone->path("/$testdb")->to_unsafe_string);
        return $postgres->db->query(
            q{SELECT conname, convalidated FROM pg_constraint WHERE conrelid = 'invoice'::regclass AND contype = 'f' ORDER BY 1})
            ->arrays->to_array;
    };
    is_deeply $keys->(), [], 'nothing created when one statement fails';
    $alice->post_ok("$db_url/ddl/constraint" => $alice_headers => 'json' => {'values' => [\%order, \%email]})
        ->status_is(200)
        ->json_is('/executed' => 1);
    is_deeply $keys->(), [['invoice_customer_fk', 1], ['invoice_order_fk', 0]], 'both created, the one with violations NOT VALID';
    $alice->post_ok(
        "$db_url/ddl/constraint" => $alice_headers => 'json' => {'values' => [\%order, {%email, 'type' => 'bogus'}], 'preview' => \1},)
        ->status_is(422)
        ->json_has('/fields/1.type');
    $alice->post_ok("$db_url/ddl/constraint" => $alice_headers => 'json' => {'values' => []})->status_is(400);
    $alice->post_ok("$db_url/ddl/schema" => $alice_headers => 'json' => {'values' => [{'name' => 'a'}, {'name' => 'b'}], 'preview' => \1})
        ->status_is(200);
};

subtest 'invalid input' => sub {
    for my $case (
        ['sql',       {},                  'question'],
        ['sql',       {'question' => ' '}, 'question'],
        ['sql',       {'question' => 'x', 'history' => {}},                          'history'],
        ['sql',       {'question' => 'x', 'history' => [{}]},                        'history'],
        ['sql',       {'question' => 'x', 'history' => [({'question' => 'q'}) x 6]}, 'history'],
        ['sql',       {'question' => 'x', 'sql'     => ['x']},                       'sql'],
        ['sql',       {'question' => 'x', 'schema'  => "a\nb"},                      'schema'],
        ['sql',       {'question' => 'x', 'tables'  => []},                          'tables'],
        ['sql',       {'question' => 'x', 'tables'  => [['public']]},                'tables'],
        ['explain',   {}, 'sql'],
        ['explain',   {'sql' => 'SELECT 1',   'detail' => 'long'},    'detail'],
        ['explain',   {'sql' => 'SELECT 1',   'cursor' =>  9},        'cursor'],
        ['explain',   {'sql' => 'SELECT 1',   'cursor' => -1},        'cursor'],
        ['explain',   {'sql' => 'SELECT 1',   'cursor' => [0]},       'cursor'],
        ['explain',   {'sql' => '-- nothing', 'cursor' => 0},         'sql'],
        ['explain',   {'sql' => 'SELECT 1',   'source' => 'table'},   'source'],
        ['explain',   {'sql' => 'SELECT 1',   'name'   => "a\nb"},    'name'],
        ['explain',   {'sql' => 'SELECT 1',   'name'   => 'x' x 501}, 'name'],
        ['fix',       {'sql' => 'x'},                                                           'error'],
        ['fix',       {'sql' => 'x', 'error' => {'message' => 'm', 'hint' => []}},              'error'],
        ['fix',       {'sql' => 'x', 'error' => {'message' => 'm', 'position' => 'one'}},       'error'],
        ['fix',       {'sql' => 'SELECT 1', 'error' => {'message' => 'm'}, 'statement' => 2},   'statement'],
        ['fix',       {'sql' => 'SELECT 1', 'error' => {'message' => 'm'}, 'statement' => 'a'}, 'statement'],
        ['optimize',  {'sql' => 'SELECT 1', 'plan_mode' => 'full'},                             'plan_mode'],
        ['relations', {'check_data' => 'yes'},                                                  'check_data'],
        ['optimize',  {'sql' => 'SELECT 1; SELECT 2'},                                          'sql'],
        ['optimize',  {'sql' => 'CREATE TABLE x (a int)'},                                      'sql'],
        ['optimize',  {'sql' => '-- nothing'},                                                  'sql'],
        ['optimize',  {'sql' => 'SELECT 1', 'cursor' => 99},                                    'cursor'],
        )
    {
        $alice->post_ok("$ai_url/$case->[0]" => $alice_headers => 'json' => $case->[1])->status_is(422)->json_has("/fields/$case->[2]");
    }
    $alice->post_ok("$ai_url/sql"       => $alice_headers => 'json' => [])->status_is(400);
    $alice->post_ok("$ai_url/sql"       => $alice_headers => 'json' => {'question' => 'x' x (300 * 1024)})->status_is(413);
    $alice->post_ok("$ai_url/sql"       => $alice_headers => 'json' => {'question' => 'x' x 10_001})->status_is(422);
    $alice->post_ok("$ai_url/translate" => $alice_headers => 'json' => {'question' => 'x'})->status_is(404);
    $alice->post_ok("$ai_url/sql"       => 'json'         => {'question' => 'x'})->status_is(403, 'CSRF token needed');
    $bob->post_ok("$ai_url/sql" => $bob_headers => 'json' => {'question' => 'x'})->status_is(409, 'own consent needed');
    $bob->put_ok('/api/ai/settings' => $bob_headers => 'json' => {'consent' => \1, 'api_key' => 'sk-bob'})->status_is(200);
    $bob->post_ok("$ai_url/sql" => $bob_headers => 'json' => {'question' => 'x'})->status_is(404, 'connection of another user');
};

subtest 'one request at a time' => sub {
    local $mock{'delay'} = 1;
    my @status;
    my @requests = map { $alice->ua->post_p("$ai_url/explain" => $alice_headers => 'json' => {'sql' => 'SELECT 1'}) } 1, 2;
    Mojo::Promise->all(
        map {
            $_->then(sub ($transaction) {
                push @status, $transaction->res->code;
            })
        } @requests,
    )->wait;
    is_deeply [sort @status], [200, 429], 'second request refused';
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => 'SELECT 1'})->status_is(200, 'free again');
};

subtest 'client goes away' => sub {
    local $mock{'delay'} = 3;
    my $impatient = $alice->ua->request_timeout(0.5);
    my $aborted   = $impatient->post("$ai_url/explain" => $alice_headers => 'json' => {'sql' => 'SELECT 1'});
    $impatient->request_timeout(0);
    like $aborted->error->{'message'}, qr/timeout/ix, 'client gave up';
    local $mock{'delay'} = 0;
    Mojo::Promise->timer(0.3)->wait;
    $alice->post_ok("$ai_url/explain" => $alice_headers => 'json' => {'sql' => 'SELECT 1'})
        ->status_is(200, 'request at the provider aborted, slot free');
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

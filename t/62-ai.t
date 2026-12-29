# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use FindBin;
use Mojo::JSON;
use Mojo::IOLoop;
use Mojo::Server::Daemon;
use Mojolicious;

use Gagnastjori::Service::AI;
use Gagnastjori::Service::AI::Context    qw(format_context names_in);
use Gagnastjori::Service::AI::Plan       qw(statement_kind);
use Gagnastjori::Service::AI::Prompt     qw(system_prompt task_prompt extract_sql analyse_sql fixable_sqlstate);
use Gagnastjori::Service::AI::Relations  qw(validate_suggestions);
use Gagnastjori::Service::AI::Suggestion qw(sql_blocks optimize_suggestions parse_create_index relation_suggestions parse_foreign_key);
use Gagnastjori::Service::SQLScript      qw(split_statements);

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
delete local $ENV{'GAGNASTJORI_ANTHROPIC_API_KEY'};

# Stand-in for the Claude Messages API and Ollama: answers by the mode set
# in %mock, remembers the last request
my %mock = ('mode' => 'ok');
my $mock = Mojolicious->new;
$mock->log->level('fatal');
$mock->routes->post(
    '/v1/messages' => sub ($c) {
        $mock{'request'} = $c->req->json;
        $mock{'headers'} = {map { lc($_) => $c->req->headers->header($_) } @{$c->req->headers->names}};
        my $mode = $mock{'mode'};
        return $c->render(
            'status' => 401,
            'json'   => {'type' => 'error', 'error' => {'type' => 'authentication_error', 'message' => 'invalid x-api-key'}},
        ) if $mode eq 'auth';
        if ($mode eq 'rate') {
            $c->res->headers->header('retry-after' => 17);
            return $c->render(
                'status' => 429,
                'json'   => {'type' => 'error', 'error' => {'type' => 'rate_limit_error', 'message' => 'slow down'}},
            );
        }
        return $c->render(
            'status' => 529,
            'json'   => {'type' => 'error', 'error' => {'type' => 'overloaded_error', 'message' => 'Overloaded'}},
        ) if $mode eq 'overloaded';
        return $c->render(
            'status' => 400,
            'json'   => {'type' => 'error', 'error' => {'type' => 'invalid_request_error', 'message' => 'bad'}},
        ) if $mode eq 'bad';
        return $c->render(
            'status' => 413,
            'json'   => {'type' => 'error', 'error' => {'type' => 'request_too_large', 'message' => 'too large'}},
        ) if $mode eq 'large';
        return $c->render('text' => 'oops') if $mode eq 'garbage';
        if ($mode eq 'slow') {
            $c->inactivity_timeout(10);
            $c->render_later;
            return Mojo::IOLoop->timer(3 => sub { $c->render('json' => {}) if $c->tx; });
        }
        my %answer = (
            'model'       => $c->req->json->{'model'},
            'stop_reason' => 'end_turn',
            'content'     => [{'type' => 'thinking', 'thinking' => q{}}, {'type' => 'text', 'text' => "Here:\n```sql\nSELECT 1;\n```"}],
            'usage'       => {'input_tokens' => 100, 'output_tokens' => 20, 'cache_read_input_tokens' => 80},
        );
        if ($mode eq 'refusal') {
            $answer{'stop_reason'}  = 'refusal';
            $answer{'stop_details'} = {'type' => 'refusal', 'category' => 'cyber', 'explanation' => 'no'};
        }
        $answer{'stop_reason'} = 'max_tokens' if $mode eq 'max_tokens';
        return $c->render('json' => \%answer);
    },
);
$mock->routes->get('/api/tags' => sub ($c) { $c->render('json' => {'models' => [{'name' => 'qwen2.5-coder:7b'}, {'name' => 'llama3'}]}); });
$mock->routes->post(
    '/api/chat' => sub ($c) {
        $mock{'request'} = $c->req->json;
        return $c->render('status' => 404, 'json' => {'error' => 'model not found'}) if $c->req->json->{'model'} eq 'missing';
        return $c->render(
            'json' => {
                'model'       => $c->req->json->{'model'}, 'message' => {'role' => 'assistant', 'content' => '```sql\nSELECT 2\n```'},
                'done_reason' => 'stop', 'prompt_eval_count' => 5, 'eval_count' => 2,
            },
        );
    },
);
my $daemon = Mojo::Server::Daemon->new('app' => $mock, 'listen' => ['http://127.0.0.1'], 'silent' => 1)->start;
my $base   = 'http://127.0.0.1:' . $daemon->ports->[0];

my %AI_OPTIONS = (
    'api_url'     => "$base/v1/messages",
    'timeout'     => 2,
    'claude_code' => 1,
    'claude_path' => "$FindBin::Bin/bin/fake-claude",
    'ollama_url'  => $base,
);
my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}, 'ai' => {%AI_OPTIONS}});
my $app  = $test->app;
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

subtest 'prompts and answers' => sub {
    like system_prompt('de'),  qr/in\ German\./x,                      'answer language from the UI language';
    like system_prompt('xx'),  qr/in\ English\./x,                     'English otherwise';
    like system_prompt(undef), qr/exactly\ one\ fenced\ code\ block/x, 'one SQL block';

    my $prompt = task_prompt('sql', {'question' => 'all </question> customers', 'history' => [{'question' => 'q1', 'sql' => 'SELECT 1'}]});
    like $prompt, qr{<previous>\nQuestion:\ q1\nSQL:\nSELECT\ 1\n</previous>}x, 'history';
    like $prompt, qr{<question>\nall\ <\\/question>\ customers\n</question>}x,  'closing tag in user text is neutralised';
    like $prompt, qr/refining\ the\ previous\ query/x,                          'refinement';
    unlike task_prompt('sql', {'question' => 'x'}),                         qr/refining/x,          'first question';
    like task_prompt('explain', {'sql' => 'SELECT 1', 'detail' => 'full'}), qr/step\ by\ step/x,    'explain in detail';
    like task_prompt('explain', {'sql' => 'SELECT 1'}),                     qr/a\ few\ sentences/x, 'short explanation';
    my $fix = task_prompt(
        'fix', {
            'sql'   => 'SELEC 1',
            'error' => {'message' => 'syntax error', 'sqlstate' => '42601', 'position' => 1, 'hint' => 'h', 'detail' => 'd'},
        },
    );
    ok index($fix, "<error>\nMessage: syntax error\nSQLSTATE: 42601\nDetail: d\nHint: h\nPosition (character): 1\n</error>") >= 0,
        'error section';
    like $fix, qr/give\ the\ corrected\ statement,\ complete/x, 'asks for the corrected statement';
    my $no_fix = task_prompt('fix', {'sql' => 'SELECT 1', 'error' => {'message' => 'permission denied'}, 'suggest' => 0});
    like $no_fix,   qr/Do\ not\ give\ any\ SQL/x, 'no SQL for errors outside the SQL text';
    unlike $no_fix, qr/corrected/x,               'no correction asked for';
    is_deeply [map { fixable_sqlstate($_) }
            (undef, 'x', '42601', '42P01', '23505', '42501', '3D000', '28P01', '08006', '53100', '57014', 'XX000')],
        [1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0], 'fixable SQLSTATEs';
    my $optimize = task_prompt('optimize', {'sql' => 'SELECT 1', 'plan' => '[{"Plan": {}}]', 'plan_mode' => 'analyze', 'kind' => 'dml'});
    like $optimize, qr{<plan>\n\[\{"Plan":\ \{\}\}\]\n</plan>}x,     'plan';
    like $optimize, qr/actual\ times/x,                              'with ANALYZE';
    like $optimize, qr/changes\ data/x,                              'data change';
    like $optimize, qr/using\ the\ execution\ plan/x,                'asked to use the plan';
    like $optimize, qr/CREATE\ INDEX\ statements.*\(--\ reason\)/xs, 'index suggestions with reasons';
    like task_prompt('optimize', {'sql' => 'SELECT 1', 'plan' => '[]', 'plan_mode' => 'explain'}), qr/without\ ANALYZE/x, 'estimates only';
    unlike task_prompt('optimize', {'sql' => 'SELECT 1'}), qr/<plan>|changes\ data/x, 'without plan';
    like task_prompt('relations', {}),                     qr/FOREIGN\ KEY/x,         'relations';
    like task_prompt('relations', {}),                     qr/schema-qualified/x,     'qualified names asked for';
    my $known = eval { task_prompt('nope', {}); 1 };
    ok !$known, 'unknown task';

    is extract_sql("a\n```sql\n  SELECT 1;\n```\nb\n```sql\nSELECT 2\n```"), 'SELECT 1;', 'first sql block';
    is extract_sql("```SQL \r\nSELECT 3\r\n```"),                            'SELECT 3',  'upper case, CRLF';
    is extract_sql("```\nSELECT 4\n```"),                                    'SELECT 4',  'unnamed block';
    is extract_sql("```python\nprint(1)\n```"),                              undef,       'other language';
    is extract_sql("```sql\n \n```"),                                        undef,       'empty block';
    is extract_sql('no code'),                                               undef,       'no block';
    is extract_sql(undef),                                                   undef,       'no text';
    is_deeply analyse_sql('SELECT 1; WITH x AS (SELECT 1) SELECT * FROM x'), {'statements' => 2, 'modifying' => 0}, 'queries';
    is_deeply analyse_sql('SELECT 1; DELETE FROM t'),                        {'statements' => 2, 'modifying' => 1}, 'modifying';
    is_deeply analyse_sql(undef),                                            {'statements' => 0, 'modifying' => 0}, 'no SQL';
};

subtest 'statement kinds' => sub {
    my %kinds = (
        'SELECT 1'                                              => 'query',
        '(SELECT 1) UNION (SELECT 2)'                           => 'query',
        'WITH x AS (SELECT 1) SELECT * FROM x'                  => 'query',
        'SELECT * FROM t FOR UPDATE'                            => 'query',
        'VALUES (1)'                                            => 'query',
        'INSERT INTO t VALUES (1)'                              => 'dml',
        'UPDATE t SET a = 1'                                    => 'dml',
        'DELETE FROM t'                                         => 'dml',
        'MERGE INTO t USING s ON true DO NOTHING'               => 'dml',
        'WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d' => 'dml',
        'SELECT 1 INTO new_table'                               => 'dml',
        'CREATE TABLE t (a int)'                                => undef,
        'EXPLAIN SELECT 1'                                      => undef,
        'COMMIT'                                                => undef,
    );
    is scalar statement_kind((split_statements($_))[0]), $kinds{$_}, $_ for sort keys %kinds;
};

subtest 'index suggestions' => sub {
    is_deeply [sql_blocks("a\n```sql\nSELECT 1\n```\nb\n```\nCREATE INDEX ON t (a)\n```\n```python\nx\n```")],
        ['SELECT 1', 'CREATE INDEX ON t (a)'], 'sql and unnamed blocks';

    my $index = parse_create_index(<<~'SQL');
      -- speeds up the filter
      -- by date
      CREATE INDEX CONCURRENTLY IF NOT EXISTS orders_cust_idx ON public.orders USING btree
        (customer_id, created_at DESC NULLS LAST, (lower(email)), upper("Name"))
        INCLUDE (total, "Other") TABLESPACE fast WHERE deleted_at IS NULL AND note <> 'a;b';
      SQL
    is $index->{'reason'}, 'speeds up the filter by date', 'comment lines in front are the reason';
    like $index->{'sql'}, qr/\ACREATE\ INDEX\ CONCURRENTLY.*'a;b'\z/xs, 'statement without comments and semicolon';
    is_deeply [@{$index}{qw(name schema table method tablespace where)}],
        ['orders_cust_idx', 'public', 'orders', 'btree', 'fast', q{deleted_at IS NULL AND note <> 'a;b'}], 'fields';
    is_deeply [grep { $index->{$_} } qw(unique concurrently if_not_exists dialog)], [qw(concurrently if_not_exists dialog)], 'flags';
    is_deeply $index->{'keys'}, [
        {'column'     => 'customer_id'},  {'column'     => 'created_at', 'order' => 'desc', 'nulls' => 'last'},
        {'expression' => 'lower(email)'}, {'expression' => 'upper("Name")'},
        ],
        'keys';
    is_deeply $index->{'key_lines'}, ['customer_id', 'created_at DESC NULLS LAST', '(lower(email))', '(upper("Name"))'],
        'keys as lines of the dialog';
    is_deeply $index->{'include'}, ['total', 'Other'], 'INCLUDE';

    $index = parse_create_index('create unique index on "My Schema"."Order" ("Col""x", "Mixed Case" asc)');
    ok $index->{'unique'}, 'unique, lower case keywords';
    is $index->{'name'}, undef, 'without name';
    is_deeply [@{$index}{qw(schema table)}], ['My Schema', 'Order'],            'quoted names';
    is_deeply $index->{'key_lines'},         ['"Col""x"',  '"Mixed Case" ASC'], 'quoted columns stay quoted';
    is $index->{'table'},                                           'Order',  'case kept when quoted';
    is parse_create_index('CREATE INDEX ON Orders (a)')->{'table'}, 'orders', 'folded when not quoted';

    $index =
        parse_create_index('CREATE INDEX ON ONLY t (a text_pattern_ops, b COLLATE "C" DESC) NULLS NOT DISTINCT WITH (fillfactor = 70)');
    ok !$index->{'dialog'}, 'not for the dialog';
    is_deeply $index->{'unsupported'}, ['ONLY', 'operator class', 'COLLATE', 'NULLS NOT DISTINCT', 'WITH (...)'], 'what it cannot express';
    is_deeply $index->{'key_lines'}, ['a text_pattern_ops', 'b COLLATE "C" DESC'], 'keys kept for copying';

    is scalar parse_create_index($_), undef, "not parsed: $_"
        for 'CREATE TABLE t (a int)', 'CREATE INDEX i ON t', 'CREATE INDEX ON t ()', 'CREATE INDEX ON t (a) WHERE',
        'CREATE INDEX ON t (a) STRANGE', 'CREATE INDEX ON t (a';

    my $found = optimize_suggestions(<<~'TEXT');
      Problems.

      ```sql
      -- improved
      SELECT a FROM t WHERE b = 1;
      SELECT 'second alternative';
      ```

      ```sql
      -- the filter on b
      CREATE INDEX ON t (b);
      CREATE INDEX ON t USING gist (a, b
      ```
      TEXT
    is $found->{'sql'},                  "-- improved\nSELECT a FROM t WHERE b = 1", 'first statement that is not an index';
    is scalar @{$found->{'indexes'}},    2,                                          'two index suggestions';
    is $found->{'indexes'}[0]{'reason'}, 'the filter on b',                          'reason';
    is_deeply $found->{'indexes'}[1], {'sql' => 'CREATE INDEX ON t USING gist (a, b', 'dialog' => !!0, 'unsupported' => ['syntax']},
        'not understood: copy only';
    is_deeply optimize_suggestions('All fine.'), {'sql' => undef, 'indexes' => []}, 'nothing to suggest';
};

subtest 'foreign key suggestions' => sub {
    my $key = parse_foreign_key(<<~'SQL');
      -- every order belongs to a customer
      ALTER TABLE ONLY public.orders ADD CONSTRAINT orders_customer_fk FOREIGN KEY (customer_id)
        REFERENCES "Sales"."Customers" (id) ON DELETE SET NULL ON UPDATE NO ACTION NOT VALID DEFERRABLE INITIALLY DEFERRED;
      SQL
    is $key->{'reason'}, 'every order belongs to a customer', 'reason';
    is_deeply [@{$key}{qw(name schema table target_schema target_table on_delete on_update)}],
        ['orders_customer_fk', 'public', 'orders', 'Sales', 'Customers', 'set_null', 'no_action'], 'fields';
    is_deeply [$key->{'columns'}, $key->{'target_columns'}],                     [['customer_id'], ['id']],                     'columns';
    is_deeply [grep { $key->{$_} } qw(not_valid deferrable initially_deferred)], [qw(not_valid deferrable initially_deferred)], 'flags';

    $key = parse_foreign_key('alter table items add foreign key (order_id, "Line") references orders');
    is_deeply [@{$key}{qw(schema table target_schema target_table)}], [undef, 'items', undef, 'orders'], 'unqualified';
    is_deeply [$key->{'columns'}, $key->{'target_columns'}], [['order_id', 'Line'], []], 'target columns left out';
    is $key->{'name'}, undef, 'without name';
    is scalar parse_foreign_key($_), undef, "not parsed: $_"
        for 'ALTER TABLE t ADD COLUMN c int', 'ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES',
        'ALTER TABLE t ADD FOREIGN KEY () REFERENCES u', 'ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES u (b) ON DELETE EXPLODE';

    my $found =
        relation_suggestions("No.\n```sql\n-- r\nALTER TABLE a ADD FOREIGN KEY (b) REFERENCES c (d);\nALTER TABLE a ADD COLUMN x int;\n" .
            "ALTER TABLE a ADD FOREIGN KEY (b) REFERENCES;\nSELECT 1;\n```");
    is scalar @{$found}, 3, 'ALTER TABLE statements only';
    is_deeply [map { $_->{'problem'} } @{$found}], [undef, 'not_foreign_key', 'syntax'], 'problems of the parser';

    my %integer = ('type' => 'integer', 'type_oid' => 23, 'category' => 'N');
    my %bigint  = ('type' => 'bigint',  'type_oid' => 20, 'category' => 'N');
    my %text    = ('type' => 'text',    'type_oid' => 25, 'category' => 'S');
    my @catalog = ({
            'oid'         => 1, 'schema' => 'public', 'name' => 'customers',
            'columns'     => [{'name'    => 'id', %integer}, {'name' => 'name', %text}, {'name' => 'email', %text}],
            'unique_keys' => [{'primary' => 1,    'columns' => ['id']}, {'primary' => 0, 'columns' => ['email']}], 'foreign_keys' => undef,
        },
        {
            'oid'     => 2,
            'schema'  => 'public',
            'name'    => 'orders',
            'columns' => [
                {'name' => 'id',             %integer}, {'name' => 'customer_id', %bigint},
                {'name' => 'customer_email', %text},    {'name' => 'note',        %text},
            ],
            'unique_keys'  => [{'primary' => 1, 'columns' => ['id']}],
            'foreign_keys' => undef,
        },
        {
            'oid' => 3, 'schema' => 'public', 'name' => 'items', 'columns' => [{'name' => 'order_id', %integer}], 'unique_keys' => undef,
            'foreign_keys' => [{'name' => 'items_order_id_fkey', 'columns' => ['order_id'], 'target_oid' => 2, 'target_columns' => ['id']}],
        },
        {
            'oid' => 4, 'schema' => 'public', 'name' => 'things', 'columns' => [{'name' => 'id', %integer}], 'unique_keys' => undef,
            'foreign_keys' => undef,
        },
        {
            'oid'          => 5, 'schema' => 'other', 'name' => 'things', 'columns' => [{'name' => 'id', %integer}], 'unique_keys' => undef,
            'foreign_keys' => undef,
        },
    );
    my $suggest = sub ($table, $columns, $target, $target_columns, %more) {
        return {
            'schema'         => undef, 'table' => $table, 'columns' => $columns, 'target_schema' => undef, 'target_table' => $target,
            'target_columns' => $target_columns, %more,
        };
    };
    my $checked = validate_suggestions(
        [
            $suggest->('orders',  ['customer_id'],         'customers', []),
            $suggest->('orders',  ['customer_email'],      'customers', ['email']),
            $suggest->('orders',  ['customer_id'],         'customers', ['id']),
            $suggest->('orders',  ['note'],                'customers', ['id']),
            $suggest->('orders',  ['customer'],            'customers', ['id']),
            $suggest->('orders',  ['customer_id'],         'customers', ['nope']),
            $suggest->('orders',  ['customer_id'],         'customers', ['name']),
            $suggest->('orders',  ['customer_id', 'note'], 'customers', ['id']),
            $suggest->('items',   ['order_id'],            'orders',    []),
            $suggest->('items',   ['order_id'],            'things',    [], 'target_schema' => 'public'),
            $suggest->('things',  ['id'],                  'orders',    ['id']),
            $suggest->('missing', ['id'],                  'orders',    ['id']),
            $suggest->('orders',  ['id'],                  'missing',   ['id']),
            {'sql' => 'ALTER TABLE x ADD COLUMN y int', 'problem' => 'not_foreign_key'},
        ],
        \@catalog,
    );
    is_deeply [map { $_->{'problem'} // 'valid' } @{$checked}], [
        'valid',  'valid', 'duplicate', 'type_mismatch', 'column_not_found', 'target_column_not_found', 'target_not_unique', 'column_count',
        'exists', 'no_primary_key', 'table_ambiguous', 'table_not_found', 'target_not_found', 'not_foreign_key',
        ],
        'valid and rejected suggestions';
    is_deeply [@{$checked->[0]}{qw(schema target_schema)}, $checked->[0]{'target_columns'}], ['public', 'public', ['id']],
        'schemas filled in, target columns from the primary key';
    is $checked->[3]{'problem_detail'}, 'note text → id integer', 'which types';
    is $checked->[8]{'problem_detail'}, 'items_order_id_fkey',    'which foreign key exists';
    is $checked->[4]{'problem_detail'}, 'public.orders.customer', 'which column is missing';
};

subtest 'context text' => sub {
    my %col  = ('primary_key' => \0, 'not_null' => \0, 'unique' => \0);
    my $text = format_context({
            'server_version' => 160_004,
            'tables'         => [{
                    'schema'  => 'public', 'name' => 'orders', 'comment' => "all\norders",
                    'columns' => [
                        +{%col, 'name' => 'id',   'type' => 'integer', 'primary_key' => \1, 'not_null' => \1},
                        +{%col, 'name' => 'code', 'type' => 'text',    'not_null'    => \1, 'unique'   => \1},
                    ],
                },
            ],
            'views' => [{'schema' => 'public', 'name' => 'v', 'materialized' => 1, 'columns' => ['x integer'], 'comment' => 'c' x 300}],
            'foreign_keys' => [{
                    'schema'       => 'public',   'table'          => 'orders', 'columns'   => ['id'], 'target_schema' => 'public',
                    'target_table' => 'customer', 'target_columns' => ['id'],   'on_delete' => 'CASCADE',
                },
            ],
            'samples'   => {'public.orders' => {'columns' => ['id'], 'rows' => [['1'], [undef]]}},
            'truncated' => 1,
        },
    );
    like $text, qr/\APostgreSQL\ 16\.4\n/x, 'server version';
    has_line $text, 'TABLE public.orders(id integer PK, code text NOT NULL UNIQUE) -- all orders', 'table line';
    like $text, qr/^MATERIALIZED\ VIEW\ public\.v\(x\ integer\)\ --\ c{199}…$/mx, 'view, comment cut';
    has_line $text, 'public.orders(id) -> public.customer(id) ON DELETE CASCADE', 'foreign key';
    like $text,                                           qr/^\.\.\.\ and\ more\ tables/mx,                           'truncated';
    like $text,                                           qr/^public\.orders\ \(id\):\n\ \ \["1"\]\n\ \ \[null\]$/mx, 'samples';
    like format_context({'tables' => [], 'views' => []}), qr/\(no\ tables\ or\ views\)/x,                             'empty';

    my $others = format_context({'tables' => [], 'views' => [], 'others' => [map { "s.t$_" } 1 .. 301]});
    has_line $others, 'Other tables and views of the database (not described above): ' . join(', ', map { "s.t$_" } 1 .. 300) . ', ...',
        'others listed, limited';
    has_line format_context({'tables' => [], 'views' => [], 'others' => []}), 'The database has no other tables or views.', 'no others';
};

subtest 'names in SQL' => sub {
    is_deeply [sort keys %{names_in(q{SELECT c.Name FROM "Kunden" k JOIN public.orders o ON o.x = $1 WHERE "a""b" > größe})}],
        [qw(Kunden a"b c from größe join k name o on orders public select where x)], 'quoted exact, plain folded';
    is_deeply names_in(q{}), {}, 'empty';
};

subtest 'settings' => sub {
    $alice->get_ok('/api/me')->json_is('/ai' => Mojo::JSON->true, 'AI enabled for the frontend');
    $alice->get_ok('/api/ai/settings')
        ->status_is(200)
        ->json_is('/provider'           => undef)
        ->json_is('/has_api_key'        => Mojo::JSON->false)
        ->json_is('/consent'            => Mojo::JSON->false)
        ->json_is('/global_api_key'     => Mojo::JSON->false)
        ->json_is('/default_model'      => 'claude-opus-5-5')
        ->json_is('/providers/0/id'     => 'claude-api')
        ->json_is('/providers/1/id'     => 'claude-code')
        ->json_is('/providers/2/models' => ['qwen2.5-coder:7b', 'llama3']);

    $alice->put_ok('/api/ai/settings' => 'json' => {'model' => 'x'})->status_is(403, 'CSRF token needed');
    $alice->put_ok(
        '/api/ai/settings' => $alice_headers => 'json' => {
            'api_key'     => 'sk-ant-secret-1', 'model'   => 'claude-sonnet-5-5', 'effort'   => 'medium',
            'sample_rows' => \1,                'consent' => \1,                  'provider' => 'claude-api',
        },
        )
        ->status_is(200)
        ->json_is('/has_api_key' => Mojo::JSON->true)
        ->json_is('/model'       => 'claude-sonnet-5-5')
        ->json_is('/effort'      => 'medium')
        ->json_is('/sample_rows' => Mojo::JSON->true)
        ->json_is('/consent'     => Mojo::JSON->true)
        ->json_like('/consent_at' => qr/\A\d{4}-/x)
        ->json_hasnt('/api_key');
    unlike $alice->tx->res->body, qr/sk-ant-secret-1/x, 'key never returned';
    my $stored = $app->ai_settings->find_with_secret($app->users->find_by_username('alice')->{'id'});
    unlike $stored->{'api_key_encrypted'}, qr/secret/x, 'key stored encrypted';
    is $app->crypto->decrypt($stored->{'api_key_encrypted'}, "ai:$stored->{'user_id'}"), 'sk-ant-secret-1', 'bound to the user';

    $bob->get_ok('/api/ai/settings')->json_is('/has_api_key' => Mojo::JSON->false, 'settings are per user');

    for my $bad (
        [{'provider'    => 'gpt'}, 'provider'],    [{'model'   => 'a b'}, 'model'],   [{'effort'  => 'extreme'}, 'effort'],
        [{'sample_rows' => 'yes'}, 'sample_rows'], [{'consent' => 2},     'consent'], [{'api_key' => "a\nb"},    'api_key'],
        [{'api_key'     => ['x']}, 'api_key'],
        )
    {
        $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => $bad->[0])->status_is(422)->json_has("/fields/$bad->[1]");
    }
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => [])->status_is(400);
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'effort' => undef, 'model' => undef})
        ->status_is(200)
        ->json_is('/effort'      => undef)
        ->json_is('/has_api_key' => Mojo::JSON->true, 'other fields unchanged');
};

subtest 'test request against the Claude API' => sub {
    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {})
        ->status_is(200)
        ->json_is('/ok' => Mojo::JSON->true)
        ->json_like('/answer' => qr/SELECT 1/)
        ->json_is('/provider'                      => 'claude-api')
        ->json_is('/model'                         => 'claude-opus-5-5')
        ->json_is('/usage/cache_read_input_tokens' => 80);
    is $mock{'headers'}{'x-api-key'},         'sk-ant-secret-1',                 'stored key sent';
    is $mock{'headers'}{'anthropic-version'}, '2026-10-21',                      'API version';
    is $mock{'headers'}{'anthropic-beta'},    'server-side-fallback-2026-07-01', 'fallback beta';
    is $mock{'request'}{'fallbacks'},         'default',                         'server-side fallbacks';
    is $mock{'request'}{'max_tokens'},        1024,                              'small test request';
    is_deeply $mock{'request'}{'output_config'}, {'effort' => 'low'}, 'default effort';
    ok !exists $mock{'request'}{'temperature'}, 'no sampling parameters';

    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {'model' => 'claude-haiku-5-5', 'api_key' => 'sk-other'})->status_is(200);
    ok !exists $mock{'request'}{'fallbacks'},      'no server-side fallback for Haiku';
    ok !exists $mock{'headers'}{'anthropic-beta'}, 'no beta header';
    is $mock{'headers'}{'x-api-key'}, 'sk-other', 'key given for the test';

    my %expect = (
        'auth'       => [502, 'The AI provider rejected the API key'],
        'rate'       => [429, 'Rate limit of the AI provider reached'],
        'overloaded' => [503, 'The AI provider is overloaded, please try again later'],
        'bad'        => [502, 'The AI provider rejected the request'],
        'large'      => [422, 'The request is too large for the AI provider'],
        'garbage'    => [502, 'Unexpected answer of the AI provider'],
        'refusal'    => [422, 'The model declined the request'],
        'slow'       => [504, 'The AI provider did not answer in time'],
    );
    for my $mode (sort keys %expect) {
        local $mock{'mode'} = $mode;
        $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {})
            ->status_is($expect{$mode}[0], $mode)
            ->json_is('/error' => $expect{$mode}[1]);
    }
    {
        local $mock{'mode'} = 'rate';
        $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {})
            ->status_is(429)
            ->header_is('Retry-After' => 17)
            ->json_is('/retry_after'     => 17)
            ->json_is('/provider_status' => 429)
            ->json_is('/detail'          => 'slow down');
        local $mock{'mode'} = 'refusal';
        $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {})->json_is('/category' => 'cyber');
    }
    $bob->post_ok('/api/ai/test' => $bob_headers => 'json' => {})->status_is(422)->json_is('/error' => 'No API key for the Claude API');
    {
        local $ENV{'GAGNASTJORI_ANTHROPIC_API_KEY'} = 'sk-global';
        $bob->get_ok('/api/ai/settings')->json_is('/global_api_key' => Mojo::JSON->true);
        $bob->post_ok('/api/ai/test' => $bob_headers => 'json' => {})->status_is(200);
        is $mock{'headers'}{'x-api-key'}, 'sk-global', 'global key as fallback';
    }
    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {'provider' => 'gpt'})->status_is(422)->json_has('/fields/provider');
    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {'model'    => ['x']})->status_is(422);
    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {'model'    => 'a b'})->status_is(422);
    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {'api_key'  => 'a b'})->status_is(422);
    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => 1)->status_is(400);
};

subtest 'unreachable provider' => sub {
    my $service = Gagnastjori::Service::AI->new('options' => {'api_url' => 'http://127.0.0.1:1/v1/messages', 'timeout' => 2});
    my $error;
    $service->ask_p({'api_key' => 'k', 'system' => 's', 'prompt' => 'p'})->catch(sub ($err) {
        $error = $err;
    })->wait;
    is $error->status, 502,                         'connection refused';
    is $error->error,  'AI provider not reachable', 'message';
    $service->ask_p({'provider' => 'claude-api', 'system' => 's', 'prompt' => 'p'})->catch(sub ($err) {
        $error = $err;
    })->wait;
    is $error->error, 'No API key for the Claude API', 'no key';
    $service->ask_p({'provider' => 'nope'})->catch(sub ($err) {
        $error = $err;
    })->wait;
    is $error->error, 'Unknown AI provider', 'unknown provider';
    my $without = Gagnastjori::Service::AI->new;
    $without->ask_p({'provider' => 'claude-code'})->catch(sub ($err) {
        $error = $err;
    })->wait;
    is $error->error, 'Unknown AI provider', 'Claude Code needs to be enabled';
    ok !$without->has_provider('ollama'), 'Ollama needs a URL';
    my $providers;
    $without->providers_p->then(sub ($list) {
        $providers = $list;
    })->wait;
    is_deeply [map { $_->{'id'} } @{$providers}], ['claude-api'], 'only the API by default';
    my $down = Gagnastjori::Service::AI->new('options' => {'ollama_url' => 'http://127.0.0.1:1'});
    $down->providers_p->then(sub ($list) {
        $providers = $list;
    })->wait;
    is_deeply $providers->[1]{'models'}, [], 'Ollama not running: no models';

    my $slow = Gagnastjori::Service::AI->new('options' => {%AI_OPTIONS, 'timeout' => 10});
    local $mock{'mode'} = 'slow';
    my $request = {'api_key' => 'k', 'system' => 's', 'prompt' => 'p'};
    my $promise = $slow->ask_p($request);
    Mojo::IOLoop->timer(0.5 => sub { $request->{'cancel'}->(); });
    $promise->catch(sub ($err) {
        $error = $err;
    })->wait;
    is $error->status, 499, 'cancelled request';
};

subtest 'Claude Code and Ollama' => sub {
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'provider' => 'claude-code', 'model' => 'claude-opus-5-5'})
        ->status_is(200);
    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {})
        ->status_is(200)
        ->json_is('/provider' => 'claude-code')
        ->json_is('/model'    => 'claude-opus-5-5')
        ->json_like('/answer' => qr/cwd_empty=1/x, 'empty working directory')
        ->json_is('/usage/input_tokens' => 7);
    my $answer = $alice->tx->res->json('/answer');
    ok index(
        $answer,
        'args=-p,--output-format,json,--no-session-persistence,--tools,,--strict-mcp-config,--setting-sources,,--system-prompt,',
        ) >= 0,
        'CLI without tools, settings, MCP servers and session files';
    ok index($answer, '--model,claude-opus-5-5') >= 0, 'model';
    for my $case (
        ['error',   'Claude Code failed',               'Invalid API key'], ['exit', 'Claude Code failed', 'claude: not logged in'],
        ['garbage', 'Unexpected answer of Claude Code', undef],             ['slow', 'Claude Code did not answer in time', undef],
        )
    {
        local $ENV{'FAKE_CLAUDE_MODE'} = $case->[0];
        $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {})
            ->status_is($case->[0] eq 'slow' ? 504 : 502)
            ->json_is('/error'  => $case->[1])
            ->json_is('/detail' => $case->[2]);
    }
    my $missing = Gagnastjori::Service::AI->new('options' => {'claude_code' => 1, 'claude_path' => '/nonexistent/claude'});
    my $error;
    $missing->ask_p({'provider' => 'claude-code', 'system' => 's', 'prompt' => 'p'})->catch(sub ($err) {
        $error = $err;
    })->wait;
    is $error->error, 'Claude Code failed', 'binary missing';

    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'provider' => 'ollama', 'model' => 'qwen2.5-coder:7b'})
        ->status_is(200);
    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {})
        ->status_is(200)
        ->json_is('/provider'            => 'ollama')
        ->json_is('/usage/output_tokens' => 2);
    is $mock{'request'}{'messages'}[0]{'role'}, 'system', 'system message';
    is $mock{'request'}{'stream'},              0,        'no streaming';
    $alice->post_ok('/api/ai/test' => $alice_headers => 'json' => {'model' => 'missing'})
        ->status_is(502)
        ->json_is('/error'  => 'Ollama model not found')
        ->json_is('/detail' => 'ollama pull missing');
    $alice->put_ok('/api/ai/settings' => $alice_headers => 'json' => {'provider' => 'claude-api', 'model' => undef})->status_is(200);
};

subtest 'disabled' => sub {
    my $off =
        Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}, 'ai' => {'enabled' => 0}});
    $off->app->users->add('carol', $off->app->passwords->hash('carol-password-1'), 'is_admin' => 1);
    $off->post_ok('/api/login' => 'json' => {'username' => 'carol', 'password' => 'carol-password-1'})
        ->status_is(200)
        ->json_is('/ai' => Mojo::JSON->false);
    $off->get_ok('/api/ai/settings')->status_is(404);
};

done_testing;

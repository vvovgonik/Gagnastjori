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
use Mojo::URL;
use Mojo::Promise;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url = Mojo::URL->new($ENV{'TEST_ONLINE'});

my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb = "gagnastjori_test_$$";
$admin->db->query(qq{CREATE DATABASE "$testdb"});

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

sub login ($name) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => "$name-password-123"})->status_is(200);
    return ($client, {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')});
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
  CREATE SCHEMA shop;
  CREATE TABLE shop.orders (id int PRIMARY KEY, total numeric, note text);
  INSERT INTO shop.orders SELECT g, g, 'n' || g FROM generate_series(1, 2000) g;
  DELETE FROM shop.orders WHERE id % 2 = 0;
  CREATE TABLE shop."Line Items" (id int);
  CREATE MATERIALIZED VIEW shop.totals AS SELECT sum(total) FROM shop.orders;
  CREATE TABLE shop.parts (id int) PARTITION BY RANGE (id);
  CREATE TABLE shop.parts_1 PARTITION OF shop.parts FOR VALUES FROM (0) TO (100);
  CREATE SCHEMA empty;
  SQL

my $maintenance = "$db_url/maintenance";
my $stats       = sub ($column, $table = 'orders') {
    my $postgres = Mojo::Pg->new($url->clone->path("/$testdb")->to_unsafe_string);
    for (1 .. 30) { ## no critic (ProhibitMagicNumbers) - wait up to 3 s for the statistics
        my $value =
            $postgres->db->query("SELECT $column FROM pg_stat_user_tables WHERE schemaname = 'shop' AND relname = ?", $table)->array->[0];
        return $value if $value;
        Mojo::Promise->timer(0.1)->wait;
    }
    return;
};

subtest 'options' => sub {
    $alice->get_ok("$maintenance/options")
        ->status_is(200)
        ->json_has('/server_version_num')
        ->json_is('/vacuum/0/name'  => 'full')
        ->json_is('/analyze/0/name' => 'verbose');
    my $version = $alice->tx->res->json('/server_version_num');
    my @names   = map { $_->{'name'} } @{$alice->tx->res->json('/vacuum')};
    is scalar(grep { $_ eq 'process_main' } @names), $version >= 160_000 ? 1 : 0, 'PROCESS_MAIN by server version';
};

subtest 'preview' => sub {
    $alice->post_ok(
        "$maintenance/vacuum" => $alice_headers => 'json' => {'schema' => 'shop', 'options' => {'analyze' => \1}, 'preview' => \1},)
        ->status_is(200)
        ->json_is('/executed' => 0)
        ->json_is('/tables'   => 4)
        ->json_is(
        '/sql/0' => 'VACUUM (ANALYZE) "shop"."Line Items", "shop"."orders", "shop"."parts", "shop"."totals"',
        'tables of the schema, no partitions',
        );
    $alice->post_ok("$maintenance/analyze" => $alice_headers => 'json' => {'preview' => \1})
        ->status_is(200)
        ->json_is('/sql/0'  => 'ANALYZE')
        ->json_is('/tables' => 0, 'whole database');
};

subtest 'status' => sub {
    $alice->post_ok("$db_url/query" => $alice_headers => 'json' =>
            {'sql' => 'ALTER TABLE shop."Line Items" SET (autovacuum_enabled = false, autovacuum_analyze_threshold = 7)'},)->status_is(200);
    my $table = sub ($name, $wanted) {
        for (1 .. 30) { ## no critic (ProhibitMagicNumbers) - wait up to 3 s for the statistics
            $alice->get_ok("$maintenance/status?schema=shop")->status_is(200);
            my ($row) = grep { $_->{'name'} eq $name } @{$alice->tx->res->json('/tables') // []};
            return $row if $row && $wanted->($row);
            Mojo::Promise->timer(0.1)->wait;
        }
        return;
    };
    my $orders = $table->('orders', sub ($row) { ($row->{'n_dead_tup'} // 0) > 0; });
    ok $orders, 'dead rows after DELETE';
    is $orders->{'kind'}, 'table', 'kind';
    ok $orders->{'autovacuum'}{'vacuum'} >= 50, 'vacuum threshold';
    ok exists $orders->{'due'}{'vacuum'},       'due flags';
    ok defined $orders->{'xid_age'},            'XID age';
    my $json = $alice->tx->res->json;
    ok exists $json->{'settings'}{'track_counts'}, 'server settings';
    is scalar(grep { $_ eq 'total_vacuum_time' } @{$json->{'columns'}}), $json->{'server_version_num'} >= 180_000 ? 1 : 0,
        'times by server version';
    my %rows = map { ($_->{'name'} => $_) } @{$json->{'tables'}};
    is_deeply [sort keys %rows], ['Line Items', 'orders', 'parts', 'parts_1', 'totals'], 'tables of the schema with partitions';
    ok scalar(grep { $_ eq 'not_processed' } @{$rows{'parts'}{'hints'}}), 'partitioned table: no autovacuum';
    is $rows{'totals'}{'kind'}, 'materialized_view', 'materialized view';
    ok scalar(grep { $_ eq 'autovacuum_off' } @{$rows{'Line Items'}{'hints'}}), 'autovacuum off for the table';
    is $rows{'Line Items'}{'autovacuum'}{'analyze'}, 7, 'storage parameter as threshold';

    $alice->post_ok("$maintenance/vacuum" => $alice_headers => 'json' => {'tables' => [['shop', 'orders']]})->status_is(200);
    ok $table->('orders', sub ($row) { $row->{'last_vacuum'}; }), 'last_vacuum after VACUUM';
    $alice->get_ok("$maintenance/status")->status_is(200)->json_is('/truncated' => 0);
    ok scalar(grep { $_->{'schema'} eq 'shop' } @{$alice->tx->res->json('/tables')}), 'whole database';
    $alice->get_ok("$maintenance/status?schema=a%0Ab")->status_is(422);
};

subtest 'vacuum' => sub {
    $alice->post_ok("$maintenance/vacuum" => $alice_headers => 'json' => {'tables' => [['shop', 'orders']], 'options' => {'verbose' => \1}})
        ->status_is(200)
        ->json_is('/executed'          => 1)
        ->json_is('/notices_collected' => 1)
        ->json_has('/duration_ms');
    my $notices = $alice->tx->res->json('/notices');
    ok @{$notices} >= 1,                        'VERBOSE messages';
    ok scalar(grep { m/orders/x } @{$notices}), 'about the table';
    ok $stats->('last_vacuum'),                 'last_vacuum set';
    $alice->post_ok("$maintenance/vacuum" => $alice_headers => 'json' => {})
        ->status_is(200)
        ->json_is('/executed' => 1)
        ->json_is('/notices'  => [], 'whole database, without VERBOSE no messages');
    $alice->post_ok("$maintenance/vacuum" => $alice_headers => 'json' => {'schema' => 'shop', 'options' => {'full' => \1}})->status_is(200);
    $alice->get_ok("$db_url/history")
        ->status_is(200)
        ->json_is('/0/sql' => 'VACUUM (FULL) "shop"."Line Items", "shop"."orders", "shop"."parts", "shop"."totals";');
    $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => 'SELECT 1'})->status_is(200, 'connection usable afterwards');
};

subtest 'analyze' => sub {
    $alice->post_ok("$maintenance/analyze" => $alice_headers => 'json' => {'tables' => [['shop', 'orders']], 'columns' => ['total']})
        ->status_is(200)
        ->json_is('/sql/0' => 'ANALYZE "shop"."orders" ("total")');
    ok $stats->('last_analyze'), 'last_analyze set';
    $alice->post_ok(
        "$maintenance/analyze" => $alice_headers => 'json' => {'tables' => [['shop', 'Line Items']], 'options' => {'verbose' => \1}},)
        ->status_is(200);
    ok scalar(grep { m/Line\ Items/x } @{$alice->tx->res->json('/notices')}), 'messages of ANALYZE VERBOSE';
};

subtest 'reindex' => sub {
    $alice->get_ok("$maintenance/options")->status_is(200)->json_is('/reindex/0/name' => 'concurrently')->json_has('/is_superuser');
    my ($tablespace) = grep { $_->{'name'} eq 'tablespace' } @{$alice->tx->res->json('/reindex')};
    ok scalar(grep { $_ eq 'pg_default' } @{$tablespace->{'choices'}}), 'tablespaces to choose';
    ok !grep({ $_ eq 'pg_global'; } @{$tablespace->{'choices'}}),       'without pg_global';

    $alice->post_ok("$maintenance/reindex" => $alice_headers => 'json' =>
            {'tables' => [['shop', 'orders']], 'options' => {'concurrently' => \1, 'verbose' => \1}},)
        ->status_is(200)
        ->json_is('/executed' => 1)
        ->json_is('/sql/0'    => 'REINDEX (VERBOSE) TABLE CONCURRENTLY "shop"."orders"', 'outside a transaction');
    ok scalar(grep { m/orders_pkey/x } @{$alice->tx->res->json('/notices')}), 'VERBOSE messages about the index';
    $alice->post_ok("$maintenance/reindex" => $alice_headers => 'json' => {'tables' => [['shop', 'parts']]})
        ->status_is(200, 'partitioned table (not in a transaction either)');
    $alice->post_ok("$maintenance/reindex" => $alice_headers => 'json' =>
            {'schema' => 'shop', 'options' => {'concurrently' => \1, 'tablespace' => 'pg_default'}},)
        ->status_is(200)
        ->json_is('/sql/0' => 'REINDEX (TABLESPACE "pg_default") SCHEMA CONCURRENTLY "shop"');
    $alice->post_ok("$maintenance/reindex" => $alice_headers => 'json' => {'options' => {'concurrently' => \1}})
        ->status_is(200)
        ->json_is('/sql/0' => qq{REINDEX DATABASE CONCURRENTLY "$testdb"});
    $alice->post_ok("$maintenance/reindex" => $alice_headers => 'json' => {'system' => \1, 'preview' => \1})
        ->status_is(200)
        ->json_is('/sql/0' => qq{REINDEX SYSTEM "$testdb"});
    $alice->get_ok("$db_url/history")->status_is(200)->json_is('/0/sql' => qq{REINDEX DATABASE CONCURRENTLY "$testdb";});

    for my $case (
        [{'system' => \1, 'options' => {'concurrently' => \1}},   'options.concurrently'],
        [{'system' => \1, 'schema' => 'shop'},                    'system'],
        [{'tables' => [['shop', 'orders'], ['shop', 'parts']]},   'tables'],
        [{'tables' => [['shop', 'orders']], 'columns' => ['id']}, 'columns'],
        [{'options' => {'full' => \1}},                           'options.full'],
        )
    {
        $alice->post_ok("$maintenance/reindex" => $alice_headers => 'json' => $case->[0])->status_is(422)->json_has("/fields/$case->[1]");
    }
    $alice->post_ok("$maintenance/vacuum" => $alice_headers => 'json' => {'system' => \1})->status_is(422)->json_has('/fields/system');
};

subtest 'invalid indexes' => sub {
    my $postgres = Mojo::Pg->new($url->clone->path("/$testdb")->to_unsafe_string);
    $postgres->db->query('CREATE TABLE shop.dups (v int); INSERT INTO shop.dups VALUES (1), (1)');
    my $created = eval { $postgres->db->query('CREATE UNIQUE INDEX CONCURRENTLY dups_v ON shop.dups (v)'); 1 };
    ok !$created, 'unique index on duplicates fails';
    my $rebuilt = eval { $postgres->db->query('REINDEX INDEX CONCURRENTLY shop.dups_v'); 1 };
    ok !$rebuilt, 'and so does its rebuild';

    $alice->get_ok("$maintenance/indexes?schema=shop")->status_is(200)->json_is('/truncated' => 0);
    my %index = map { ($_->{'name'} => $_) } @{$alice->tx->res->json('/indexes')};
    is $index{'dups_v'}{'is_valid'},          0,        'invalid index found';
    is $index{'dups_v'}{'is_leftover'},       0,        'not a leftover';
    is $index{'dups_v_ccnew'}{'is_leftover'}, 1,        'leftover of the failed REINDEX CONCURRENTLY';
    is $index{'orders_pkey'}{'is_valid'},     1,        'valid index';
    is $index{'orders_pkey'}{'table'},        'orders', 'its table';
    ok defined $index{'orders_pkey'}{'scans'}, 'scans';
    is $alice->tx->res->json('/indexes/0/is_valid'), 0, 'invalid indexes first';
    $alice->get_ok("$maintenance/indexes")->status_is(200);
    ok scalar(grep { $_->{'name'} eq 'dups_v' } @{$alice->tx->res->json('/indexes')}), 'whole database';
    $alice->get_ok("$maintenance/indexes?schema=a%0Ab")->status_is(422);

    $alice->get_ok("$db_url/tables/shop/dups/indexes")->status_is(200)->json_is('/0/metadata/is_valid' => 0);
    $alice->get_ok("$db_url/ddl/index?schema=shop&name=dups_v_ccnew")->status_is(200)->json_is('/is_leftover' => 1);
    $alice->delete_ok("$db_url/ddl/index" => $alice_headers => 'json' =>
            {'target' => {'schema' => 'shop', 'name' => 'dups_v_ccnew'}, 'concurrently' => \1},)->status_is(200, 'leftover deleted');
    $alice->get_ok("$maintenance/indexes?schema=shop")->status_is(200);
    ok !grep({ $_->{'name'} eq 'dups_v_ccnew'; } @{$alice->tx->res->json('/indexes')}), 'gone';
};

subtest 'wraparound' => sub {
    my $server_url = $db_url =~ s{/db/[^/]+\z}{}rx;
    my $postgres   = Mojo::Pg->new($url->clone->path("/$testdb")->to_unsafe_string);
    my $holder     = $postgres->db;
    $holder->query('BEGIN');
    $holder->query('SELECT pg_catalog.pg_current_xact_id()'); # a transaction with an XID holds back freezing
    my $holder_pid = $holder->pid;

    $alice->get_ok("$server_url/wraparound")->status_is(200)->json_has('/limit')->json_has('/settings/autovacuum_freeze_max_age');
    my $json = $alice->tx->res->json;
    my ($listed) = grep { $_->{'datname'} eq $testdb } @{$json->{'databases'}};
    ok $listed,                  'test database listed';
    ok $listed->{'xid_age'} > 0, 'XID age';
    is $listed->{'xid'}{'level'}, 'normal', 'level';
    ok defined $listed->{'mxid'}{'thresholds'}{'forced'},            'MultiXact thresholds';
    ok scalar(grep { $_->{'is_template'} } @{$json->{'databases'}}), 'templates too';
    ok scalar(grep { $_->{'pid'} == $holder_pid && defined $_->{'xid_age'} } @{$json->{'transactions'} // []}),
        'open transaction holds back freezing';
    ok exists $json->{$_}, "$_ listed" for qw(prepared slots vacuums);
    $holder->query('ROLLBACK');

    $alice->get_ok("$maintenance/frozen")->status_is(200);
    my %tables = map { ("$_->{'schema'}.$_->{'name'}" => $_) } @{$alice->tx->res->json('/tables')};
    ok scalar(keys %tables), 'oldest tables';
    ok((grep { defined $_->{'xid'}{'level'} } values %tables) == keys %tables, 'with levels');

    $alice->get_ok("$server_url/databases")->status_is(200);
    my ($node) = grep { $_->{'label'} eq $testdb } @{$alice->tx->res->json};
    is $node->{'metadata'}{'wraparound_level'}, 'normal', 'level in the tree';

    $alice->post_ok("$db_url/prepared/rollback" => $alice_headers => 'json' => {'gid' => q{it's}, 'preview' => \1})
        ->status_is(200)
        ->json_is('/sql/0' => q{ROLLBACK PREPARED 'it''s'}, 'gid quoted');
    $alice->post_ok("$db_url/prepared/rollback"          => $alice_headers => 'json' => {'gid'  => q{}})->status_is(422);
    $alice->post_ok("$server_url/replication-slots/drop" => $alice_headers => 'json' => {'slot' => 'Bad Name'})->status_is(422);
    $alice->post_ok("$server_url/replication-slots/drop" => $alice_headers => 'json' => {'slot' => 'no_such_slot'})
        ->status_is(422)
        ->json_is('/sqlstate' => '42704', 'unknown slot');

SKIP: {
        my $max = $postgres->db->query('SHOW max_prepared_transactions')->array->[0];
        skip 'max_prepared_transactions = 0', 6 if !$max;
        my $prepared_db = $postgres->db;
        $prepared_db->query('BEGIN');
        $prepared_db->query('CREATE TABLE shop.prepared_test (id int)');
        $prepared_db->query(q{PREPARE TRANSACTION 'gs_test_prepared'});
        $alice->get_ok("$server_url/wraparound")->status_is(200);
        ok scalar(grep { $_->{'gid'} eq 'gs_test_prepared' } @{$alice->tx->res->json('/prepared')}),
            'prepared transaction holds back freezing';
        $alice->post_ok("$db_url/prepared/rollback" => $alice_headers => 'json' => {'gid' => 'gs_test_prepared'})
            ->status_is(200)
            ->json_is('/executed' => 1);
    }
};

subtest 'autovacuum and statistics settings' => sub {
    my $server_url = $db_url =~ s{/db/[^/]+\z}{}rx;
    my $postgres   = Mojo::Pg->new($url->clone->path("/$testdb")->to_unsafe_string);
    my $table      = {'schema' => 'shop', 'name' => 'orders'};

    $alice->get_ok("$db_url/ddl/table/options")->status_is(200);
    my %parameters = map { ($_->{'name'} => $_) } @{$alice->tx->res->json('/autovacuum')};
    ok $parameters{'autovacuum_vacuum_scale_factor'},                'parameters offered';
    ok defined $parameters{'autovacuum_vacuum_threshold'}{'global'}, 'with the global value';
    is $parameters{'autovacuum_vacuum_cost_limit'}{'min'}, 1, 'range of the storage parameter';

    $alice->patch_ok(
        "$db_url/ddl/table" => $alice_headers => 'json' => {
            'target'  => $table,
            'changes' => {
                'autovacuum' => {
                    'autovacuum_vacuum_scale_factor'    => '0.01', 'autovacuum_enabled' => 'false',
                    'toast.autovacuum_vacuum_threshold' => '500',
                },
            },
        },
    )->status_is(200)->json_is(
        '/sql/0' =>
'ALTER TABLE "shop"."orders" SET (autovacuum_enabled = false, autovacuum_vacuum_scale_factor = 0.01, toast.autovacuum_vacuum_threshold = 500)',
    );
    my $options = $postgres->db->query(q{SELECT reloptions FROM pg_class WHERE oid = 'shop.orders'::regclass})->array->[0];
    is_deeply [sort @{$options}], ['autovacuum_enabled=false', 'autovacuum_vacuum_scale_factor=0.01'], 'in pg_class.reloptions';
    $alice->get_ok("$db_url/ddl/table?schema=shop&name=orders")
        ->status_is(200)
        ->json_is('/autovacuum/autovacuum_enabled'                => 'false')
        ->json_is('/autovacuum/toast.autovacuum_vacuum_threshold' => '500')
        ->json_is('/has_toast'                                    => 1);

    $alice->patch_ok("$db_url/ddl/table" => $alice_headers => 'json' =>
            {'target' => $table, 'changes' => {'autovacuum' => {'autovacuum_enabled' => undef}}},)
        ->status_is(200)
        ->json_is('/sql/0' => 'ALTER TABLE "shop"."orders" RESET (autovacuum_enabled)');
    $alice->patch_ok("$db_url/ddl/table" => $alice_headers => 'json' =>
            {'target' => $table, 'changes' => {'autovacuum' => {'autovacuum_vacuum_cost_limit' => 0}}},)
        ->status_is(422)
        ->json_has('/fields/autovacuum.autovacuum_vacuum_cost_limit');

    my $column = {'schema' => 'shop', 'table' => 'orders', 'name' => 'total'};
    $alice->patch_ok("$db_url/ddl/column" => $alice_headers => 'json' =>
            {'target' => $column, 'changes' => {'statistics' => '500', 'n_distinct' => '-0.5'}},)->status_is(200);
    my $attribute = $postgres->db->query(
        q{SELECT attstattarget::int AS target, attoptions FROM pg_attribute WHERE attrelid = 'shop.orders'::regclass AND attname = 'total'})
        ->hash;
    is $attribute->{'target'}, 500, 'statistics target in pg_attribute.attstattarget';
    ok scalar(grep { $_ eq 'n_distinct=-0.5' } @{$attribute->{'attoptions'}}), 'n_distinct in pg_attribute.attoptions';
    $alice->get_ok("$db_url/ddl/column?schema=shop&table=orders&name=total")
        ->status_is(200)
        ->json_is('/statistics' => 500)
        ->json_is('/n_distinct' => -0.5);
    $alice->patch_ok("$db_url/ddl/column" => $alice_headers => 'json' =>
            {'target' => $column, 'changes' => {'statistics' => '-1', 'n_distinct' => undef}},)->status_is(200);
    $alice->get_ok("$db_url/ddl/column?schema=shop&table=orders&name=total")->json_is('/statistics' => -1)->json_is('/n_distinct' => undef);

    $alice->get_ok("$server_url/settings/autovacuum")->status_is(200)->json_is('/0/name' => 'autovacuum')->json_has('/0/source');
};

# Statement of a rewrite: REPACK from PostgreSQL 19 on, else VACUUM FULL / CLUSTER
sub rewrite_statement ($version, $repack, $older) { return $version >= 190_000 ? $repack : $older; }

subtest 'rewrite tables' => sub {
    $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => <<~'SQL'})->status_is(200);
      CREATE TABLE shop.bloat (id int PRIMARY KEY, payload text);
      CREATE INDEX bloat_payload ON shop.bloat (payload);
      INSERT INTO shop.bloat SELECT g, repeat('x', 200) FROM generate_series(1, 20000) g;
      DELETE FROM shop.bloat WHERE id % 10 <> 0;
      SQL
    my $version = $alice->get_ok("$maintenance/options")->tx->res->json('/server_version_num');
    ok scalar(grep { $_->{'name'} eq 'verbose' } @{$alice->tx->res->json('/rewrite')}), 'rewrite options';
    my $bloat = [['shop', 'bloat']];

    $alice->post_ok("$maintenance/rewrite" => $alice_headers => 'json' => {'tables' => $bloat, 'preview' => \1})
        ->status_is(200)
        ->json_is('/sql/0' => rewrite_statement($version, 'REPACK "shop"."bloat"', 'VACUUM (FULL) "shop"."bloat"'));
    $alice->post_ok("$maintenance/rewrite" => $alice_headers => 'json' => {'tables' => $bloat})->status_is(200)->json_is('/executed' => 1);
    my ($before, $after) = map { $alice->tx->res->json("/$_") } qw(size_before size_after);
    ok $before > 0 && $after > 0, 'sizes before and after';
    ok $after < $before / 2,      "smaller after a mass deletion ($before -> $after bytes)";

    $alice->post_ok("$db_url/ddl/index/action/cluster_on" => $alice_headers => 'json' =>
            {'target' => {'schema' => 'shop', 'name' => 'bloat_payload', 'table' => 'bloat'}},)
        ->status_is(200)
        ->json_is('/sql/0' => 'ALTER TABLE "shop"."bloat" CLUSTER ON "bloat_payload"');
    $alice->get_ok("$db_url/tables/shop/bloat/indexes")->status_is(200);
    my %indexes = map { ($_->{'label'} => $_->{'metadata'}) } @{$alice->tx->res->json};
    is $indexes{'bloat_payload'}{'is_clustered'}, 1, 'clustering index marked in the tree';
    is $indexes{'bloat_pkey'}{'is_clustered'},    0, 'others not';
    $alice->post_ok("$maintenance/rewrite" => $alice_headers => 'json' => {'tables' => $bloat, 'options' => {'order' => 'index'}})
        ->status_is(200)
        ->json_is(
        '/sql/0' => rewrite_statement($version, 'REPACK "shop"."bloat" USING INDEX', 'CLUSTER "shop"."bloat"'),
        'with the clustering index',
        );
    $alice->post_ok("$maintenance/rewrite" => $alice_headers => 'json' =>
            {'tables' => $bloat, 'options' => {'order' => 'index', 'index' => 'bloat_pkey', 'verbose' => \1}},)->status_is(200);
    ok scalar(@{$alice->tx->res->json('/notices')}), 'VERBOSE messages';
    $alice->post_ok("$db_url/ddl/index/action/without_cluster" => $alice_headers => 'json' =>
            {'target' => {'schema' => 'shop', 'name' => 'bloat_pkey', 'table' => 'bloat'}},)->status_is(200);
    $alice->get_ok("$db_url/tables/shop/bloat/indexes");
    ok !grep({ $_->{'metadata'}{'is_clustered'}; } @{$alice->tx->res->json}), 'clustering index removed';

    $alice->post_ok("$maintenance/rewrite" => $alice_headers => 'json' => {'tables' => [['shop', 'bloat'], ['shop', 'orders']]})
        ->status_is(422)
        ->json_has('/fields/tables');
    $alice->post_ok("$maintenance/rewrite" => $alice_headers => 'json' => {'schema' => 'shop'})->status_is(422);
};

# The maintenance entry of a backend in the monitor, waiting up to 5 s for it
sub progress_of ($server_url, $pid) {
    for (1 .. 50) { ## no critic (ProhibitMagicNumbers) - 50 x 0.1 s
        $alice->get_ok("$server_url/stats")->status_is(200);
        my ($entry) = grep { $_->{'pid'} == $pid } @{$alice->tx->res->json('/maintenance') // []};
        return $entry if $entry;
        Mojo::Promise->timer(0.1)->wait;
    }
    return;
}

subtest 'progress of running maintenance' => sub {
    my $server_url = $db_url =~ s{/db/[^/]+\z}{}rx;
    my $postgres   = Mojo::Pg->new($url->clone->path("/$testdb")->to_unsafe_string);
    my $holder     = $postgres->db;
    $holder->query('BEGIN');
    $holder->query('INSERT INTO shop.orders VALUES (900001, 1, ?)', 'held'); # a writer CREATE INDEX CONCURRENTLY waits for
    my $builder = $postgres->db;
    my $build   = $builder->query_p('CREATE INDEX CONCURRENTLY orders_note_progress ON shop.orders (note)');
    my $entry   = progress_of($server_url, $builder->pid);
    ok $entry, 'running CREATE INDEX CONCURRENTLY listed';
    is $entry->{'kind'},    'create_index',              'kind';
    is $entry->{'command'}, 'CREATE INDEX CONCURRENTLY', 'command';
    like $entry->{'phase'}, qr/waiting/x, 'waiting for the writer';
    is $entry->{'datname'},    $testdb,  'database';
    is $entry->{'started_by'}, 'manual', 'started by a client';
    ok defined $entry->{'seconds'}, 'duration';
    ok exists $entry->{'percent'},  'percent (none while waiting)';
    $holder->query('ROLLBACK');
    $build->wait;
    $alice->get_ok("$server_url/stats")->status_is(200);
    ok !grep({ $_->{'pid'} == $builder->pid; } @{$alice->tx->res->json('/maintenance')}), 'gone when done';
};

subtest 'errors' => sub {
    $alice->post_ok("$maintenance/vacuum" => $alice_headers => 'json' => {'tables' => [['shop', 'missing']]})
        ->status_is(422)
        ->json_is('/sqlstate' => '42P01')
        ->json_has('/notices');
    $alice->post_ok("$maintenance/analyze" => $alice_headers => 'json' => {'tables' => [['shop', 'orders']], 'columns' => ['nope']})
        ->status_is(422)
        ->json_is('/sqlstate' => '42703');
    $alice->post_ok("$maintenance/vacuum" => $alice_headers => 'json' => {'schema' => 'empty'})
        ->status_is(422)
        ->json_is('/error' => 'The schema has no tables');
    for my $case (
        [{'tables'  => []},                               'tables'],
        [{'tables'  => [['shop']]},                       'tables'],
        [{'schema'  => "a\nb"},                           'schema'],
        [{'schema'  => 'shop', 'tables' => [['a', 'b']]}, 'schema'],
        [{'options' => {'full' => \1, 'parallel' => 2}},  'options.parallel'],
        [{'options' => {'nonsense' => \1}},               'options.nonsense'],
        [{'run_id'  => 'a b'},                            'run_id'],
        )
    {
        $alice->post_ok("$maintenance/vacuum" => $alice_headers => 'json' => $case->[0])->status_is(422)->json_has("/fields/$case->[1]");
    }
    $alice->post_ok("$maintenance/cluster" => $alice_headers => 'json' => {})->status_is(404);
    $alice->post_ok("$maintenance/vacuum" => 'json' => {})->status_is(403, 'CSRF token needed');
    $bob->post_ok("$maintenance/vacuum" => $bob_headers => 'json' => {})->status_is(404, 'connection of another user');
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

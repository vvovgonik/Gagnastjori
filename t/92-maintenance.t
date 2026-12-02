# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

use Gagnastjori::Service::Maintenance qw(maintenance_options maintenance_sql reindex_sql rewrite_sql);
use Gagnastjori::Service::DDL::Index;
use Gagnastjori::Service::Notices qw(collect_notices);

# quote_identifier like DBD::Pg, without a database connection
package FakeQuoting { ## no critic (RequireFilenameMatchesPackage) - test double for DBD::Pg
    sub new              ($class)       { return bless {}, $class; }
    sub quote_identifier ($self, $name) { return q{"} . ($name =~ s/"/""/gxr) . q{"}; }
}

my $dbh  = FakeQuoting->new;
my $pg18 = 180_000;

sub sql ($command, $options = {}, $tables = [['public', 'orders']], $columns = undef, $version = $pg18) {
    return maintenance_sql($dbh, $command, $version, $tables, $options, $columns);
}

# The fields of the invalid-input error of a call
sub fields_of ($code) {
    my $ok = eval { $code->(); 1 };
    return if $ok;
    return [sort keys %{$@->fields // {}}];
}

subtest 'options of the server version' => sub {
    my @names = map { $_->{'name'} } @{maintenance_options('vacuum', 140_000)};
    ok !grep({ $_ eq 'process_main' || $_ eq 'buffer_usage_limit'; } @names), 'PostgreSQL 14 has no PROCESS_MAIN and BUFFER_USAGE_LIMIT';
    ok scalar(grep { $_ eq 'process_toast' } @names),                         'but PROCESS_TOAST';
    my %v16 = map { ($_->{'name'} => $_) } @{maintenance_options('vacuum', 160_000)};
    ok $v16{'process_main'} && $v16{'buffer_usage_limit'}, 'PostgreSQL 16 has both';
    ok ${$v16{'truncate'}{'default'}},                     'TRUNCATE defaults to on';
    is_deeply $v16{'index_cleanup'}{'choices'}, [qw(auto on off)], 'INDEX_CLEANUP choices';
    ok !$v16{'full'}{'deprecated'}, 'FULL not deprecated before 19';
    my ($full) = grep { $_->{'name'} eq 'full' } @{maintenance_options('vacuum', 190_000)};
    ok ${$full->{'deprecated'}}, 'FULL deprecated from 19 on';
    is_deeply [map { $_->{'name'} } @{maintenance_options('analyze', $pg18)}], [qw(verbose skip_locked buffer_usage_limit)], 'ANALYZE';
    is_deeply maintenance_options('cluster', $pg18),                           [], 'unknown command';
};

subtest 'statements' => sub {
    is sql('vacuum', {}, []), 'VACUUM',                   'whole database';
    is sql('vacuum'),         'VACUUM "public"."orders"', 'one table';
    is sql('analyze', {}, [['public', 'orders'], ['My Schema', 'a"b']]), 'ANALYZE "public"."orders", "My Schema"."a""b"',
        'several tables, quoted';
    is sql(
        'vacuum', {
            'verbose'      => 1, 'analyze'  => \1, 'skip_locked' => 1, 'index_cleanup' => 'off', 'truncate' => 0, 'process_toast' => 0,
            'process_main' => 0, 'parallel' => 4,  'buffer_usage_limit' => '256kB', 'freeze' => 1, 'disable_page_skipping' => 1,
        },
        ),
        q{VACUUM (FREEZE, VERBOSE, ANALYZE, SKIP_LOCKED, INDEX_CLEANUP OFF, TRUNCATE FALSE, PROCESS_TOAST FALSE, PROCESS_MAIN FALSE, } .
        q{PARALLEL 4, BUFFER_USAGE_LIMIT '256kB', DISABLE_PAGE_SKIPPING) "public"."orders"}, 'all options';
    is sql('vacuum', {'truncate' => 1, 'process_toast' => \1, 'verbose' => 0, 'full' => \0}), 'VACUUM "public"."orders"',
        'defaults are left out';
    is sql('vacuum', {'full' => 1, 'analyze' => 1, 'buffer_usage_limit' => '0'}),
        q{VACUUM (FULL, ANALYZE, BUFFER_USAGE_LIMIT '0') "public"."orders"},
        'FULL with ANALYZE and a buffer limit';
    is sql('analyze', {}, [['public', 'orders']], ['id', 'Total']), 'ANALYZE "public"."orders" ("id", "Total")', 'columns';
    is sql('vacuum', {'analyze' => 1}, [['public', 'orders']], ['id']), 'VACUUM (ANALYZE) "public"."orders" ("id")',
        'VACUUM ANALYZE of columns';
};

subtest 'refused input' => sub {
    is_deeply fields_of(sub { sql('vacuum', {'process_main' => 0}, [], undef, 150_000); }), ['options.process_main'],
        'not on this server version';
    is_deeply fields_of(sub { sql('analyze', {'full' => 1}); }), ['options.full'], 'not an option of ANALYZE';
    is_deeply fields_of(sub {
        sql(
            'vacuum',
            {'full' => 1, $_ => $_ eq 'parallel' ? 2 : $_ eq 'index_cleanup' ? 'on' : $_ eq 'buffer_usage_limit' ? '1MB' : 0},
        );
        }),
        ["options.$_"], "$_ with FULL" for qw(parallel index_cleanup truncate process_toast buffer_usage_limit);
    is_deeply fields_of(sub { sql('vacuum', {'verbose'            => 'yes'}); }),   ['options.verbose'],       'boolean';
    is_deeply fields_of(sub { sql('vacuum', {'index_cleanup'      => 'maybe'}); }), ['options.index_cleanup'], 'choice';
    is_deeply fields_of(sub { sql('vacuum', {'parallel'           => 2000}); }),    ['options.parallel'],      'number range';
    is_deeply fields_of(sub { sql('vacuum', {'buffer_usage_limit' => q{1MB'; DROP TABLE x; --}}); }), ['options.buffer_usage_limit'],
        'size';
    is_deeply fields_of(sub { sql('vacuum', {}, [['public', 'orders']], ['id']); }),              ['columns'], 'columns need ANALYZE';
    is_deeply fields_of(sub { sql('analyze', {}, [['public', 'a'], ['public', 'b']], ['id']); }), ['columns'], 'columns of one table only';
    is_deeply fields_of(sub { sql('analyze', {}, [['public', q{}]]); }), ['tables.name'],                      'empty name';
    is_deeply fields_of(sub { sql('vacuum', []); }),                     ['options'],                          'options must be an object';
};

sub reindex ($kind, $name, $options = {}) { return reindex_sql($dbh, $pg18, $kind, $name, $options); }

subtest 'REINDEX' => sub {
    my %options = map { ($_->{'name'} => $_) } @{maintenance_options('reindex', 140_000, ['pg_default', 'fast'])};
    is_deeply [sort keys %options], [qw(concurrently tablespace verbose)], 'options';
    ok !${$options{'concurrently'}{'default'}} && ${$options{'concurrently'}{'initial'}},
        'CONCURRENTLY: off for the server, proposed by the dialog';
    is_deeply $options{'tablespace'}{'choices'}, ['pg_default', 'fast'], 'tablespaces to choose';

    is reindex('table', ['public', 'orders']), 'REINDEX TABLE "public"."orders"', 'table';
    is reindex('table', ['My Schema', 'a"b'], {'concurrently' => \1, 'verbose' => 1, 'tablespace' => 'Fast Disk'}),
        'REINDEX (TABLESPACE "Fast Disk", VERBOSE) TABLE CONCURRENTLY "My Schema"."a""b"', 'all options, quoted';
    is reindex('schema', 'shop', {'concurrently' => 1, 'tablespace' => q{}, 'verbose' => \0}), 'REINDEX SCHEMA CONCURRENTLY "shop"',
        'schema, empty tablespace';
    is reindex('database', 'my db'), 'REINDEX DATABASE "my db"', 'database';
    is reindex('system', 'my db', {'verbose' => 1}), 'REINDEX (VERBOSE) SYSTEM "my db"', 'system catalogs';

    is_deeply fields_of(sub { reindex('system', 'db', {'concurrently' => 1}); }),    ['options.concurrently'], 'SYSTEM not concurrently';
    is_deeply fields_of(sub { reindex('system', 'db', {'tablespace' => 'fast'}); }), ['options.tablespace'],   'SYSTEM not moved';
    is_deeply fields_of(sub { reindex('index', 'x'); }),                             ['kind'],                 'unknown kind';
    is_deeply fields_of(sub { reindex('table', ['public']); }),                          ['tables'],       'table needs schema and name';
    is_deeply fields_of(sub { reindex('schema', q{}); }),                                ['schema'],       'empty name';
    is_deeply fields_of(sub { reindex('table', ['public', 'orders'], {'full' => 1}); }), ['options.full'], 'not an option of REINDEX';
    is_deeply fields_of(sub { reindex('table', ['public', 'orders'], {'tablespace' => ['x']}); }), ['options.tablespace'],
        'tablespace name';
    is_deeply fields_of(sub { sql('reindex'); }), ['command'], 'not through maintenance_sql';
};

sub rewrite ($options, $version = $pg18) { return rewrite_sql($dbh, $version, ['public', 'orders'], $options); }

subtest 'rewrite: VACUUM FULL, CLUSTER, REPACK' => sub {
    is rewrite({}), 'VACUUM (FULL) "public"."orders"', 'PostgreSQL 14-18 without order: VACUUM FULL';
    is rewrite({'verbose' => 1, 'analyze' => \1}),              'VACUUM (FULL, VERBOSE, ANALYZE) "public"."orders"', 'with options';
    is rewrite({'order' => 'index', 'index' => 'orders_pkey'}), 'CLUSTER "public"."orders" USING "orders_pkey"',     'by an index: CLUSTER';
    is rewrite({'order' => 'index', 'verbose' => 1}, 140_000),  'CLUSTER (VERBOSE) "public"."orders"', 'the clustering index of the table';
    is rewrite({}, 190_000),                                    'REPACK "public"."orders"',            'PostgreSQL 19: REPACK';
    is rewrite({'order' => 'index', 'index' => 'My Index', 'concurrently' => 1, 'analyze' => 1, 'verbose' => \0}, 190_000),
        'REPACK (ANALYZE, CONCURRENTLY) "public"."orders" USING INDEX "My Index"', 'REPACK USING INDEX, CONCURRENTLY';
    is rewrite({'order' => 'index', 'index' => q{}}, 190_000), 'REPACK "public"."orders" USING INDEX', 'REPACK with the clustering index';

    is_deeply fields_of(sub { rewrite({'concurrently' => 1}); }),                ['options.concurrently'], 'CONCURRENTLY only from 19 on';
    is_deeply fields_of(sub { rewrite({'order' => 'index', 'analyze' => 1}); }), ['options.analyze'], 'CLUSTER cannot analyze';
    is_deeply fields_of(sub { rewrite({'order' => 'random'}); }),                ['options.order'],   'order';
    is_deeply fields_of(sub { rewrite({'index' => 'x'}); }),                     ['options.index'],   'index only when ordering by one';
    is_deeply fields_of(sub { rewrite({'full'  => 1}); }),                       ['options.full'],    'no other options';
    my %options = map { ($_->{'name'} => 1) } @{maintenance_options('rewrite', 190_000)};
    ok $options{'concurrently'} && !grep({ $_->{'name'} eq 'concurrently'; } @{maintenance_options('rewrite', $pg18)}),
        'options by server version';
};

subtest 'clustering index' => sub {
    my $target = {'schema' => 'public', 'name' => 'orders_total', 'table' => 'orders'};
    is_deeply [Gagnastjori::Service::DDL::Index->action($dbh, 'cluster_on', $target, {})],
        ['ALTER TABLE "public"."orders" CLUSTER ON "orders_total"'], 'set';
    is_deeply [Gagnastjori::Service::DDL::Index->action($dbh, 'without_cluster', $target, {})],
        ['ALTER TABLE "public"."orders" SET WITHOUT CLUSTER'], 'remove';
    is_deeply fields_of(sub { Gagnastjori::Service::DDL::Index->action($dbh, 'cluster_on', {'schema' => 'public', 'name' => 'x'}, {}); }),
        ['table'], 'needs the table';
};

subtest 'server messages' => sub {
    my @passed;
    local $SIG{'__WARN__'} = sub (@args) { push @passed, @args; };
    my %handle    = ('PrintWarn' => 0);
    my $collector = collect_notices(\%handle);
    ok $collector, 'collecting';
    is $handle{'PrintWarn'}, 1,     'PrintWarn on while collecting';
    is collect_notices({}),  undef, 'one collection at a time';
    warn "INFO:  vacuuming \"shop.orders\"\n";
    warn "WARNUNG:  überspringe \"x\"\n";
    warn "something else\n";
    is_deeply [$collector->()], ['INFO:  vacuuming "shop.orders"', 'WARNUNG:  überspringe "x"'], 'server messages, translated ones too';
    is $handle{'PrintWarn'}, 0, 'PrintWarn as before';
    is_deeply \@passed, ["something else\n"], 'other warnings go to the previous handler';
    warn "INFO:  later\n";
    is scalar @passed, 2, 'after stopping server messages pass too';
    ok collect_notices({}), 'free again';
};

done_testing;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;

use Gagnastjori::Service::Progress qw(autovacuum_places progress_sql progress_entry);

subtest 'views by server version' => sub {
    my $pg18 = progress_sql(180_000);
    like $pg18,   qr/pg_stat_progress_cluster/x, 'up to 18: cluster';
    unlike $pg18, qr/pg_stat_progress_repack/x,  'no repack';
    my $pg19 = progress_sql(190_000);
    like $pg19,   qr/pg_stat_progress_repack/x,  'from 19 on: repack';
    unlike $pg19, qr/pg_stat_progress_cluster/x, 'not cluster as well (it repeats repack)';
    like $pg18,   qr/pg_stat_progress_$_\b/x,    "view of $_" for qw(vacuum analyze create_index);
};

subtest 'VACUUM' => sub {
    my $entry = progress_entry({
            'kind'     => 'vacuum',
            'progress' => {
                'pid' => 42, 'datname' => 'shop', 'phase' => 'scanning heap', 'heap_blks_total' => 200, 'heap_blks_scanned'        => 50,
                'heap_blks_vacuumed' => 0, 'indexes_total' => 3, 'indexes_processed' => 1, 'index_vacuum_count' => 0, 'delay_time' => 12.5,
            },
            'relation'     => 'public.orders',
            'backend_type' => 'autovacuum worker',
            'query'        => 'autovacuum: VACUUM public.orders (to prevent wraparound)',
            'seconds'      => 3.2,
        },
    );
    is $entry->{'command'}, 'VACUUM', 'command';
    is $entry->{'percent'}, 25,       '50 of 200 blocks scanned';
    is $entry->{'unit'},    'blocks', 'unit';
    is_deeply $entry->{'details'}, [['indexes', 1, 3]], 'indexes, no index vacuums yet';
    is $entry->{'started_by'},    'autovacuum_wraparound', 'anti-wraparound vacuum by its query';
    is ${$entry->{'wraparound'}}, 1,                       'highlighted';
    is $entry->{'delay_ms'},      12.5,                    'delay time (PostgreSQL 18+)';
    ok !exists $entry->{'mode'}, 'no mode before PostgreSQL has it';

    my $vacuuming = progress_entry({
            'kind'     => 'vacuum',
            'progress' => {
                'pid'               => 1,   'phase'              => 'vacuuming heap', 'heap_blks_total' => 100,
                'heap_blks_scanned' => 100, 'heap_blks_vacuumed' => 40, 'mode' => 'aggressive', 'started_by' => 'manual',
            },
            'backend_type' => 'autovacuum worker',
        },
    );
    is $vacuuming->{'percent'},    40,           'vacuuming phase: vacuumed blocks';
    is $vacuuming->{'mode'},       'aggressive', 'mode from the view';
    is $vacuuming->{'started_by'}, 'manual',     'started_by from the view wins';
    is progress_entry({
            'kind' => 'vacuum', 'progress' => {'pid' => 2}, 'backend_type' => 'autovacuum worker', 'query' => 'autovacuum: VACUUM t',
        },
        )->{'started_by'},
        'autovacuum', 'plain autovacuum';
    is progress_entry({'kind' => 'vacuum', 'progress' => {'pid' => 3}, 'backend_type' => 'client backend'})->{'started_by'}, 'manual',
        'by a client';
};

subtest 'ANALYZE, CREATE INDEX, CLUSTER, REPACK' => sub {
    my $analyze = progress_entry({
            'kind'     => 'analyze',
            'progress' => {
                'pid'                => 4, 'sample_blks_total' => 30, 'sample_blks_scanned' => 30,
                'child_tables_total' => 2, 'child_tables_done' => 1,  'ext_stats_total'     => 0, 'ext_stats_computed' => 0,
            },
        },
    );
    is $analyze->{'percent'}, 100, 'sample blocks';
    is_deeply $analyze->{'details'}, [['child_tables', 1, 2]], 'child tables, no extended statistics';

    my $index = progress_entry({
            'kind'     => 'create_index',
            'progress' => {
                'pid'          => 5, 'command' => 'CREATE INDEX CONCURRENTLY',
                'phase'        => 'waiting for writers before build', 'blocks_total' => 0, 'tuples_total' => 0, 'lockers_total' => 2,
                'lockers_done' => 0,
            },
            'index' => 'public.orders_x',
        },
    );
    is $index->{'command'}, 'CREATE INDEX CONCURRENTLY', 'command from the view';
    is $index->{'percent'}, undef,                       'nothing to measure yet';
    is_deeply $index->{'details'}, [['lockers', 0, 2]], 'waiting for lockers';
    is progress_entry({'kind' => 'create_index', 'progress' => {'pid' => 6, 'blocks_total' => 0, 'tuples_total' => 10, 'tuples_done' => 5}})
        ->{'unit'},
        'tuples', 'tuples when there are no blocks';

    my $cluster = progress_entry({
            'kind'     => 'cluster',
            'progress' => {
                'pid'               => 7, 'command'             => 'VACUUM FULL', 'heap_blks_total' => 10,
                'heap_blks_scanned' => 5, 'heap_tuples_scanned' => 100, 'heap_tuples_written' => 90, 'index_rebuild_count' => 0,
            },
        },
    );
    is $cluster->{'percent'}, 50, 'heap blocks';
    is_deeply $cluster->{'details'}, [['tuples_scanned', 100, undef], ['tuples_written', 90, undef]], 'tuples';
    my $repack = progress_entry({'kind' => 'repack', 'progress' => {'pid' => 8, 'command' => 'REPACK', 'heap_tuples_inserted' => 5}});
    is_deeply $repack->{'details'}, [['tuples_written', 5, undef]], 'REPACK counts inserted tuples';
};

subtest 'tables named by autovacuum' => sub {
    my $places = sub ($query) {
        return [map { [@{$_}{qw(schema object)}] } autovacuum_places($query)];
    };
    is_deeply $places->($_->[0]), [['hr', $_->[1]]], $_->[0]
        for ['autovacuum: VACUUM hr.staff', 'staff'], ['autovacuum: ANALYZE hr.staff', 'staff'],
        ['autovacuum: VACUUM ANALYZE hr.staff',                 'staff'],
        ['autovacuum: VACUUM hr.staff (to prevent wraparound)', 'staff'], ['autovacuum: VACUUM hr.staff 2024', 'staff 2024'],
        ['autovacuum: BRIN summarize hr.staff_idx 128',         'staff_idx'];
    is_deeply $places->('autovacuum: VACUUM a.b.c'), [['a', 'b.c'], ['a.b', 'c']], 'dots in names: every way to read them';
    is_deeply $places->($_), [[undef, undef]], "unknown form: $_" for 'autovacuum: something new', 'autovacuum: VACUUM staff';
    is_deeply $places->($_), [], 'other queries' for undef, '', 'SELECT 1', 'VACUUM hr.staff';
};

done_testing;

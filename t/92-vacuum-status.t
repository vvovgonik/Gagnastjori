# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

use Gagnastjori::Service::VacuumStatus qw(autovacuum_thresholds table_status parse_reloptions);

# Server settings as pg_settings has them (text)
my %settings = (
    'autovacuum'                            => 'on',
    'track_counts'                          => 'on',
    'autovacuum_vacuum_threshold'           => '50',
    'autovacuum_vacuum_scale_factor'        => '0.2',
    'autovacuum_vacuum_max_threshold'       => '100000000',
    'autovacuum_vacuum_insert_threshold'    => '1000',
    'autovacuum_vacuum_insert_scale_factor' => '0.2',
    'autovacuum_analyze_threshold'          => '50',
    'autovacuum_analyze_scale_factor'       => '0.1',
    'autovacuum_freeze_max_age'             => '200000000',
);
my $pg14 = 140_000;
my $pg18 = 180_000;

# JSON booleans (\1, \0) as 1 and 0
sub plain ($hash) {
    return {map { ($_ => ref $hash->{$_} eq 'SCALAR' ? ${$hash->{$_}} : $hash->{$_}) } keys %{$hash}};
}

sub limits ($relation, $reloptions = {}, $version = $pg18, %changed) {
    return autovacuum_thresholds({%settings, %changed}, $reloptions, $relation, $version);
}

subtest 'global settings' => sub {
    my $limits = limits({'reltuples' => 10_000});
    is $limits->{'vacuum'},  50 + 0.2 * 10_000,   'vacuum: base + scale * reltuples';
    is $limits->{'insert'},  1000 + 0.2 * 10_000, 'insert: base + scale * reltuples';
    is $limits->{'analyze'}, 50 + 0.1 * 10_000,   'analyze';
    ok $limits->{'enabled'}, 'autovacuum on';
    is limits({'reltuples' => -1})->{'vacuum'}, 50, 'reltuples -1 (never vacuumed) counts as 0';
    ok !limits({}, {}, $pg18, 'autovacuum' => 'off')->{'enabled'}, 'autovacuum off globally';
};

subtest 'storage parameters of the table' => sub {
    my $reloptions = parse_reloptions(
        [
            'autovacuum_vacuum_scale_factor=0.01', 'autovacuum_analyze_threshold=500', 'fillfactor=90', 'autovacuum_enabled=false',
        ],
    );
    is $reloptions->{'fillfactor'}, 90, 'parsed';
    my $limits = limits({'reltuples' => 10_000}, $reloptions);
    is $limits->{'vacuum'},  50 + 0.01 * 10_000, 'table scale factor wins';
    is $limits->{'analyze'}, 500 + 0.1 * 10_000, 'table base threshold wins';
    ok !$limits->{'enabled'}, 'autovacuum_enabled=false';
    is limits({}, {'autovacuum_vacuum_insert_threshold' => '-1'})->{'insert'},                undef,       'insert vacuum switched off';
    is limits({}, {'autovacuum_freeze_max_age'          => '100000'})->{'freeze_max_age'},    100_000,     'lower freeze age counts';
    is limits({}, {'autovacuum_freeze_max_age'          => '900000000'})->{'freeze_max_age'}, 200_000_000, 'higher one does not';
};

subtest 'maximum threshold and frozen pages (PostgreSQL 18)' => sub {
    my $big = {'reltuples' => 1e10, 'relpages' => 1000, 'relallfrozen' => 750};
    is limits($big)->{'vacuum'},                                                100_000_000, 'capped by autovacuum_vacuum_max_threshold';
    is limits($big, {'autovacuum_vacuum_max_threshold' => '5000'})->{'vacuum'}, 5000,        'table maximum';
    is limits($big, {}, $pg18, 'autovacuum_vacuum_max_threshold' => '-1')->{'vacuum'}, 50 + 0.2 * 1e10, '-1: no maximum';
    is limits($big, {}, $pg14)->{'vacuum'},                                            50 + 0.2 * 1e10, 'no maximum before 18';
    my $table = {'reltuples' => 10_000, 'relpages' => 100, 'relallfrozen' => 75};
    is limits($table)->{'insert'},                             1000 + 0.2 * 10_000 * 0.25, 'insert threshold * share of unfrozen pages';
    is limits($table, {}, $pg14)->{'insert'},                  1000 + 0.2 * 10_000,        'not before 18';
    is limits({%{$table}, 'relallfrozen' => 500})->{'insert'}, 1000,                       'more frozen than pages: all frozen';
};

subtest 'status and hints' => sub {
    my $row = {
        'schema'      => 'shop', 'name' => 'orders', 'kind' => 'table', 'reltuples' => 10_000, 'relpages' => 100, 'reloptions' => undef,
        'n_live_tup'  => 8000,   'n_dead_tup'      => 2500, 'n_ins_since_vacuum'                  => 10,    'n_mod_since_analyze' => 1051,
        'last_vacuum' => undef,  'last_autovacuum' => '2026-11-29T10:00:00+01:00', 'last_analyze' => undef, 'last_autoanalyze'    => undef,
        'xid_age'     => 1000,
    };
    my $status = table_status(\%settings, $row, $pg18);
    is_deeply plain($status->{'due'}), {'vacuum' => 1, 'insert' => 0, 'analyze' => 1, 'wraparound' => 0},
        'due: 2500 > 2050 dead, 1051 > 1050 changes';
    is_deeply plain($status->{'autovacuum'}),
        {'enabled' => 1, 'vacuum' => 2050, 'insert' => 3000, 'analyze' => 1050, 'freeze_max_age' => 200_000_000}, 'thresholds';
    is_deeply $status->{'hints'}, ['never_analyzed', 'many_dead'], 'hints';
    is ${table_status(\%settings, {%{$row}, 'n_mod_since_analyze' => 1050}, $pg18)->{'due'}{'analyze'}}, 0, 'must exceed the threshold';

    my $partitioned = table_status(\%settings, {%{$row}, 'kind' => 'partitioned_table', 'n_dead_tup' => undef, 'xid_age' => undef}, $pg18);
    is_deeply $partitioned->{'hints'}, ['not_processed', 'never_analyzed'], 'partitioned: autovacuum never analyzes it';
    is $partitioned->{'autovacuum'}{'analyze'},    undef, 'no autoanalyze threshold';
    is ${$partitioned->{'autovacuum'}{'enabled'}}, 0,     'not processed';
    is_deeply table_status(\%settings, {%{$row}, 'kind' => 'foreign_table'}, $pg18)->{'hints'}[0], 'not_processed', 'foreign table';

    my $off =
        table_status(\%settings, {%{$row}, 'reloptions' => ['autovacuum_enabled=off'], 'n_dead_tup' => 0, 'last_analyze' => 'x'}, $pg18);
    is_deeply $off->{'hints'}, ['autovacuum_off'], 'autovacuum off for the table';
    is_deeply table_status(
        {%settings, 'autovacuum' => 'off', 'track_counts' => 'off'},
        {%{$row},   'n_dead_tup' => 0,     'last_analyze' => 'x'}, $pg18,
        )->{'hints'},
        ['track_counts_off', 'autovacuum_global_off'], 'server settings';
    my $old = table_status(\%settings, {%{$row}, 'xid_age' => 300_000_000, 'n_dead_tup' => 0, 'last_analyze' => 'x'}, $pg18);
    ok ${$old->{'due'}{'wraparound'}}, 'older than autovacuum_freeze_max_age';
    is_deeply $old->{'hints'}, ['wraparound'], 'wraparound hint';
    is_deeply table_status(
        \%settings, {%{$row}, 'kind' => 'table', 'last_autovacuum' => undef, 'n_dead_tup' => 0, 'last_analyze' => 'x'},
        $pg18,
        )->{'hints'},
        ['never_vacuumed'], 'never vacuumed';
};

done_testing;

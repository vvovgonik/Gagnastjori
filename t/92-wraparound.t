# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

use Gagnastjori::Service::Wraparound qw(wraparound_state worst_level $WRAP_LIMIT);

my %settings = (
    'autovacuum_freeze_max_age'           => '200000000',
    'autovacuum_multixact_freeze_max_age' => '400000000',
    'vacuum_failsafe_age'                 => '1600000000',
    'vacuum_multixact_failsafe_age'       => '1600000000',
);

sub level ($age, $kind = 'xid', %changed) { return wraparound_state($age, {%settings, %changed}, $kind)->{'level'}; }

subtest 'levels of transaction IDs' => sub {
    is $WRAP_LIMIT,                         2_147_483_647, 'wraparound point';
    is level(1000),                         'normal',      'young';
    is level(200_000_000),                  'normal',      'at autovacuum_freeze_max_age';
    is level(200_000_001),                  'forced',      'above: anti-wraparound autovacuum';
    is level(1_600_000_001),                'failsafe',    'above vacuum_failsafe_age';
    is level($WRAP_LIMIT - 40_000_000),     'failsafe',    '40 million left: not yet';
    is level($WRAP_LIMIT - 39_999_999),     'warning',     'fewer than 40 million left: PostgreSQL warns';
    is level($WRAP_LIMIT - 2_999_999),      'critical',    'fewer than 3 million left: no new IDs';
    is wraparound_state(undef, \%settings), undef,         'no age';
};

subtest 'thresholds' => sub {
    my $state = wraparound_state(1_073_741_824, \%settings);
    is_deeply $state->{'thresholds'},
        {'forced' => 200_000_000, 'failsafe' => 1_600_000_000, 'warning' => 2_107_483_647, 'critical' => 2_144_483_647}, 'thresholds';
    is $state->{'remaining'}, $WRAP_LIMIT - 1_073_741_824, 'remaining';
    cmp_ok abs($state->{'share'} - 0.5), '<', 0.001, 'half way';
    is wraparound_state(1, {%settings, 'vacuum_failsafe_age' => '100000000'})->{'thresholds'}{'failsafe'}, 210_000_000,
        'failsafe at least 105 % of autovacuum_freeze_max_age';
    is level(205_000_000, 'xid', 'vacuum_failsafe_age' => '100000000'), 'forced', 'so not failsafe below that';
};

subtest 'MultiXact IDs' => sub {
    is level(300_000_000, 'mxid'),                                                    'normal',   'own freeze max age (400 million)';
    is level(400_000_001, 'mxid'),                                                    'forced',   'above it';
    is level(1_600_000_001, 'mxid', 'vacuum_multixact_failsafe_age' => '1600000000'), 'failsafe', 'own failsafe age';
    is level($WRAP_LIMIT - 1_000_000, 'mxid'),                                        'critical', 'critical';
};

subtest 'worst level' => sub {
    is worst_level(),                                       'normal',  'none';
    is worst_level('forced', undef, 'warning', 'failsafe'), 'warning', 'most severe';
};

done_testing;

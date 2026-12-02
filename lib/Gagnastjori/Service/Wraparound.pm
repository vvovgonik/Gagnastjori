package Gagnastjori::Service::Wraparound;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

our @EXPORT_OK = qw(wraparound_state worst_level @LEVELS @WRAPAROUND_SETTINGS $WRAP_LIMIT);

# Transaction ID and MultiXact ID wraparound (PostgreSQL chapter "Routine
# Vacuuming", "Preventing Transaction ID Wraparound Failures"): an age of
# about 2^31 is the wraparound point. Levels of an age (datfrozenxid,
# relfrozenxid, datminmxid ...), from harmless to severe:
#
#   normal    up to autovacuum_(multixact_)freeze_max_age
#   forced    above it: autovacuum vacuums the table even when switched off
#   failsafe  above vacuum_(multixact_)failsafe_age (at least 105 % of the
#             freeze max age): VACUUM skips index cleanup and cost delays
#   warning   less than 40 million IDs left: PostgreSQL warns on every
#             new ID
#   critical  less than 3 million left: PostgreSQL assigns no new IDs
#             (no writes; for MultiXacts no row locks that need one)
#
#   wraparound_state($age, \%settings, 'xid' | 'mxid')
#   → {age, level, remaining, share (0..1 of the wraparound point),
#      thresholds: {forced, failsafe, warning, critical}} (ages)

our @LEVELS = qw(normal forced failsafe warning critical);

our @WRAPAROUND_SETTINGS = qw(
    autovacuum_freeze_max_age autovacuum_multixact_freeze_max_age
    vacuum_failsafe_age vacuum_multixact_failsafe_age
);

our $WRAP_LIMIT = 2**31 - 1; # MaxTransactionId >> 1: oldest ID to wraparound point

my $WARN_REMAINING  = 40_000_000;
my $STOP_REMAINING  = 3_000_000;
my $FAILSAFE_FACTOR = 1.05;

my %SETTING = (
    'xid'  => ['autovacuum_freeze_max_age',           'vacuum_failsafe_age'],
    'mxid' => ['autovacuum_multixact_freeze_max_age', 'vacuum_multixact_failsafe_age'],
);

my %RANK = map { ($LEVELS[$_] => $_) } 0 .. $#LEVELS;

sub wraparound_state ($age, $settings, $kind = 'xid') {
    return if !defined $age;
    my ($freeze_name, $failsafe_name) = @{$SETTING{$kind} // $SETTING{'xid'}};
    my $freeze   = $settings->{$freeze_name}   // 0;
    my $failsafe = $settings->{$failsafe_name} // $WRAP_LIMIT;
    $failsafe = $freeze * $FAILSAFE_FACTOR if $failsafe < $freeze * $FAILSAFE_FACTOR;
    my %thresholds = (
        'forced'   => $freeze + 0,
        'failsafe' => int($failsafe),
        'warning'  => $WRAP_LIMIT - $WARN_REMAINING,
        'critical' => $WRAP_LIMIT - $STOP_REMAINING,
    );
    my $level = 'normal';
    for my $candidate (qw(forced failsafe warning critical)) {
        $level = $candidate if $age > $thresholds{$candidate};
    }
    return {
        'age'        => $age + 0,
        'level'      => $level,
        'remaining'  => $WRAP_LIMIT - $age,
        'share'      => $age / $WRAP_LIMIT,
        'thresholds' => \%thresholds,
    };
}

# The more severe of some levels (undef ignored)
sub worst_level (@levels) {
    my $worst = 'normal';
    for my $level (grep { defined } @levels) {
        $worst = $level if $RANK{$level} > $RANK{$worst};
    }
    return $worst;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Wraparound - Levels of transaction ID and MultiXact ID ages

=cut

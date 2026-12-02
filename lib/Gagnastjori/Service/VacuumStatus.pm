package Gagnastjori::Service::VacuumStatus;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

our @EXPORT_OK = qw(autovacuum_thresholds table_status parse_reloptions @SETTINGS);

# Vacuum/analyze status of a table and when autovacuum processes it next
# (PostgreSQL chapter "Routine Vacuuming", "The Autovacuum Daemon"; as in
# relation_needs_vacanalyze() of autovacuum.c):
#
#   vacuum threshold  = vacuum base threshold + vacuum scale factor * reltuples
#                       (from PostgreSQL 18 at most autovacuum_vacuum_max_threshold,
#                       -1: no maximum)
#   insert threshold  = insert base threshold + insert scale factor * reltuples
#                       (from PostgreSQL 18 * the share of pages not all-frozen,
#                       1 - relallfrozen / relpages; base threshold -1: off)
#   analyze threshold = analyze base threshold + analyze scale factor * reltuples
#
# Autovacuum vacuums when n_dead_tup or n_ins_since_vacuum exceeds its
# threshold and analyzes when n_mod_since_analyze exceeds it. Storage
# parameters of the table (pg_class.reloptions) replace the server settings;
# autovacuum_freeze_max_age of a table only counts when it is lower. A
# reltuples of -1 (never vacuumed or analyzed) counts as 0. Partitioned and
# foreign tables are never processed by autovacuum.
#
#   autovacuum_thresholds(\%settings, \%reloptions, \%relation, $server_version)
#   → {enabled, vacuum, insert (undef: off), analyze, freeze_max_age}
#     (thresholds unrounded; autovacuum acts when a counter exceeds them)
#   table_status(\%settings, \%row, $server_version)
#   → the row with thresholds, due flags and hints

our @SETTINGS = qw(
    autovacuum track_counts
    autovacuum_vacuum_threshold autovacuum_vacuum_scale_factor autovacuum_vacuum_max_threshold
    autovacuum_vacuum_insert_threshold autovacuum_vacuum_insert_scale_factor
    autovacuum_analyze_threshold autovacuum_analyze_scale_factor
    autovacuum_freeze_max_age
);

my $MAX_THRESHOLD_VERSION = 180_000; # autovacuum_vacuum_max_threshold, relallfrozen
my $MANY_DEAD_SHARE       = 0.2;     # hint "many dead rows" from this share of dead rows
my $MANY_DEAD_MIN         = 1000;    # ... and at least this many

# Relations autovacuum never processes
my %NOT_PROCESSED = ('partitioned_table' => 1, 'foreign_table' => 1);

# "name=value" entries of pg_class.reloptions (without the toast. ones)
sub parse_reloptions ($reloptions) {
    my %options;
    for my $entry (@{$reloptions // []}) {
        my ($name, $value) = split m/=/x, $entry, 2;
        $options{$name} = $value if defined $value;
    }
    return \%options;
}

sub autovacuum_thresholds ($settings, $reloptions, $relation, $server_version) {
    my $value  = sub ($name) { return $reloptions->{$name} // $settings->{$name}; };
    my $tuples = $relation->{'reltuples'} // 0;
    $tuples = 0 if $tuples < 0;

    my $vacuum = $value->('autovacuum_vacuum_threshold') + $value->('autovacuum_vacuum_scale_factor') * $tuples;
    if ($server_version >= $MAX_THRESHOLD_VERSION) {
        my $max = $value->('autovacuum_vacuum_max_threshold') // -1;
        $vacuum = $max if $max >= 0 && $vacuum > $max;
    }

    my $insert;
    my $insert_base = $value->('autovacuum_vacuum_insert_threshold') // -1;
    if ($insert_base >= 0) {
        my $unfrozen = 1;
        if ($server_version >= $MAX_THRESHOLD_VERSION) {
            my ($pages, $frozen) = map { $relation->{$_} // 0 } qw(relpages relallfrozen);
            $frozen   = $pages               if $frozen > $pages;
            $unfrozen = 1 - $frozen / $pages if $pages > 0 && $frozen > 0;
        }
        $insert = $insert_base + $value->('autovacuum_vacuum_insert_scale_factor') * $tuples * $unfrozen;
    }

    my $analyze = $value->('autovacuum_analyze_threshold') + $value->('autovacuum_analyze_scale_factor') * $tuples;

    my $freeze_max_age = $settings->{'autovacuum_freeze_max_age'};
    my $own_freeze     = $reloptions->{'autovacuum_freeze_max_age'};
    $freeze_max_age = $own_freeze if defined $own_freeze && $own_freeze < $freeze_max_age;

    return {
        'enabled'        => _on($settings->{'autovacuum'}) && _on($reloptions->{'autovacuum_enabled'} // 'on'),
        'vacuum'         => $vacuum,
        'insert'         => $insert,
        'analyze'        => $analyze,
        'freeze_max_age' => $freeze_max_age + 0,
    };
}

# The row of a table (kind, reltuples, relpages, relallfrozen, reloptions,
# xid_age and the counters of pg_stat_all_tables) with
#   autovacuum: {enabled, vacuum, insert, analyze, freeze_max_age} - rounded
#     thresholds, insert undef when off, analyze undef when never analyzed
#   due: {vacuum, insert, analyze, wraparound} - autovacuum would process it
#   hints: [autovacuum_off, autovacuum_global_off, not_processed,
#           never_analyzed, never_vacuumed, many_dead, track_counts_off, wraparound]
sub table_status ($settings, $row, $server_version) {
    my $reloptions = parse_reloptions($row->{'reloptions'});
    my $limits     = autovacuum_thresholds($settings, $reloptions, $row, $server_version);
    my $processed  = !$NOT_PROCESSED{$row->{'kind'}};
    $limits->{'analyze'} = undef if !$processed;
    my ($dead, $live, $inserted, $modified) = map { $row->{$_} } qw(n_dead_tup n_live_tup n_ins_since_vacuum n_mod_since_analyze);

    my %due;
    if ($processed) {
        $due{'vacuum'}     = defined $dead               && $dead > $limits->{'vacuum'};
        $due{'insert'}     = defined $limits->{'insert'} && defined $inserted && $inserted > $limits->{'insert'};
        $due{'analyze'}    = defined $modified           && $modified > $limits->{'analyze'};
        $due{'wraparound'} = defined $row->{'xid_age'}   && $row->{'xid_age'} > $limits->{'freeze_max_age'};
    }

    my @hints;
    push @hints, 'track_counts_off' if !_on($settings->{'track_counts'});
    if (!$processed) {
        push @hints, 'not_processed';
    } elsif (!_on($settings->{'autovacuum'})) {
        push @hints, 'autovacuum_global_off';
    } elsif (!_on($reloptions->{'autovacuum_enabled'} // 'on')) {
        push @hints, 'autovacuum_off';
    }
    push @hints, 'never_analyzed' if !$row->{'last_analyze'} && !$row->{'last_autoanalyze'};
    push @hints, 'never_vacuumed'
        if $processed && $row->{'kind'} ne 'materialized_view' && !$row->{'last_vacuum'} && !$row->{'last_autovacuum'};
    push @hints, 'many_dead'  if defined $dead && $dead >= $MANY_DEAD_MIN && $dead >= $MANY_DEAD_SHARE * (($live // 0) + $dead);
    push @hints, 'wraparound' if $due{'wraparound'};

    my %shown = map { ($_ => defined $limits->{$_} ? _round($limits->{$_}) : undef) } qw(vacuum insert analyze);
    return {
        %{$row},
        'reloptions' => $reloptions,
        'autovacuum' => {
            %shown,
            'enabled'        => $limits->{'enabled'} && $processed ? \1 : \0,
            'freeze_max_age' => $limits->{'freeze_max_age'},
        },
        'due'   => {map { ($_ => $due{$_} ? \1 : \0) } qw(vacuum insert analyze wraparound)},
        'hints' => \@hints,
    };
}

sub _on ($value) { return defined $value && $value =~ m/\A(?:on|true|yes|1|t)\z/ix ? 1 : 0; }

sub _round ($value) { return int($value + 0.5); } ## no critic (ProhibitMagicNumbers) - round half up

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::VacuumStatus - Autovacuum thresholds and maintenance hints of tables

=cut

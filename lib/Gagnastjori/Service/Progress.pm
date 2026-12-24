package Gagnastjori::Service::Progress;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

our @EXPORT_OK = qw(autovacuum_places progress_sql progress_entry);

# Running maintenance of the whole server (PostgreSQL chapter "Progress
# Reporting"): VACUUM, ANALYZE, CREATE INDEX / REINDEX, CLUSTER / VACUUM FULL
# and, from PostgreSQL 19 on, REPACK - from the monitor's connection.
#
#   progress_sql($server_version) → one query over the progress views; each
#     row: kind, progress (to_jsonb of the view row - its columns differ
#     between versions), the session (pg_stat_activity) and the names of
#     relation and index where they live in the monitor's own database
#   autovacuum_places($query) → tables an autovacuum worker names
#   progress_entry($row) → {pid, kind, command, phase, percent, done, total,
#     unit, details, started_by, wraparound, mode?, delay_ms?, ...}
#
# started_by comes from the view where PostgreSQL has it, else from the
# session: an autovacuum worker whose query ends with "(to prevent
# wraparound)" runs an anti-wraparound vacuum.

my $REPACK_VERSION = 190_000;

# kind => [view, command (fixed or from the view), index column]
my %VIEWS = (
    'vacuum'       => ['pg_stat_progress_vacuum',       'VACUUM',  undef],
    'analyze'      => ['pg_stat_progress_analyze',      'ANALYZE', undef],
    'create_index' => ['pg_stat_progress_create_index', undef,     'index_relid'],
    'cluster'      => ['pg_stat_progress_cluster',      undef,     'cluster_index_relid'],
    'repack'       => ['pg_stat_progress_repack',       undef,     'repack_index_relid'],
);

sub progress_sql ($server_version) {

    # from 19 on pg_stat_progress_cluster only repeats what pg_stat_progress_repack reports
    my @kinds = ('vacuum', 'analyze', 'create_index', ($server_version >= $REPACK_VERSION ? 'repack' : 'cluster'));
    my $parts = join "\n   UNION ALL\n", map { _part($_) } @kinds;
    return <<~"SQL";
      WITH progress AS (
      $parts
      )
      SELECT p.kind, p.progress,
             CASE WHEN p.datid = here.oid THEN (p.progress ->> 'relid')::oid::pg_catalog.regclass::text END AS relation,
             n.nspname AS relation_schema, c.relname AS relation_name,
             CASE WHEN p.datid = here.oid AND p.index_oid IS NOT NULL AND p.index_oid <> 0
                  THEN p.index_oid::pg_catalog.regclass::text END AS index,
             a.usename AS username, a.application_name, a.backend_type, a.query,
             EXTRACT(EPOCH FROM (now() - a.query_start))::float8 AS seconds
        FROM progress p
        CROSS JOIN (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) here
        LEFT JOIN pg_catalog.pg_stat_activity a ON a.pid = p.pid
        LEFT JOIN pg_catalog.pg_class c ON p.datid = here.oid AND c.oid = (p.progress ->> 'relid')::oid
        LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
       ORDER BY a.query_start NULLS LAST, p.pid
      SQL
}

sub _part ($kind) {
    my ($view, undef, $index) = @{$VIEWS{$kind}};
    my $index_oid = defined $index ? "(to_jsonb(v) ->> '$index')::oid" : 'NULL::oid';
    return "  SELECT '$kind'::text AS kind, v.pid, v.datid, to_jsonb(v) AS progress, $index_oid AS index_oid FROM pg_catalog.$view v";
}

# Places ({schema, object}) of the table or index an autovacuum worker names
# in its query ("autovacuum: VACUUM s.t (to prevent wraparound)"). The names
# are not quoted: with several dots every way to read them, without a known
# form one without schema and object. Nothing for other queries.
sub autovacuum_places ($query) {
    my ($work) = ($query // q{}) =~ m/\Aautovacuum:\s(.*)\z/xs or return;
    $work =~ s/\s\(to\sprevent\swraparound\)\z//x;
    $work =~ s/\A(BRIN\ssummarize\s.+)\s\d+\z/$1/xs; # the block number
    my ($name) = $work =~ m/\A(?:VACUUM\sANALYZE|VACUUM|ANALYZE|BRIN\ssummarize)\s(.+)\z/xs;
    my @parts  = split m/[.]/x, $name // q{}, -1;
    my @places = map { +{'schema' => join(q{.}, @parts[0 .. $_ - 1]), 'object' => join(q{.}, @parts[$_ .. $#parts])} } 1 .. $#parts;
    return @places ? @places : {'schema' => undef, 'object' => undef};
}

sub progress_entry ($row) {
    my $kind     = $row->{'kind'};
    my $progress = $row->{'progress'} // {};
    my ($done, $total, $unit, @details) = _measure($kind, $progress);
    my $started_by = $progress->{'started_by'} // _started_by($row);
    my %entry      = (
        'pid'         => $progress->{'pid'} + 0,
        'kind'        => $kind,
        'command'     => $progress->{'command'} // $VIEWS{$kind}[1],
        'phase'       => $progress->{'phase'},
        'datname'     => $progress->{'datname'},
        'relation'    => $row->{'relation'},
        'index'       => $row->{'index'},
        'done'        => $done,
        'total'       => $total,
        'unit'        => $unit,
        'percent'     => defined $total && $total > 0 ? sprintf('%.1f', 100 * $done / $total) + 0 : undef,
        'details'     => \@details,
        'started_by'  => $started_by,
        'wraparound'  => $started_by eq 'autovacuum_wraparound' ? \1 : \0,
        'username'    => $row->{'username'},
        'application' => $row->{'application_name'},
        'query'       => $row->{'query'},
        'seconds'     => defined $row->{'seconds'} ? $row->{'seconds'} + 0 : undef,
    );
    $entry{'mode'}     = $progress->{'mode'}           if defined $progress->{'mode'};
    $entry{'delay_ms'} = $progress->{'delay_time'} + 0 if defined $progress->{'delay_time'};
    return \%entry;
}

# (done, total, unit, further [label, done, total]) of a progress row
sub _measure ($kind, $view) {
    my $number = sub ($name) { return defined $view->{$name} ? $view->{$name} + 0 : undef; };
    if ($kind eq 'vacuum') {
        my $scanned = ($view->{'phase'} // q{}) eq 'vacuuming heap' ? 'heap_blks_vacuumed' : 'heap_blks_scanned';
        return (
            $number->($scanned), $number->('heap_blks_total'), 'blocks',
            _detail('indexes',       $number->('indexes_processed'),  $number->('indexes_total')),
            _detail('index_vacuums', $number->('index_vacuum_count'), undef),
        );
    }
    if ($kind eq 'analyze') {
        return (
            $number->('sample_blks_scanned'), $number->('sample_blks_total'), 'blocks',
            _detail('child_tables',        $number->('child_tables_done'),  $number->('child_tables_total')),
            _detail('extended_statistics', $number->('ext_stats_computed'), $number->('ext_stats_total')),
        );
    }
    if ($kind eq 'create_index') {
        my @extra = (
            _detail('lockers',    $number->('lockers_done'),    $number->('lockers_total')),
            _detail('partitions', $number->('partitions_done'), $number->('partitions_total')),
        );
        return ($number->('blocks_done'), $number->('blocks_total'), 'blocks', @extra) if ($number->('blocks_total') // 0) > 0;
        return ($number->('tuples_done'), $number->('tuples_total'), 'tuples', @extra);
    }

    # cluster / repack: blocks while scanning the heap sequentially, else tuples only
    return (
        $number->('heap_blks_scanned'), $number->('heap_blks_total'), 'blocks',
        _detail('tuples_scanned',  $number->('heap_tuples_scanned'),                                      undef),
        _detail('tuples_written',  $number->('heap_tuples_written') // $number->('heap_tuples_inserted'), undef),
        _detail('indexes_rebuilt', $number->('index_rebuild_count'),                                      undef),
    );
}

# [label, done, total] when there is something to tell
sub _detail ($label, $done, $total) {
    return if !defined $done || (defined $total ? $total == 0 : $done == 0);
    return [$label, $done, $total];
}

sub _started_by ($row) {
    return 'manual' if ($row->{'backend_type'} // q{}) ne 'autovacuum worker';
    return ($row->{'query'} // q{}) =~ m/\(to\ prevent\ wraparound\)\s*\z/x ? 'autovacuum_wraparound' : 'autovacuum';
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Progress - Running VACUUM, ANALYZE, CREATE INDEX, CLUSTER and REPACK of a server

=cut

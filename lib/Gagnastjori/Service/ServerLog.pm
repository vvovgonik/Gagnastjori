package Gagnastjori::Service::ServerLog;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);
use Encode   qw(decode FB_DEFAULT);

our @EXPORT_OK = qw(read_range chunk_lines log_hints valid_log_name log_format @LOG_SETTINGS);

# Server log files (PostgreSQL chapter "Log File Maintenance"), read block
# by block with pg_read_binary_file:
#
#   read_range($size, $offset, $length, $max)
#   → ($offset, $length) of the block: without offset the end of the file
#     (tail), the length at most $max
#   chunk_lines($bytes, $offset, $size)
#   → {text, start, end}: whole lines only - a partial first line (offset > 0)
#     and a partial last line (before the end of the file) are cut off, so the
#     next block starts at a line; invalid UTF-8 becomes U+FFFD. Older text
#     ends at start, newer text begins at end.
#   log_hints(\%settings) → [codes] about the logging configuration
#   valid_log_name($name) → true for a plain file name of the log directory
#   log_format($name) → 'csv' | 'json' | 'text' (by the extension PostgreSQL uses)

our @LOG_SETTINGS = qw(
    logging_collector log_destination log_directory log_filename log_file_mode
    log_rotation_age log_rotation_size log_truncate_on_rotation
    log_min_messages log_min_error_statement log_min_duration_statement log_statement
    log_autovacuum_min_duration log_checkpoints log_connections log_disconnections log_lock_waits
    log_line_prefix lc_messages
);

my $NEWLINE           = "\n";
my @FILE_DESTINATIONS = qw(stderr csvlog jsonlog); # written to files by the collector

sub read_range ($size, $offset, $length, $max) {
    $length = $max            if !defined $length || $length > $max || $length < 1;
    $offset = $size - $length if !defined $offset;
    $offset = 0               if $offset < 0;
    $offset = $size           if $offset > $size;
    $length = $size - $offset if $offset + $length > $size;
    return ($offset, $length);
}

sub chunk_lines ($bytes, $offset, $size) {
    my $start = $offset;
    my $end   = $offset + length $bytes;
    if ($offset > 0) {
        my $first = index $bytes, $NEWLINE;
        if ($first < 0) {

            # no line end in the block (a line longer than the block):
            # nothing whole, but the range is used up in both directions
            return {'text' => q{}, 'start' => $offset, 'end' => $end};
        }
        $start += $first + 1;
        $bytes = substr $bytes, $first + 1;
    }
    if ($end < $size) {
        my $line_end = rindex $bytes, $NEWLINE;
        my $cut      = $line_end < 0 ? length $bytes : length($bytes) - $line_end - 1;
        $end -= $cut;
        $bytes = $line_end < 0 ? q{} : substr $bytes, 0, $line_end + 1;
    }
    return {'text' => decode('UTF-8', $bytes, FB_DEFAULT), 'start' => $start, 'end' => $end};
}

sub log_hints ($settings) {
    my $is_on        = sub ($name) { return ($settings->{$name} // q{}) eq 'on'; };
    my %destinations = map { ($_ => 1) } split m/\s*,\s*/x, $settings->{'log_destination'} // 'stderr';
    my @hints        = qw(sensitive);
    if (!$is_on->('logging_collector')) {
        push @hints, 'no_collector';
    } else {
        push @hints, 'no_rotation' if ($settings->{'log_rotation_age'} // 0) == 0 && ($settings->{'log_rotation_size'} // 0) == 0;
        push @hints, 'not_deleted';
    }
    push @hints, 'other_destination' if !grep { $destinations{$_} } @FILE_DESTINATIONS;
    push @hints, 'all_statements'
        if ($settings->{'log_min_duration_statement'} // -1) == 0 || ($settings->{'log_statement'} // 'none') =~ m/\A(?:all|mod)\z/x;
    return \@hints;
}

sub valid_log_name ($name) {
    return defined $name && !ref $name && $name =~ m/\A[A-Za-z0-9_.\-]{1,255}\z/x && $name !~ m/\A\.\.?\z/x;
}

sub log_format ($name) {
    return 'csv'  if $name =~ m/\.csv\z/x;
    return 'json' if $name =~ m/\.json\z/x;
    return 'text';
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::ServerLog - Blocks of server log files and hints about the log configuration

=cut

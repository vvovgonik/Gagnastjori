package Gagnastjori::Service::Maintenance;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

use Gagnastjori::Service::DDL::Util qw(check_name invalid);

our @EXPORT_OK = qw(maintenance_options maintenance_sql reindex_sql rewrite_sql @COMMANDS @REINDEX_KINDS);

# VACUUM, ANALYZE and REINDEX (routine maintenance, see the PostgreSQL
# chapter "Routine Database Maintenance Tasks"):
#
#   maintenance_options($command, $server_version, $tablespaces?)
#   → [{name, type: bool|choice|integer|size|name, choices?, min?, max?,
#       default?, initial?, deprecated?}]
#     the options this server version knows (PostgreSQL 14 or later);
#     default: what the server does without the option, initial: what the
#     dialog proposes
#   maintenance_sql($dbh, $command, $server_version, $tables, $options, $columns)
#   → one statement: VACUUM (...) / ANALYZE (...) for the tables
#     ([[schema, name], ...]; none: all tables of the database the user may
#     maintain), optionally for some columns of a single table
#   reindex_sql($dbh, $server_version, $kind, $name, $options)
#   → REINDEX (...) TABLE|SCHEMA|DATABASE|SYSTEM [CONCURRENTLY] name
#     (name: [schema, table] for a table, else the schema or database name)
#   rewrite_sql($dbh, $server_version, [schema, table], $options)
#   → the statement that rewrites one table (options: order none|index,
#     index?, verbose?, analyze?, concurrently?): up to PostgreSQL 18
#     VACUUM (FULL ...) or CLUSTER ... USING index, from 19 on REPACK (...)
#     [USING INDEX [index]] - VACUUM FULL is deprecated there and CLUSTER
#     its old spelling; without an index name the table's clustering index
#
# Options are given as {name => value}; booleans that default to true
# (process_main, process_toast, truncate) are written when false, the others
# when true. Identifiers are quoted, values come from whitelists.

our @COMMANDS      = qw(vacuum analyze reindex rewrite);
our @REINDEX_KINDS = qw(table schema database system);

my $MAX_PARALLEL = 1024;
my $MIN_VERSION  = 140_000;

# [name, type, first server version, extra]
my %OPTIONS = (
    'vacuum' => [
        ['full',                  'bool',    $MIN_VERSION],
        ['freeze',                'bool',    $MIN_VERSION],
        ['verbose',               'bool',    $MIN_VERSION],
        ['analyze',               'bool',    $MIN_VERSION],
        ['skip_locked',           'bool',    $MIN_VERSION],
        ['index_cleanup',         'choice',  $MIN_VERSION, {'choices' => [qw(auto on off)]}],
        ['truncate',              'bool',    $MIN_VERSION, {'default' => 1}],
        ['process_toast',         'bool',    $MIN_VERSION, {'default' => 1}],
        ['process_main',          'bool',    160_000,      {'default' => 1}],
        ['parallel',              'integer', $MIN_VERSION, {'min'     => 0, 'max' => $MAX_PARALLEL}],
        ['buffer_usage_limit',    'size',    160_000],
        ['disable_page_skipping', 'bool',    $MIN_VERSION],
    ],
    'analyze' => [
        ['verbose',            'bool', $MIN_VERSION],
        ['skip_locked',        'bool', $MIN_VERSION],
        ['buffer_usage_limit', 'size', 160_000],
    ],
    'reindex' => [
        ['concurrently', 'bool', $MIN_VERSION, {'initial' => 1}],
        ['tablespace',   'name', $MIN_VERSION],
        ['verbose',      'bool', $MIN_VERSION],
    ],

    # order is no option of a statement but chooses it (see rewrite_sql)
    'rewrite' => [
        ['verbose',      'bool', $MIN_VERSION],
        ['analyze',      'bool', $MIN_VERSION],
        ['concurrently', 'bool', 190_000],
    ],
);

my $REPACK_VERSION = 190_000;

# VACUUM FULL is a deprecated spelling of REPACK from PostgreSQL 19 on
my $FULL_DEPRECATED = 190_000;

# Sizes like 256kB, 2MB or 0 (BUFFER_USAGE_LIMIT; the server checks the range)
my $SIZE = qr/\A(?:0|[1-9]\d{0,9}[ ]?(?:B|kB|MB|GB|TB)?)\z/x;

sub maintenance_options ($command, $server_version, $tablespaces = []) {
    my @options;
    for my $option (grep { $server_version >= $_->[2] } @{$OPTIONS{$command} // []}) {
        my ($name, $type, undef, $extra) = @{$option};
        my %entry = ('name' => $name, 'type' => $type, %{$extra // {}});
        if ($type eq 'bool') {
            $entry{'default'} = $entry{'default'} ? \1 : \0;
            $entry{'initial'} = $entry{'initial'} ? \1 : \0 if exists $entry{'initial'};
        }
        $entry{'choices'}    = [@{$tablespaces}] if $type eq 'name';
        $entry{'deprecated'} = \1                if $name eq 'full' && $server_version >= $FULL_DEPRECATED;
        push @options, \%entry;
    }
    return \@options;
}

sub maintenance_sql ($dbh, $command, $server_version, $tables, $options = {}, $columns = undef) {
    invalid('command', 'must be vacuum or analyze') if $command ne 'vacuum' && $command ne 'analyze';
    my ($parts, $given) = _options($dbh, $command, $server_version, $options);
    my @parts = @{$parts};
    _check_full($given) if $given->{'full'};

    my @targets = map { _table($dbh, $_) } @{$tables // []};
    if (defined $columns) {
        invalid('columns', 'need exactly one table')         if @targets != 1;
        invalid('columns', 'need ANALYZE')                   if $command eq 'vacuum' && !$given->{'analyze'};
        invalid('columns', 'must be a list of column names') if ref $columns ne 'ARRAY' || !@{$columns};
        my $index = 0;
        $targets[0] .= ' (' . join(', ', map { $dbh->quote_identifier(check_name('columns.' . $index++, $_)) } @{$columns}) . ')';
    }
    return uc($command) . (@parts ? ' (' . join(', ', @parts) . ')' : q{}) . (@targets ? q{ } . join(', ', @targets) : q{});
}

sub reindex_sql ($dbh, $server_version, $kind, $name, $options = {}) {
    invalid('kind', 'must be one of: ' . join ', ', @REINDEX_KINDS) if ref $kind || !grep { $_ eq ($kind // q{}) } @REINDEX_KINDS;
    my ($parts, $given) = _options($dbh, 'reindex', $server_version, $options);
    if ($kind eq 'system') {
        invalid('options.concurrently', 'not possible for the system catalogs') if $given->{'concurrently'};
        invalid('options.tablespace',   'system catalogs cannot be moved')      if exists $given->{'tablespace'};
    }

    # CONCURRENTLY as keyword after the object kind, the others in parentheses
    my @parts  = grep { $_ ne 'CONCURRENTLY' } @{$parts};
    my $target = $kind eq 'table' ? _table($dbh, $name) : $dbh->quote_identifier(check_name($kind, $name));
    return 'REINDEX ' .
        (@parts ? '(' . join(', ', @parts) . ') ' : q{}) .
        uc($kind) .
        ($given->{'concurrently'} ? ' CONCURRENTLY' : q{}) .
        " $target";
}

sub rewrite_sql ($dbh, $server_version, $table, $options = {}) {
    invalid('options', 'must be an object') if ref $options ne 'HASH';
    my %rest  = %{$options};
    my $order = delete $rest{'order'} // 'none';
    invalid('options.order', 'must be none or index') if ref $order || ($order ne 'none' && $order ne 'index');
    my $index = delete $rest{'index'};
    $index = undef if defined $index && !ref $index && $index eq q{};
    invalid('options.index', 'only when ordering by an index') if defined $index && $order ne 'index';
    my ($parts, $given) = _options($dbh, 'rewrite', $server_version, \%rest);
    my $target = _table($dbh, $table);
    my $using  = defined $index ? $dbh->quote_identifier(check_name('options.index', $index)) : undef;

    if ($server_version >= $REPACK_VERSION) {
        my $sql = 'REPACK' . (@{$parts} ? ' (' . join(', ', @{$parts}) . ')' : q{}) . " $target";
        $sql .= ' USING INDEX' . (defined $using ? " $using" : q{}) if $order eq 'index';
        return $sql;
    }
    if ($order eq 'index') {
        invalid('options.analyze', 'CLUSTER cannot analyze (run ANALYZE afterwards)') if $given->{'analyze'};
        return 'CLUSTER' . ($given->{'verbose'} ? ' (VERBOSE)' : q{}) . " $target" . (defined $using ? " USING $using" : q{});
    }
    return 'VACUUM (' . join(', ', 'FULL', @{$parts}) . ") $target";
}

# Checked options of a command: ([SQL parts], {name => value})
sub _options ($dbh, $command, $server_version, $options) {
    invalid('options', 'must be an object') if ref $options ne 'HASH';
    my %known = map { ($_->{'name'} => $_) } @{maintenance_options($command, $server_version)};
    for my $name (sort keys %{$options}) {
        invalid("options.$name", 'is not an option of ' . uc($command) . ' on this server') if !$known{$name};
    }
    my (@parts, %given);
    for my $option (@{$OPTIONS{$command}}) {
        my $name = $option->[0];
        next if !$known{$name} || !exists $options->{$name} || !defined $options->{$name};
        my ($part, $value) = _option($dbh, $known{$name}, $options->{$name});
        next if !defined $part;
        $given{$name} = $value;
        push @parts, $part;
    }
    return (\@parts, \%given);
}

# (SQL of the option or undef when it says nothing, its value)
sub _option ($dbh, $spec, $value) {
    my ($name, $type) = @{$spec}{qw(name type)};
    my $keyword = uc $name;
    if ($type eq 'bool') {
        $value = ${$value} if ref $value eq 'SCALAR'; # \1 and \0 as from Mojo::JSON
        invalid("options.$name", 'must be true or false')
            if ref $value && ref $value ne 'JSON::PP::Boolean' || !ref $value && $value !~ m/\A[01]?\z/x;
        my $enabled = $value                ? 1 : 0;
        my $default = ${$spec->{'default'}} ? 1 : 0;
        return (undef,                                  $enabled) if $enabled == $default;
        return ($enabled ? $keyword : "$keyword FALSE", $enabled);
    }
    if ($type eq 'choice') {
        invalid("options.$name", 'must be one of: ' . join ', ', @{$spec->{'choices'}})
            if ref $value || !grep { $_ eq $value } @{$spec->{'choices'}};
        return ("$keyword " . uc $value, $value);
    }
    if ($type eq 'integer') {
        invalid("options.$name", "must be a number from $spec->{'min'} to $spec->{'max'}")
            if ref $value || $value !~ m/\A\d{1,5}\z/x || $value < $spec->{'min'} || $value > $spec->{'max'};
        return ("$keyword " . ($value + 0), $value + 0);
    }
    if ($type eq 'name') {
        return (undef,                                                                     undef) if !ref $value && $value eq q{};
        return ("$keyword " . $dbh->quote_identifier(check_name("options.$name", $value)), $value);
    }
    invalid("options.$name", 'must be a size like 256kB, 16MB or 0') if ref $value || $value !~ $SIZE;
    return ("$keyword '$value'", $value); # $SIZE allows no quote characters
}

# Options PostgreSQL refuses or ignores with FULL
sub _check_full ($given) {
    invalid('options.parallel',              'not possible with FULL')  if exists $given->{'parallel'};
    invalid('options.index_cleanup',         'has no effect with FULL') if exists $given->{'index_cleanup'};
    invalid('options.truncate',              'has no effect with FULL') if exists $given->{'truncate'};
    invalid('options.process_toast',         'must stay on with FULL')  if exists $given->{'process_toast'};
    invalid('options.disable_page_skipping', 'has no effect with FULL') if exists $given->{'disable_page_skipping'};
    invalid('options.buffer_usage_limit',    'only together with ANALYZE when FULL')
        if exists $given->{'buffer_usage_limit'} && !$given->{'analyze'};
    return;
}

sub _table ($dbh, $table) {
    invalid('tables', 'must be a list of [schema, name]') if ref $table ne 'ARRAY' || @{$table} != 2;
    return $dbh->quote_identifier(check_name('tables.schema', $table->[0])) .
        q{.} . $dbh->quote_identifier(check_name('tables.name', $table->[1]));
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Maintenance - VACUUM, ANALYZE and REINDEX statements with the options of the server version

=cut

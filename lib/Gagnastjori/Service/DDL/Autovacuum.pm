package Gagnastjori::Service::DDL::Autovacuum;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

use Gagnastjori::Service::DDL::Util qw(invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK = qw(autovacuum_parameters autovacuum_limits_p autovacuum_sql reloptions_map);

# Autovacuum storage parameters of a table (ALTER TABLE ... SET / RESET,
# "Storage Parameters" of CREATE TABLE): the ones of the table and, where
# PostgreSQL has them, of its TOAST table ("toast." + name).
#
#   autovacuum_parameters($server_version, \%settings)
#   → [{name, type: bool|integer|real, min, max, toast, setting, global, unit, source}]
#     for the dialog: ranges of the storage parameter narrowed by
#     pg_settings.min_val/max_val, global value of the matching setting
#   autovacuum_limits_p($database) → promise of \%settings (pg_settings rows by name)
#   autovacuum_sql($dbh, $table, \%changes, $server_version, \%settings)
#   → ALTER TABLE ... SET (...) and/or RESET (...) - changes: {name => value | undef}
#
# Ranges as in PostgreSQL's reloptions.c (14-18); names, types and values
# come from this whitelist only.

my $INT_MAX = 2_147_483_647;

# [name, type, min, max, setting in pg_settings, first server version, TOAST variant]
my @PARAMETERS = (
    ['autovacuum_enabled',                    'bool',    undef,   undef,         'autovacuum',                            140_000, 1],
    ['autovacuum_vacuum_threshold',           'integer',  0,      $INT_MAX,      'autovacuum_vacuum_threshold',           140_000, 1],
    ['autovacuum_vacuum_scale_factor',        'real',     0,      100,           'autovacuum_vacuum_scale_factor',        140_000, 1],
    ['autovacuum_vacuum_max_threshold',       'integer', -1,      $INT_MAX,      'autovacuum_vacuum_max_threshold',       180_000, 1],
    ['autovacuum_vacuum_insert_threshold',    'integer', -1,      $INT_MAX,      'autovacuum_vacuum_insert_threshold',    140_000, 1],
    ['autovacuum_vacuum_insert_scale_factor', 'real',     0,      100,           'autovacuum_vacuum_insert_scale_factor', 140_000, 1],
    ['autovacuum_analyze_threshold',          'integer',  0,      $INT_MAX,      'autovacuum_analyze_threshold',          140_000, 0],
    ['autovacuum_analyze_scale_factor',       'real',     0,      100,           'autovacuum_analyze_scale_factor',       140_000, 0],
    ['autovacuum_vacuum_cost_delay',          'real',    -1,      100,           'autovacuum_vacuum_cost_delay',          140_000, 1],
    ['autovacuum_vacuum_cost_limit',          'integer',  1,      10_000,        'autovacuum_vacuum_cost_limit',          140_000, 1],
    ['autovacuum_freeze_min_age',             'integer',  0,      1_000_000_000, 'vacuum_freeze_min_age',                 140_000, 1],
    ['autovacuum_freeze_max_age',             'integer', 100_000, 2_000_000_000, 'autovacuum_freeze_max_age',             140_000, 1],
    ['autovacuum_freeze_table_age',           'integer',  0,      2_000_000_000, 'vacuum_freeze_table_age',               140_000, 1],
    ['autovacuum_multixact_freeze_min_age',   'integer',  0,      1_000_000_000, 'vacuum_multixact_freeze_min_age',       140_000, 1],
    ['autovacuum_multixact_freeze_max_age',   'integer',  10_000, 2_000_000_000, 'autovacuum_multixact_freeze_max_age',   140_000, 1],
    ['autovacuum_multixact_freeze_table_age', 'integer',  0,      2_000_000_000, 'vacuum_multixact_freeze_table_age',     140_000, 1],
);

my $SQL_SETTINGS = <<~'SQL';
  SELECT name, setting, unit, min_val, max_val, source
    FROM pg_catalog.pg_settings
   WHERE name = ANY ($1)
  SQL

my $INTEGER  = qr/\A-?\d{1,10}\z/x;
my $DECIMAL  = qr/(?:\d{1,10}(?:\.\d{0,10})?|\.\d{1,10})/x;
my $EXPONENT = qr/(?:[eE][-+]?\d{1,3})/x;
my $REAL     = qr/\A-?$DECIMAL$EXPONENT?\z/x;

sub autovacuum_limits_p ($database) {
    my @names = map { $_->[4] } @PARAMETERS;
    return query_checked_p($database, $SQL_SETTINGS, \@names)->then(sub ($results) {
        return {map { ($_->{'name'} => $_) } @{$results->hashes->to_array}};
    });
}

sub autovacuum_parameters ($server_version, $settings = {}) {
    my @list;
    for my $parameter (grep { $server_version >= $_->[5] } @PARAMETERS) {
        my ($name, $type, $min, $max, $setting, undef, $toast) = @{$parameter};
        my $global = $settings->{$setting} // {};
        if ($type ne 'bool') {
            $min = $global->{'min_val'} if defined $global->{'min_val'} && $global->{'min_val'} > $min;
            $max = $global->{'max_val'} if defined $global->{'max_val'} && $global->{'max_val'} < $max;
        }
        push @list, {
            'name'    => $name,
            'type'    => $type,
            'min'     => defined $min ? $min + 0 : undef,
            'max'     => defined $max ? $max + 0 : undef,
            'toast'   => $toast       ? \1       : \0,
            'setting' => $setting,
            'global'  => $global->{'setting'},
            'unit'    => $global->{'unit'},
            'source'  => $global->{'source'},
        };
    }
    return \@list;
}

sub autovacuum_sql ($dbh, $table, $changes, $server_version, $settings = {}) {
    invalid('autovacuum', 'must be an object') if ref $changes ne 'HASH';
    my %known = map { ($_->{'name'} => $_) } @{autovacuum_parameters($server_version, $settings)};
    my (@assignments, @reset);
    for my $key (sort keys %{$changes}) {
        my ($toast, $name) = $key =~ m/\A(toast\.)?([a-z_]+)\z/x;
        my $spec = defined $name ? $known{$name} : undef;
        invalid("autovacuum.$key", 'is not an autovacuum parameter of this server') if !$spec || ($toast && !${$spec->{'toast'}});
        my $value = $changes->{$key};
        if (!defined $value || (!ref $value && $value eq q{})) {
            push @reset, $key;
            next;
        }
        push @assignments, "$key = " . _value("autovacuum.$key", $spec, $value);
    }
    invalid('autovacuum', 'nothing to change') if !@assignments && !@reset;
    my @sql;
    push @sql, "ALTER TABLE $table SET (" . join(', ', @assignments) . ')' if @assignments;
    push @sql, "ALTER TABLE $table RESET (" . join(', ', @reset) . ')'     if @reset;
    return @sql;
}

# Storage parameters of a table and its TOAST table: {name => value, "toast." . name => value}
sub reloptions_map ($reloptions, $toast_reloptions = undef) {
    my %options;
    for my $pair ([q{}, $reloptions], ['toast.', $toast_reloptions]) {
        my ($prefix, $list) = @{$pair};
        for my $entry (@{$list // []}) {
            my ($name, $value) = split m/=/x, $entry, 2;
            $options{"$prefix$name"} = $value if defined $value && $name =~ m/\Aautovacuum_/x;
        }
    }
    return \%options;
}

# The value as SQL; numbers within the range of the parameter
sub _value ($field, $spec, $value) {
    if ($spec->{'type'} eq 'bool') {
        $value = ${$value}      if ref $value eq 'SCALAR';
        $value = $value ? 1 : 0 if ref $value eq 'JSON::PP::Boolean';
        invalid($field, 'must be true or false') if ref $value || $value !~ m/\A(?:[01]|true|false)\z/x;
        return $value eq '1' || $value eq 'true' ? 'true' : 'false';
    }
    my $pattern = $spec->{'type'} eq 'integer' ? $INTEGER : $REAL;
    invalid($field, $spec->{'type'} eq 'integer' ? 'must be a whole number' : 'must be a number') if ref $value || "$value" !~ $pattern;
    invalid($field, "must be from $spec->{'min'} to $spec->{'max'}") if $value < $spec->{'min'}                 || $value > $spec->{'max'};
    return $spec->{'type'} eq 'integer' ? sprintf('%d', $value) : 0 + $value;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Autovacuum - Autovacuum storage parameters of tables

=cut

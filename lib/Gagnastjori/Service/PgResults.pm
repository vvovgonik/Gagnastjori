package Gagnastjori::Service::PgResults;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

our @EXPORT_OK = qw(query_checked_p convert_row convert_value);

# query_p that does not lose errors: DBD::Pg (3.21) reports a statement
# cancelled while sending rows (statement_timeout, pg_cancel_backend) as an
# empty success in async mode; only the handle's SQLSTATE tells.
sub query_checked_p ($database, $sql, @bind) {
    return $database->query_p($sql, @bind)->then(sub ($results) {
        my $state = $database->dbh->state // '';
        if ($state =~ m/\A[0-9A-Z]{5}\z/x && $state !~ m/\A0[0-2]/x) {
            my $message = $database->dbh->pg_error_field('primary') // "SQLSTATE $state";
            die "ERROR:  $message\n"; ## no critic (RequireCarping) - becomes the rejection
        }
        return $results;
    });
}

# Row values as returned by DBD::Pg, made JSON-friendly per PostgreSQL type
# name (pg_type): booleans as true/false, bytea as \x hex.
sub convert_row ($row, $types) {
    return [map { scalar convert_value($row->[$_], $types->[$_] // '') } 0 .. $#{$row}];
}

sub convert_value ($value, $type) {
    return unless defined $value;
    return $value ? \1 : \0             if $type eq 'bool';
    return '\\x' . unpack('H*', $value) if $type eq 'bytea';
    return $value;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::PgResults - Helpers for user-facing PostgreSQL results

=cut

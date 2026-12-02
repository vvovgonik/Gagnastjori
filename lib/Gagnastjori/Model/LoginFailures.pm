package Gagnastjori::Model::LoginFailures;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;

has 'sqlite';
has 'window'          => 15 * 60; # seconds a failure counts
has 'max_per_user'    => 5;       # failures per user name and client address
has 'max_per_address' => 30;      # failures per client address, any user names

# Seconds until a login of $username from $address is allowed again, 0 if
# it is allowed now
sub retry_after ($self, $username, $address, $now = time) {
    my $since    = $now - $self->window;
    my $database = $self->sqlite->db;
    my $wait     = 0;
    for my $check (
        [$self->max_per_user,    'username = ? AND address = ?', $username, $address],
        [$self->max_per_address, 'address = ?', $address],
        )
    {
        my ($max, $where, @bind) = @{$check};

        # The failure that has to expire before fewer than $max remain
        my $row = $database->query(
            "SELECT at FROM login_failures WHERE $where AND at > ? ORDER BY at DESC LIMIT 1 OFFSET ?",
            @bind, $since, $max - 1,
        )->array or next;
        my $until = $row->[0] + $self->window - $now;
        $wait = $until if $until > $wait;
    }
    return $wait;
}

# Records a failure; forgets expired ones
sub add ($self, $username, $address, $now = time) {
    my $database = $self->sqlite->db;
    $database->delete('login_failures', {'at' => {'<=' => $now - $self->window}});
    $database->insert('login_failures', {'username' => $username, 'address' => $address, 'at' => $now});
    return;
}

# Successful login: the failures of this user name from this address are forgiven
sub forget ($self, $username, $address) {
    return $self->sqlite->db->delete('login_failures', {'username' => $username, 'address' => $address})->rows;
}

sub clear ($self) {
    return $self->sqlite->db->delete('login_failures')->rows;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::LoginFailures - Failed logins for the brute-force protection

=head1 DESCRIPTION

Failed logins are kept in the application database, so every worker process
sees them. A login is refused while there are C<max_per_user> failures of
the same user name from the same client address, or C<max_per_address>
failures from that address for any user names, within C<window> seconds.
The table holds at most the failures of one window.

=cut

package Gagnastjori::Model::LoginFailures;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;
use Socket qw(AF_INET6 inet_ntoa inet_ntop inet_pton);

has 'sqlite';
has 'window'          => 15 * 60; # seconds a failure counts
has 'max_per_user'    => 5;       # failures per user name and client address
has 'max_per_address' => 30;      # failures per client address, any user names
has 'max_per_account' => 50;      # failures per user name, any addresses

# Seconds until a login of $username from $address is allowed again, 0 if
# it is allowed now. $is_known: the browser has logged in as this user before;
# failures from other addresses do not lock it out.
sub retry_after ($self, $username, $address, $now = time, $is_known = 0) {
    my $network  = _network($address);
    my $since    = $now - $self->window;
    my $database = $self->sqlite->db;
    my $wait     = 0;
    for my $check (
        [$self->max_per_user,    'username = ? AND address = ?', $username, $network],
        [$self->max_per_address, 'address = ?', $network],
        $is_known ? () : [$self->max_per_account, 'username = ?', $username],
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

# Records a failure and returns its id; forgets expired ones
sub add ($self, $username, $address, $now = time) {
    my $database = $self->sqlite->db;
    $database->delete('login_failures', {'at' => {'<=' => $now - $self->window}});
    return $database->insert('login_failures', {'username' => $username, 'address' => _network($address), 'at' => $now})->last_insert_id;
}

# The attempt recorded with this id was none (the password was not checked)
sub remove ($self, $id) {
    return $self->sqlite->db->delete('login_failures', {'id' => $id})->rows;
}

# Successful login: the failures of this user name from this address are forgiven
sub forget ($self, $username, $address) {
    return $self->sqlite->db->delete('login_failures', {'username' => $username, 'address' => _network($address)})->rows;
}

sub clear ($self) {
    return $self->sqlite->db->delete('login_failures')->rows;
}

# What a client counts as: its IPv4 address, or the /64 network of its IPv6
# address, as it can choose the rest itself
sub _network ($address) {
    my $packed = inet_pton(AF_INET6, $address =~ s/%.*//rxs) // return $address;
    return inet_ntoa(substr $packed, 12) if substr($packed, 0, 12) eq "\0" x 10 . "\xff" x 2;
    return inet_ntop(AF_INET6, substr($packed, 0, 8) . "\0" x 8) . '/64';
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::LoginFailures - Failed logins for the brute-force protection

=head1 DESCRIPTION

Failed logins are kept in the application database, so every worker process
sees them. A login is refused while there are C<max_per_user> failures of
the same user name from the same client address, C<max_per_address>
failures from that address for any user names, or C<max_per_account> failures
of that user name from any addresses, within C<window> seconds. The last limit
does not apply to browsers that have logged in as that user before: otherwise
anybody could lock a user out. IPv6 clients count by their /64 network.
The table holds at most the failures of one window.

=cut

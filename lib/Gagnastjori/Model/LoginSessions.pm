package Gagnastjori::Model::LoginSessions;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;

has 'sqlite';
has 'expiration' => 8 * 3600; # seconds without use (session_expiration); 0: no limit

# The time of the last use is only written when it is this old (seconds), so
# that not every request writes; sessions are kept that much longer
my $PRECISION = 300;

# Records the session of a login; forgets expired ones. $user is the row the
# password was checked with: false if the password was changed or the user
# disabled or deleted since then.
sub start ($self, $session_id, $user, $now = time) {
    my $database = $self->sqlite->db;
    $database->delete('login_sessions', {'seen_at' => {'<' => $self->_oldest($now)}}) if $self->expiration;
    return $database->query(
        'INSERT INTO login_sessions (session_id, user_id, created_at, seen_at) ' .
            'SELECT ?, id, ?, ? FROM users WHERE id = ? AND password_hash = ? AND disabled = 0',
        $session_id, $now, $now, @{$user}{qw(id password_hash)},
    )->rows > 0;
}

# Whether the session of the user has neither ended nor expired; counts as use
sub is_open ($self, $session_id, $user_id, $now = time) {
    return 0 if !defined $session_id;
    my $database = $self->sqlite->db;
    my %session  = ('session_id' => $session_id, 'user_id' => $user_id);
    my $row      = $database->select('login_sessions', ['seen_at'], \%session)->hash;
    return 0 if !$row || ($self->expiration && $row->{'seen_at'} < $self->_oldest($now));

    $database->update('login_sessions', {'seen_at' => $now}, \%session) if $row->{'seen_at'} <= $now - $PRECISION;
    return 1;
}

# Logout. All sessions of a user end with Model::Users (change_password,
# set_disabled, remove).
sub end ($self, $session_id) {
    return $self->sqlite->db->delete('login_sessions', {'session_id' => $session_id})->rows;
}

sub _oldest ($self, $now) {
    return $now - $self->expiration - $PRECISION;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::LoginSessions - Login sessions that have not ended

=head1 DESCRIPTION

The session cookie holds the session id and the user; it is valid only as long
as the session is listed here. A copied cookie is therefore worthless after the
logout, although the browser of the copy keeps renewing it.

=cut

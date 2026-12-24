package Gagnastjori::Model::Users;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;

has 'sqlite';

# Returns the new user id. $password_hash must already be hashed.
# Options: is_admin (default 0).
sub add ($self, $username, $password_hash, %options) {
    return $self->sqlite->db->insert(
        'users',
        {'username' => $username, 'password_hash' => $password_hash, 'is_admin' => $options{'is_admin'} ? 1 : 0},
    )->last_insert_id;
}

sub list ($self) {
    return $self->sqlite->db->query(
        'SELECT id, username, is_admin, disabled, created_at FROM users ORDER BY id',
    )->hashes->to_array;
}

sub find ($self, $id) {
    return $self->sqlite->db->select('users', undef, {'id' => $id})->hash;
}

# Case-insensitive lookup (column uses COLLATE NOCASE)
sub find_by_username ($self, $username) {
    return $self->sqlite->db->select('users', undef, {'username' => $username})->hash;
}

# A new hash of the same password (stronger parameters); see change_password
sub set_password_hash ($self, $id, $password_hash) {
    return $self->sqlite->db->update('users', {'password_hash' => $password_hash}, {'id' => $id})->rows;
}

# A new password ends the login sessions of the user, except $keep_session
sub change_password ($self, $id, $password_hash, $keep_session = undef) {
    return $self->_update_and_end_sessions($id, {'password_hash' => $password_hash}, $keep_session);
}

# Preferred UI language; undef resets to the browser's choice
sub set_locale ($self, $id, $locale) {
    return $self->sqlite->db->update('users', {'locale' => $locale}, {'id' => $id})->rows;
}

# Colour theme 'light' or 'dark'; undef follows the operating system
sub set_theme ($self, $id, $theme) {
    return $self->sqlite->db->update('users', {'theme' => $theme}, {'id' => $id})->rows;
}

# Administrators bypass the permissions of the groups
sub set_admin ($self, $id, $is_admin) {
    return $self->sqlite->db->update('users', {'is_admin' => $is_admin ? 1 : 0}, {'id' => $id})->rows;
}

# Disabled users cannot log in; their login sessions end for good
sub set_disabled ($self, $id, $disabled) {
    return $self->_update_and_end_sessions($id, {'disabled' => 1}) if $disabled;
    return $self->sqlite->db->update('users', {'disabled' => 0}, {'id' => $id})->rows;
}

sub _update_and_end_sessions ($self, $id, $fields, $keep_session = undef) {
    my $database    = $self->sqlite->db;
    my $transaction = $database->begin('immediate');
    my $rows        = $database->update('users', $fields, {'id' => $id})->rows;
    $database->query('DELETE FROM login_sessions WHERE user_id = ? AND session_id IS NOT ?', $id, $keep_session);
    $transaction->commit;
    return $rows;
}

# Administrators that may log in, optionally without the user $except_id
sub count_active_admins ($self, $except_id = undef) {
    return $self->sqlite->db->query(
        'SELECT count(*) FROM users WHERE is_admin = 1 AND disabled = 0 AND id IS NOT ?', $except_id,
    )->array->[0];
}

# Everything of the user goes with it (login sessions, history, ...)
sub remove ($self, $id) {
    return $self->sqlite->db->delete('users', {'id' => $id})->rows;
}

sub count ($self) {
    return $self->sqlite->db->query('SELECT count(*) FROM users')->array->[0];
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::Users - Application user accounts

=head1 DESCRIPTION

Stores user accounts in the local application database. Password hashing is
the caller's responsibility; this model only stores the resulting hash.

=cut

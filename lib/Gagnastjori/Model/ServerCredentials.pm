package Gagnastjori::Model::ServerCredentials;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;

has 'sqlite';

my @WRITABLE = qw(name username encrypted_password);

# Columns returned by list/find; the encrypted password only as has_password
my @PUBLIC = (qw(id server_id name username is_default created_at updated_at), \'encrypted_password IS NOT NULL AS has_password');

# Key context of a credential's password (Gagnastjori::Service::Crypto)
sub key_context ($class, $id) { return "credential:$id"; }

sub list ($self, $server_id) {
    return $self->sqlite->db->select(
        'server_credentials', \@PUBLIC, {'server_id' => $server_id},
        {'order_by' => [{'-desc' => 'is_default'}, \'name COLLATE NOCASE']},
    )->hashes->to_array;
}

sub find ($self, $server_id, $id) {
    return $self->sqlite->db->select('server_credentials', \@PUBLIC, {'server_id' => $server_id, 'id' => $id})->hash;
}

sub find_by_name ($self, $server_id, $name) {
    return $self->sqlite->db->select('server_credentials', \@PUBLIC, {'server_id' => $server_id, 'name' => $name})->hash;
}

sub find_with_secret ($self, $server_id, $id) {
    return $self->sqlite->db->select('server_credentials', undef, {'server_id' => $server_id, 'id' => $id})->hash;
}

sub default_of ($self, $server_id) {
    return $self->sqlite->db->select('server_credentials', \@PUBLIC, {'server_id' => $server_id, 'is_default' => 1})->hash;
}

# Returns the new id. The first credential of a profile becomes its default.
# The password is set afterwards (set_password), its key context needs the id.
sub add ($self, $server_id, $fields) {
    my %row      = map { $_ => $fields->{$_} } grep { exists $fields->{$_} } qw(name username);
    my $database = $self->sqlite->db;
    my $first    = !$database->select('server_credentials', ['id'], {'server_id' => $server_id})->array;
    return $database->insert('server_credentials', {%row, 'server_id' => $server_id, 'is_default' => $first ? 1 : 0})->last_insert_id;
}

sub update ($self, $server_id, $id, $fields) {
    my %changes = map { $_ => $fields->{$_} } grep { exists $fields->{$_} } @WRITABLE;
    return 0 unless %changes;
    $changes{'updated_at'} = \q{strftime('%Y-%m-%dT%H:%M:%fZ', 'now')};
    return $self->sqlite->db->update('server_credentials', \%changes, {'server_id' => $server_id, 'id' => $id})->rows;
}

# $encrypted: ciphertext for key_context($id), or undef to remove it
sub set_password ($self, $id, $encrypted) {
    return $self->sqlite->db->update(
        'server_credentials',
        {'encrypted_password' => $encrypted, 'legacy_user_id' => undef, 'updated_at' => \q{strftime('%Y-%m-%dT%H:%M:%fZ', 'now')}},
        {'id'                 => $id},
    )->rows;
}

sub set_default ($self, $server_id, $id) {
    my $database    = $self->sqlite->db;
    my $transaction = $database->begin;
    $database->update('server_credentials', {'is_default' => 0}, {'server_id' => $server_id});
    my $rows = $database->update('server_credentials', {'is_default' => 1}, {'server_id' => $server_id, 'id' => $id})->rows;
    $transaction->commit;
    return $rows;
}

# Removes a credential together with its assignments; the default of a
# profile goes to the oldest remaining credential.
sub remove ($self, $server_id, $id) {
    my $database    = $self->sqlite->db;
    my $transaction = $database->begin;
    my $rows        = $database->delete('server_credentials', {'server_id' => $server_id, 'id' => $id})->rows;
    $database->query(<<~'SQL', $server_id, $server_id);
        UPDATE server_credentials SET is_default = 1
         WHERE id = (SELECT min(id) FROM server_credentials WHERE server_id = ?)
           AND NOT EXISTS (SELECT 1 FROM server_credentials WHERE server_id = ? AND is_default = 1)
        SQL
    $transaction->commit;
    return $rows;
}

# Credentials whose passwords are still encrypted for their former owner
# (migration 10): [{id, legacy_user_id, encrypted_password}]
sub legacy ($self) {
    return $self->sqlite->db->select(
        'server_credentials', [qw(id legacy_user_id encrypted_password)], {'legacy_user_id' => {'!=' => undef}},
    )->hashes->to_array;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::ServerCredentials - PostgreSQL logins of the server profiles

=head1 DESCRIPTION

A profile can have several logins (e.g. a read-only role for analysts and an
owner role for DBAs); groups are assigned a profile together with one of
them. Exactly one credential of a profile is its default, used by
administrators without an assignment.

Passwords are AES-GCM encrypted with the key context C<credential:ID>
(C<key_context>); C<list> and C<find> report C<has_password> instead.

=cut

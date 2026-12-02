package Gagnastjori::Model::Servers;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;

has 'sqlite';

# Columns a caller may set; everything else (id, timestamps) is managed by
# the model.
my @WRITABLE = qw(name host port maintenance_db ssl_mode created_by);

my @COLUMNS = qw(id name host port maintenance_db ssl_mode created_by created_at updated_at);

# All profiles (administrators)
sub list ($self) {
    return $self->sqlite->db->select(
        'servers', [@COLUMNS], undef, {'order_by' => {'-asc' => [\'name COLLATE NOCASE', 'id']}},
    )->hashes->to_array;
}

# Profiles assigned to one of the user's groups
sub list_for_user ($self, $user_id) {
    return $self->sqlite->db->query(<<~'SQL', $user_id)->hashes->to_array;
        SELECT s.id, s.name, s.host, s.port, s.maintenance_db, s.ssl_mode, s.created_by, s.created_at, s.updated_at
          FROM servers s
         WHERE EXISTS (SELECT 1 FROM server_access a JOIN user_groups ug ON ug.group_id = a.group_id
                        WHERE a.server_id = s.id AND ug.user_id = ?)
         ORDER BY s.name COLLATE NOCASE, s.id
        SQL
}

sub find ($self, $id) {
    return $self->sqlite->db->select('servers', [@COLUMNS], {'id' => $id})->hash;
}

sub find_by_name ($self, $name) {
    return $self->sqlite->db->select('servers', [@COLUMNS], {'name' => $name})->hash;
}

# Profile by name, else by id (command line)
sub lookup ($self, $name_or_id) {
    return $self->find_by_name($name_or_id) // ($name_or_id =~ m/\A\d+\z/x ? $self->find($name_or_id) : undef);
}

# Whether a profile is assigned to one of the user's groups
sub assigned ($self, $user_id, $server_id) {
    return $self->sqlite->db->query(<<~'SQL', $server_id, $user_id)->array ? 1 : 0;
        SELECT 1 FROM server_access a JOIN user_groups ug ON ug.group_id = a.group_id
         WHERE a.server_id = ? AND ug.user_id = ?
        SQL
}

# Returns the new server id.
sub add ($self, $fields) {
    my %row = _writable($fields);
    return $self->sqlite->db->insert('servers', \%row)->last_insert_id;
}

# Returns true if the profile was updated.
sub update ($self, $id, $fields) {
    my %changes = _writable($fields);
    delete $changes{'created_by'};
    return 0 unless %changes;
    $changes{'updated_at'} = \q{strftime('%Y-%m-%dT%H:%M:%fZ', 'now')};
    return $self->sqlite->db->update('servers', \%changes, {'id' => $id})->rows;
}

# Returns true if the profile was deleted (with credentials, assignments,
# diagrams; the query history keeps its entries without the profile).
sub remove ($self, $id) {
    return $self->sqlite->db->delete('servers', {'id' => $id})->rows;
}

# Assignments of a profile: [{group_id, group_name, credential_id,
# credential_name, priority}]
sub access ($self, $server_id) {
    return $self->sqlite->db->query(<<~'SQL', $server_id)->hashes->to_array;
        SELECT a.group_id, g.name AS group_name, a.credential_id, c.name AS credential_name, a.priority
          FROM server_access a
          JOIN groups g ON g.id = a.group_id
          JOIN server_credentials c ON c.id = a.credential_id
         WHERE a.server_id = ?
         ORDER BY a.priority DESC, a.group_id
        SQL
}

# Assigns a profile to a group (replacing an earlier assignment)
sub assign ($self, $server_id, $group_id, $credential_id, $priority = 0) {
    return $self->sqlite->db->query(
        'INSERT OR REPLACE INTO server_access (group_id, server_id, credential_id, priority) VALUES (?, ?, ?, ?)',
        $group_id, $server_id, $credential_id, $priority,
    )->rows;
}

sub unassign ($self, $server_id, $group_id) {
    return $self->sqlite->db->delete('server_access', {'server_id' => $server_id, 'group_id' => $group_id})->rows;
}

# Replaces all assignments of a profile: [{group_id, credential_id, priority}]
sub set_access ($self, $server_id, $entries) {
    my $database    = $self->sqlite->db;
    my $transaction = $database->begin;
    $database->delete('server_access', {'server_id' => $server_id});
    for my $entry (@{$entries}) {
        $database->insert(
            'server_access',
            {%{$entry}{qw(group_id credential_id)}, 'server_id' => $server_id, 'priority' => $entry->{'priority'} // 0},
        );
    }
    $transaction->commit;
    return;
}

# The profile with the credential the user connects with, including the
# encrypted password: the assignment of the user's groups with the highest
# priority (then the lowest group id), for administrators without one the
# default credential. undef if the user may not use the profile.
sub connection_for ($self, $user, $server_id) {
    my $database = $self->sqlite->db;
    my $row      = $database->query(<<~'SQL', $user->{'id'}, $server_id)->hash;
        SELECT s.id, s.name, s.host, s.port, s.maintenance_db, s.ssl_mode,
               c.id AS credential_id, c.username, c.encrypted_password
          FROM server_access a
          JOIN user_groups ug        ON ug.group_id = a.group_id AND ug.user_id = ?
          JOIN servers s             ON s.id = a.server_id
          JOIN server_credentials c  ON c.id = a.credential_id
         WHERE a.server_id = ?
         ORDER BY a.priority DESC, a.group_id
         LIMIT 1
        SQL
    return $row if $row || !$user->{'is_admin'};
    return $database->query(<<~'SQL', $server_id)->hash;
        SELECT s.id, s.name, s.host, s.port, s.maintenance_db, s.ssl_mode,
               c.id AS credential_id, c.username, c.encrypted_password
          FROM servers s
          LEFT JOIN server_credentials c ON c.server_id = s.id AND c.is_default = 1
         WHERE s.id = ?
        SQL
}

sub _writable ($fields) {
    return map { $_ => $fields->{$_} } grep { exists $fields->{$_} } @WRITABLE;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::Servers - PostgreSQL server connection profiles

=head1 DESCRIPTION

Profiles belong to the installation: administrators manage them and assign
them to groups (C<server_access>), each assignment naming the credential
(L<Gagnastjori::Model::ServerCredentials>) the members connect with.
C<connection_for> decides which profile and credential a user gets.

Profiles never contain logins or passwords themselves.

=cut

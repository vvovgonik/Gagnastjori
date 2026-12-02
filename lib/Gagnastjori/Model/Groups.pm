package Gagnastjori::Model::Groups;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;

has 'sqlite';

# Scope columns of a rule, from the widest to the narrowest
my @SCOPE = qw(server_id dbname schema object kind);

sub list ($self) {
    return $self->sqlite->db->query(<<~'SQL')->hashes->to_array;
        SELECT g.id, g.name, g.description, g.created_at,
               (SELECT count(*) FROM user_groups ug WHERE ug.group_id = g.id) AS members
          FROM groups g
         ORDER BY g.name COLLATE NOCASE, g.id
        SQL
}

sub find ($self, $id) {
    return $self->sqlite->db->select('groups', undef, {'id' => $id})->hash;
}

# Case-insensitive lookup (column uses COLLATE NOCASE)
sub find_by_name ($self, $name) {
    return $self->sqlite->db->select('groups', undef, {'name' => $name})->hash;
}

# Returns the new group id.
sub add ($self, $name, $description = undef) {
    return $self->sqlite->db->insert('groups', {'name' => $name, 'description' => $description})->last_insert_id;
}

sub remove ($self, $id) {
    return $self->sqlite->db->delete('groups', {'id' => $id})->rows;
}

# Groups of a user, by name
sub of_user ($self, $user_id) {
    return $self->sqlite->db->query(<<~'SQL', $user_id)->hashes->to_array;
        SELECT g.id, g.name
          FROM groups g JOIN user_groups ug ON ug.group_id = g.id
         WHERE ug.user_id = ?
         ORDER BY g.name COLLATE NOCASE
        SQL
}

sub members ($self, $group_id) {
    return $self->sqlite->db->query(<<~'SQL', $group_id)->hashes->to_array;
        SELECT u.id, u.username, u.is_admin, u.disabled
          FROM users u JOIN user_groups ug ON ug.user_id = u.id
         WHERE ug.group_id = ?
         ORDER BY u.username COLLATE NOCASE
        SQL
}

# Replaces the groups of a user (list of group ids)
sub set_user_groups ($self, $user_id, @group_ids) {
    my $database    = $self->sqlite->db;
    my $transaction = $database->begin;
    $database->delete('user_groups', {'user_id' => $user_id});
    $database->insert('user_groups', {'user_id' => $user_id, 'group_id' => $_}) for @group_ids;
    $transaction->commit;
    return;
}

sub add_member ($self, $group_id, $user_id) {
    return $self->sqlite->db->query(
        'INSERT OR IGNORE INTO user_groups (user_id, group_id) VALUES (?, ?)', $user_id, $group_id,
    )->rows;
}

sub remove_member ($self, $group_id, $user_id) {
    return $self->sqlite->db->delete('user_groups', {'user_id' => $user_id, 'group_id' => $group_id})->rows;
}

# Rules of a group
sub rules ($self, $group_id) {
    return $self->sqlite->db->select(
        'permissions', ['id', 'capability', @SCOPE, 'effect'],
        {'group_id' => $group_id}, {'order_by' => [qw(capability server_id dbname schema object kind id)]},
    )->hashes->to_array;
}

# All rules of the groups of a user (one query per request)
sub rules_of_user ($self, $user_id) {
    return $self->sqlite->db->query(<<~'SQL', $user_id)->hashes->to_array;
        SELECT p.capability, p.server_id, p.dbname, p.schema, p.object, p.kind, p.effect
          FROM permissions p JOIN user_groups ug ON ug.group_id = p.group_id
         WHERE ug.user_id = ?
        SQL
}

# Sets the effect ('allow' or 'deny') of a rule; a rule with the same scope
# is replaced. $scope: {server_id, dbname, schema, object, kind} (missing = any)
sub set_rule ($self, $group_id, $capability, $effect, $scope = {}) {
    my $database    = $self->sqlite->db;
    my $transaction = $database->begin;
    $self->_delete_rule($database, $group_id, $capability, $scope);
    my $id = $database->insert(
        'permissions',
        {'group_id' => $group_id, 'capability' => $capability, 'effect' => $effect, map { $_ => $scope->{$_} } @SCOPE},
    )->last_insert_id;
    $transaction->commit;
    return $id;
}

# Replaces all rules of a group: [{capability, effect, server_id, dbname,
# schema, object, kind}] (validated by the caller)
sub replace_rules ($self, $group_id, $rules) {
    my $database    = $self->sqlite->db;
    my $transaction = $database->begin;
    $database->delete('permissions', {'group_id' => $group_id});
    for my $rule (@{$rules}) {
        $database->insert(
            'permissions', {
                'group_id' => $group_id, 'capability' => $rule->{'capability'}, 'effect' => $rule->{'effect'},
                map { $_ => $rule->{$_} } @SCOPE,
            },
        );
    }
    $transaction->commit;
    return scalar @{$rules};
}

# Changes name and/or description; returns whether the group exists
sub update ($self, $id, $fields) {
    my %changes = map { $_ => $fields->{$_} } grep { exists $fields->{$_} } qw(name description);
    return 1 if !%changes && $self->find($id);
    return $self->sqlite->db->update('groups', \%changes, {'id' => $id})->rows;
}

# Removes the rule with exactly this scope; returns whether one existed
sub remove_rule ($self, $group_id, $capability, $scope = {}) {
    return $self->_delete_rule($self->sqlite->db, $group_id, $capability, $scope);
}

sub _delete_rule ($self, $database, $group_id, $capability, $scope) {
    my %where = ('group_id' => $group_id, 'capability' => $capability, map { $_ => $scope->{$_} } @SCOPE);
    return $database->delete('permissions', \%where)->rows;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::Groups - User groups and their permission rules

=head1 DESCRIPTION

Groups collect permission rules; users get rights only through the groups
they belong to (see L<Gagnastjori::Service::Authz>). A rule allows or denies
one capability, either globally or for a scope (C<server_id>, C<dbname>,
C<schema>, C<object>, C<kind>). Missing scope columns are stored as C<NULL>
and mean "any".

=cut

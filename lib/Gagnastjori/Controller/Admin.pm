package Gagnastjori::Controller::Admin;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::JSON qw(decode_json);

use Gagnastjori::Model::AuditLog;
use Gagnastjori::Service::Authz;
use Gagnastjori::Service::DDL qw(ddl_kinds);

# Administration of users, groups, their permissions and the audit log
# (docs/berechtigungskonzept.md section 11). Every route needs app.admin;
# server profiles are managed by Gagnastjori::Controller::Connection.
#
#   GET    /api/admin/users                    users with their groups
#   POST   /api/admin/users                    { username, password, is_admin?, group_ids? }
#   PUT    /api/admin/users/:user_id           { password?, is_admin?, disabled? }
#   DELETE /api/admin/users/:user_id
#   PUT    /api/admin/users/:user_id/groups    [group ids]
#   GET    /api/admin/groups                   groups with member count
#   POST   /api/admin/groups                   { name, description? }
#   PUT    /api/admin/groups/:group_id         { name?, description? }
#   DELETE /api/admin/groups/:group_id
#   GET    /api/admin/groups/:group_id/permissions
#          → { group, rules, members, capabilities: [{name, scope}], kinds }
#   PUT    /api/admin/groups/:group_id/permissions   [{capability, effect, server_id?, dbname?, schema?, object?, kind?}]
#   GET    /api/admin/audit?category=&user_id=&action=&capability=&from=&to=&search=&limit=&offset=
#          → { entries: [{id, at, user_id, username, action, capability, target}], has_more }
#
# The last enabled administrator can neither lose that role nor be disabled
# or deleted. Changes of groups, rights, roles and passwords end the
# connections and terminals of the users concerned and are audited. A new
# password, disabling and deleting also end the login sessions (Model::Users).

my $MAX_NAME        = 64;
my $MAX_GROUP_NAME  = 100;
my $MAX_DESCRIPTION = 500;
my $MAX_RULES       = 1000;
my $MAX_AUDIT       = 500;

# Bounds of the audit filter: 2026-12-01 or 2026-12-01T10:30[:00[.123]][Z]
my $DATE = qr/\d{4}-\d{2}-\d{2}/x;
my $TIME = qr/\d{2}:\d{2}(?::\d{2}(?:[.]\d+)?)?Z?/x;

# --- Users -------------------------------------------------------------

sub list_users ($self) {
    return $self->render('json' => [map { $self->_user_json($_) } @{$self->users->list}]);
}

sub create_user ($self) {
    my $json = $self->_object or return;
    my %fields;
    my $username = $json->{'username'};
    $fields{'username'} = 'is required (1 to 64 characters, no control characters)' if !_name($username, $MAX_NAME);
    $fields{'username'} //= 'already exists' if $self->users->find_by_username($username);
    my $policy = $self->passwords->check_policy($json->{'password'});
    $fields{'password'} = $policy                 if $policy;
    $fields{'is_admin'} = 'must be true or false' if exists $json->{'is_admin'} && !_boolean($json->{'is_admin'});
    my @group_ids = $self->_group_ids($json->{'group_ids'} // [], \%fields);
    return $self->_invalid(\%fields) if %fields;

    my $id = $self->users->add($username, $self->passwords->hash($json->{'password'}), 'is_admin' => $json->{'is_admin'} ? 1 : 0);
    $self->groups->set_user_groups($id, @group_ids);
    $self->audit(
        'admin.user_add',
        {'user' => $username, 'admin' => $json->{'is_admin'} ? 1 : 0, 'groups' => $self->_group_names(@group_ids)},
    );
    return $self->render('status' => 201, 'json' => $self->_user_json($self->users->find($id)));
}

sub update_user ($self) {
    my $user = $self->_user   or return;
    my $json = $self->_object or return;
    my %fields;
    if (exists $json->{'password'}) {
        my $policy = $self->passwords->check_policy($json->{'password'});
        $fields{'password'} = $policy if $policy;
    }
    for my $flag (qw(is_admin disabled)) {
        $fields{$flag} = 'must be true or false' if exists $json->{$flag} && !_boolean($json->{$flag});
    }
    return $self->_invalid(\%fields) if %fields;

    my $demoted  = exists $json->{'is_admin'} && !$json->{'is_admin'} && $user->{'is_admin'};
    my $disabled = exists $json->{'disabled'} && $json->{'disabled'}  && !$user->{'disabled'};
    return if ($demoted || $disabled) && !$self->_keep_an_admin($user);

    my $users = $self->users;
    if (exists $json->{'password'}) {

        # The own session goes on, all others of the user end
        my $keep = $user->{'id'} == $self->current_user->{'id'} ? $self->session_id : undef;
        $users->change_password($user->{'id'}, $self->passwords->hash($json->{'password'}), $keep);
        $self->audit('admin.user_password', {'user' => $user->{'username'}});
        $self->rights_changed($user->{'id'});
    }
    if (exists $json->{'is_admin'} && ($json->{'is_admin'} ? 1 : 0) != $user->{'is_admin'}) {
        $users->set_admin($user->{'id'}, $json->{'is_admin'});
        $self->audit('admin.user_admin', {'user' => $user->{'username'}, 'admin' => $json->{'is_admin'} ? 1 : 0});
        $self->rights_changed($user->{'id'});
    }
    if (exists $json->{'disabled'} && ($json->{'disabled'} ? 1 : 0) != $user->{'disabled'}) {
        $users->set_disabled($user->{'id'}, $json->{'disabled'});
        $self->audit($json->{'disabled'} ? 'admin.user_disable' : 'admin.user_enable', {'user' => $user->{'username'}});
        $self->rights_changed($user->{'id'});
    }
    return $self->render('json' => $self->_user_json($users->find($user->{'id'})));
}

sub remove_user ($self) {
    my $user = $self->_user or return;
    return $self->reply->json_error(422, 'You cannot delete your own account') if $user->{'id'} == $self->current_user->{'id'};
    return                                                                     if !$self->_keep_an_admin($user);
    $self->rights_changed($user->{'id'});
    $self->users->remove($user->{'id'});
    $self->audit('admin.user_delete', {'user' => $user->{'username'}});
    return $self->rendered(204);
}

sub set_user_groups ($self) {
    my $user = $self->_user or return;
    my $list = $self->req->json;
    return $self->reply->json_error(400, 'Invalid request', 'detail' => 'Expected a list of group ids') if ref $list ne 'ARRAY';
    my %fields;
    my @group_ids = $self->_group_ids($list, \%fields);
    return $self->_invalid(\%fields) if %fields;
    $self->groups->set_user_groups($user->{'id'}, @group_ids);
    $self->rights_changed($user->{'id'});
    $self->audit('admin.user_groups', {'user' => $user->{'username'}, 'groups' => $self->_group_names(@group_ids)});
    return $self->render('json' => $self->_user_json($self->users->find($user->{'id'})));
}

# --- Groups ------------------------------------------------------------

sub list_groups ($self) {
    return $self->render('json' => [map { _group_json($_) } @{$self->groups->list}]);
}

sub create_group ($self) {
    my $json   = $self->_object or return;
    my %fields = $self->_group_fields($json, 1);
    return $self->_invalid(\%fields) if %fields;
    my $id = $self->groups->add($json->{'name'}, _description($json->{'description'}));
    $self->audit('admin.group_add', {'group' => $json->{'name'}});
    return $self->render('status' => 201, 'json' => _group_json($self->_group_with_count($id)));
}

sub update_group ($self) {
    my $group  = $self->_group  or return;
    my $json   = $self->_object or return;
    my %fields = $self->_group_fields($json, 0, $group->{'id'});
    return $self->_invalid(\%fields) if %fields;
    my %changes = (
        (exists $json->{'name'}        ? ('name'        => $json->{'name'})                      : ()),
        (exists $json->{'description'} ? ('description' => _description($json->{'description'})) : ()),
    );
    $self->groups->update($group->{'id'}, \%changes);
    $self->audit('admin.group_update', {'group' => $group->{'name'}, %changes});
    return $self->render('json' => _group_json($self->_group_with_count($group->{'id'})));
}

sub remove_group ($self) {
    my $group   = $self->_group or return;
    my @members = map { $_->{'id'} } @{$self->groups->members($group->{'id'})};
    $self->groups->remove($group->{'id'});
    $self->rights_changed(@members);
    $self->audit('admin.group_delete', {'group' => $group->{'name'}});
    return $self->rendered(204);
}

# Rules and members of a group plus what the rule editor offers
sub group_permissions ($self) {
    my $group = $self->_group or return;
    my $class = 'Gagnastjori::Service::Authz';
    return $self->render(
        'json' => {
            'group'        => _group_json($self->_group_with_count($group->{'id'})),
            'rules'        => [map { _rule_json($_) } @{$self->groups->rules($group->{'id'})}],
            'members'      => [map { {'id'   => $_->{'id'}, 'username' => $_->{'username'}} } @{$self->groups->members($group->{'id'})}],
            'capabilities' => [map { {'name' => $_,         'scope'    => $class->narrowest_scope($_)} } $class->capabilities],
            'kinds'        => [grep { $_ ne 'role' } ddl_kinds()],
        },
    );
}

sub set_group_permissions ($self) {
    my $group = $self->_group or return;
    my $list  = $self->req->json;
    return $self->reply->json_error(400, 'Invalid request', 'detail' => 'Expected a list of rules')
        if ref $list ne 'ARRAY' || @{$list} > $MAX_RULES;
    my (%fields, %seen, @rules);
    for my $index (0 .. $#{$list}) {
        my $entry = $list->[$index];
        if (ref $entry ne 'HASH') { $fields{$index} = 'must be an object'; next; }
        my %rule = map { $_ => $entry->{$_} }
            grep { defined $entry->{$_} && $entry->{$_} ne q{} } qw(capability effect server_id dbname schema object kind);
        my $error = Gagnastjori::Service::Authz->rule_error(\%rule);
        $error //= 'unknown server profile' if defined $rule{'server_id'} && !$self->servers->find($rule{'server_id'});
        my $key = join "\0", map { $rule{$_} // q{} } qw(capability server_id dbname schema object kind);
        $error //= 'same capability and scope twice' if $seen{$key}++;
        if ($error) { $fields{$index} = $error; next; }
        push @rules, \%rule;
    }
    return $self->_invalid(\%fields) if %fields;

    $self->groups->replace_rules($group->{'id'}, \@rules);
    $self->rights_changed(map { $_->{'id'} } @{$self->groups->members($group->{'id'})});
    $self->audit('admin.permissions', {'group' => $group->{'name'}, 'rules' => scalar @rules});
    return $self->group_permissions;
}

# --- Audit log -----------------------------------------------------------

sub audit_entries ($self) {
    my %filter;
    my $category = $self->param('category');
    return $self->_invalid({'category' => 'must be one of ' . join ', ', Gagnastjori::Model::AuditLog->categories})
        if defined $category && $category ne q{} && !grep { $_ eq $category } Gagnastjori::Model::AuditLog->categories;
    $filter{'category'} = $category if defined $category && $category ne q{};
    for my $name (qw(user_id limit offset)) {
        my $value = $self->param($name) // next;
        next                                                                if $value eq q{};
        return $self->_invalid({$name => 'must be a non-negative integer'}) if $value !~ m/\A\d{1,9}\z/x;
        $filter{$name} = $value + 0;
    }
    for my $name (qw(from to)) {
        my $value = $self->param($name) // next;
        next if $value eq q{};
        return $self->_invalid({$name => 'must be a date (YYYY-MM-DD) or time (YYYY-MM-DDTHH:MM...)'})
            if $value !~ m/\A$DATE(?:T$TIME)?\z/x;
        $filter{$name} = $value;
    }
    for my $name (qw(action capability search)) {
        my $value = $self->param($name) // next;
        $filter{$name} = $value if $value ne q{} && length $value <= 200;
    }
    my $limit   = $filter{'limit'} && $filter{'limit'} <= $MAX_AUDIT ? $filter{'limit'} : 100;
    my $entries = $self->audit_log->list(%filter, 'limit' => $limit + 1);
    my $more    = @{$entries} > $limit;
    splice @{$entries}, $limit if $more;
    for my $entry (@{$entries}) {
        my $target = $entry->{'target'};
        $entry->{'target'} = defined $target ? (eval { decode_json($target) } // $target) : undef;
    }
    return $self->render('json' => {'entries' => $entries, 'has_more' => $more ? \1 : \0});
}

# --- Helpers -------------------------------------------------------------

sub _user_json ($self, $user) {
    return {
        'id'         => $user->{'id'},
        'username'   => $user->{'username'},
        'is_admin'   => $user->{'is_admin'} ? \1 : \0,
        'disabled'   => $user->{'disabled'} ? \1 : \0,
        'created_at' => $user->{'created_at'},
        'groups'     => $self->groups->of_user($user->{'id'}),
    };
}

sub _group_json ($group) {
    return {map { $_ => $group->{$_} } qw(id name description members created_at)};
}

sub _group_with_count ($self, $id) {
    my ($group) = grep { $_->{'id'} == $id } @{$self->groups->list};
    return $group;
}

sub _rule_json ($rule) {
    return {map { $_ => $rule->{$_} } qw(id capability effect server_id dbname schema object kind)};
}

sub _user ($self) {
    my $id   = $self->param('user_id');
    my $user = $id =~ m/\A\d+\z/x ? $self->users->find($id) : undef;
    return $user if $user;
    $self->reply->json_error(404, 'User not found');
    return;
}

sub _group ($self) {
    my $id    = $self->param('group_id');
    my $group = $id =~ m/\A\d+\z/x ? $self->groups->find($id) : undef;
    return $group if $group;
    $self->reply->json_error(404, 'Group not found');
    return;
}

sub _object ($self) {
    my $json = $self->req->json;
    return $json if ref $json eq 'HASH';
    $self->reply->json_error(400, 'Invalid request', 'detail' => 'JSON object expected');
    return;
}

sub _invalid ($self, $fields) {
    return $self->reply->json_error(422, 'Validation failed', 'fields' => $fields);
}

# Group ids of a list, each existing; errors go to $fields->{group_ids}
sub _group_ids ($self, $list, $fields) {
    if (ref $list ne 'ARRAY' || grep { !defined $_ || ref $_ || $_ !~ m/\A\d+\z/x } @{$list}) {
        $fields->{'group_ids'} = 'must be a list of group ids';
        return;
    }
    my @unknown = grep { !$self->groups->find($_) } @{$list};
    $fields->{'group_ids'} = "unknown group: @unknown" if @unknown;
    my %seen;
    return grep { !$seen{$_}++ } @{$list};
}

sub _group_names ($self, @ids) {
    return [map { $self->groups->find($_)->{'name'} } @ids];
}

sub _group_fields ($self, $json, $creating, $except_id = 0) {
    my %fields;
    if ($creating || exists $json->{'name'}) {
        my $name = $json->{'name'};
        if (!_name($name, $MAX_GROUP_NAME)) {
            $fields{'name'} = 'is required (1 to 100 characters, no control characters)';
        } elsif (my $clash = $self->groups->find_by_name($name)) {
            $fields{'name'} = 'already exists' if $clash->{'id'} != $except_id;
        }
    }
    my $description = $json->{'description'};
    $fields{'description'} = 'must be text of at most 500 characters'
        if defined $description && (ref $description || length $description > $MAX_DESCRIPTION);
    return %fields;
}

# The last enabled administrator stays one (renders 422 and returns false)
sub _keep_an_admin ($self, $user) {
    return 1 if !$user->{'is_admin'} || $user->{'disabled'} || $self->users->count_active_admins($user->{'id'});
    $self->reply->json_error(
        422, 'The last enabled administrator must stay one',
        'detail' => qq{"$user->{'username'}" is the only enabled administrator},
    );
    return 0;
}

sub _name ($value, $max) {
    return defined $value && !ref $value && $value =~ m/\A\S(?:.*\S)?\z/xs && length $value <= $max && $value !~ m/[\x00-\x1f\x7f]/x;
}

sub _description ($value) {
    return defined $value && $value =~ m/\S/x ? $value : undef;
}

sub _boolean ($value) {
    return !ref $value ? defined $value && $value =~ m/\A[01]\z/x : ref $value eq 'JSON::PP::Boolean';
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::Admin - Users, groups, permissions and audit log

=head1 DESCRIPTION

JSON API of the administration (capability C<app.admin>): users with their
groups, groups with their permission rules (validated with
L<Gagnastjori::Service::Authz/rule_error>) and the filterable audit log.
The last enabled administrator is kept; changes end the connections and
psql terminals of the users concerned.

=cut

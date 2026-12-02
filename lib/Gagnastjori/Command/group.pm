package Gagnastjori::Command::group;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Command';
use Carp       qw(croak);
use Mojo::Util qw(getopt);
use Gagnastjori::Service::Authz;

has 'description' => 'Manage user groups and their permissions';
has 'usage'       => sub ($self) { $self->extract_usage; };

sub run ($self, @args) {
    my %options;
    getopt \@args,
        'description=s' => \$options{'description'},
        map { ("$_=s" => \$options{$_}) } qw(server db schema object kind);
    my ($action, @rest) = @args;

    my %actions = (
        'list'   => \&_list,
        'add'    => \&_add,
        'delete' => \&_delete,
        'show'   => \&_show,
        'grant'  => \&_grant,
        'deny'   => \&_deny,
        'revoke' => \&_revoke,
        'join'   => \&_join,
        'leave'  => \&_leave,
    );
    my $handler = $actions{$action // q{}} or croak $self->usage;
    return $self->$handler(\%options, @rest);
}

sub _list ($self, @ignored) {
    for my $group (@{$self->app->groups->list}) {
        say join "\t", $group->{'id'}, $group->{'name'}, $group->{'members'}, $group->{'description'} // q{};
    }
    return;
}

sub _add ($self, $options, $name = undef, @ignored) {
    croak $self->usage unless defined $name && length $name;
    my $groups = $self->app->groups;
    die qq{Group "$name" already exists\n} if $groups->find_by_name($name);
    my $id = $groups->add($name, $options->{'description'});
    $self->_audit('admin.group_add', {'group' => $name});
    say qq{Created group "$name" (id $id)};
    return;
}

sub _delete ($self, $options, $name = undef, @ignored) {
    my $group = $self->_group($name);
    $self->app->groups->remove($group->{'id'});
    $self->_audit('admin.group_delete', {'group' => $group->{'name'}});
    say qq{Deleted group "$group->{'name'}" including its permissions};
    return;
}

# Rules ("allow"/"deny" capability [scope]) and members of a group
sub _show ($self, $options, $name = undef, @ignored) {
    my $group  = $self->_group($name);
    my $groups = $self->app->groups;
    say qq{Group "$group->{'name'}"} . (defined $group->{'description'} ? " - $group->{'description'}" : q{});
    say 'Permissions:';
    for my $rule (@{$groups->rules($group->{'id'})}) {
        say join(q{ }, q{ }, $rule->{'effect'}, $rule->{'capability'}) . $self->_scope_text($rule);
    }
    say 'Members:';
    say "  $_->{'username'}" for @{$groups->members($group->{'id'})};
    return;
}

sub _grant ($self, $options, $name = undef, @capabilities) {
    return $self->_set_rules('allow', $options, $name, @capabilities);
}

sub _deny ($self, $options, $name = undef, @capabilities) {
    return $self->_set_rules('deny', $options, $name, @capabilities);
}

sub _revoke ($self, $options, $name = undef, @capabilities) {
    my $group = $self->_group($name);
    my @known = $self->_capabilities(@capabilities);
    my $scope = $self->_scope($options);
    my $where = $self->_scope_text($scope);
    for my $capability (@known) {
        my $removed = $self->app->groups->remove_rule($group->{'id'}, $capability, $scope);
        say $removed ? "Removed $capability$where" : "$capability$where was not set";
    }
    $self->_audit('admin.revoke', {'group' => $group->{'name'}, 'capabilities' => \@known, %{$scope}});
    return;
}

# Rules globally or, with --server [--db], for a server profile or database
sub _set_rules ($self, $effect, $options, $name, @capabilities) {
    my $group  = $self->_group($name);
    my @known  = $self->_capabilities(@capabilities);
    my $scope  = $self->_scope($options);
    my @errors = map { Gagnastjori::Service::Authz->scope_error($_, $scope) // () } @known;
    die join(qq{\n}, @errors) . qq{\n} if @errors;
    $self->app->groups->set_rule($group->{'id'}, $_, $effect, $scope) for @known;
    $self->_audit("admin.$effect", {'group' => $group->{'name'}, 'capabilities' => \@known, %{$scope}});
    say ucfirst($effect) . qq{ for "$group->{'name'}": @known} . $self->_scope_text($scope);
    return;
}

# {server_id, dbname} from --server NAME|ID and --db NAME
sub _scope ($self, $options) {
    return Gagnastjori::Service::Authz->scope_from_options($self->app->servers, $options);
}

# " on server NAME, database DB, ..." (empty for global rules)
sub _scope_text ($self, $scope) {
    my %label = ('dbname' => 'database', 'schema' => 'schema', 'object' => 'object', 'kind' => 'kind');
    my @parts = map { qq{$label{$_} "$scope->{$_}"} } grep { defined $scope->{$_} } qw(dbname schema object kind);
    if (defined $scope->{'server_id'}) {
        my $server = $self->app->servers->find($scope->{'server_id'});
        unshift @parts, 'server "' . ($server ? $server->{'name'} : $scope->{'server_id'}) . q{"};
    }
    return @parts ? ' on ' . join ', ', @parts : q{};
}

sub _join ($self, $options, $name = undef, @usernames) {
    my $group = $self->_group($name);
    my @users = $self->_users(@usernames);
    $self->app->groups->add_member($group->{'id'}, $_->{'id'}) for @users;
    $self->_audit('admin.group_join', {'group' => $group->{'name'}, 'users' => [map { $_->{'username'} } @users]});
    say qq{Added to "$group->{'name'}": } . join ', ', map { $_->{'username'} } @users;
    return;
}

sub _leave ($self, $options, $name = undef, @usernames) {
    my $group = $self->_group($name);
    my @users = $self->_users(@usernames);
    $self->app->groups->remove_member($group->{'id'}, $_->{'id'}) for @users;
    $self->_audit('admin.group_leave', {'group' => $group->{'name'}, 'users' => [map { $_->{'username'} } @users]});
    say qq{Removed from "$group->{'name'}": } . join ', ', map { $_->{'username'} } @users;
    return;
}

sub _group ($self, $name) {
    croak $self->usage unless defined $name && length $name;
    return $self->app->groups->find_by_name($name) // die qq{Group "$name" not found\n};
}

sub _users ($self, @usernames) {
    croak $self->usage unless @usernames;
    return map { $self->app->users->find_by_username($_) // die qq{User "$_" not found\n} } @usernames;
}

sub _capabilities ($self, @capabilities) {
    croak $self->usage unless @capabilities;
    my @unknown = grep { !Gagnastjori::Service::Authz->is_capability($_) } @capabilities;
    die "Unknown permission: @unknown\nKnown: @{[Gagnastjori::Service::Authz->capabilities]}\n" if @unknown;
    return @capabilities;
}

sub _audit ($self, $action, $target) {
    $self->app->audit_log->add({'action' => $action, 'target' => {%{$target}, 'via' => 'cli'}});
    return;
}

1;

=encoding utf8

=head1 SYNOPSIS

  Usage: APPLICATION group list
         APPLICATION group add NAME [--description TEXT]
         APPLICATION group delete NAME
         APPLICATION group show NAME
         APPLICATION group grant|deny|revoke NAME PERMISSION ...
                     [--server SERVER [--db DATABASE [--schema SCHEMA [--object OBJECT]]]] [--kind KIND]
         APPLICATION group join|leave NAME USERNAME ...

    ./bin/gagnastjori group add Support --description 'First-level support'
    ./bin/gagnastjori group grant Support tree.browse monitor.view monitor.cancel
    ./bin/gagnastjori group deny Developer terminal.use
    ./bin/gagnastjori group grant Analyst data.read --server Prod --db shop
    ./bin/gagnastjori group deny Analyst tree.browse --server Prod --db hr
    ./bin/gagnastjori group grant Dev ddl.drop --server Prod --db shop --schema sales --object 'tmp_*'
    ./bin/gagnastjori group deny Dev ddl.drop --kind table
    ./bin/gagnastjori group join Support alice bob

  Users get permissions only through their groups (administrators have all).
  "grant" allows, "deny" forbids a permission for the members; a deny wins
  over an allow of another group. "revoke" removes the rule with exactly
  this scope again.

  Without --server a rule applies globally, with --server (name or id) to
  one server profile, with --db, --schema and --object to one database,
  schema or object of it ("*" at the end matches a prefix, e.g. --object
  'tmp_*'). --kind limits ddl.* to one object kind (table, index, view, ...).
  The most specific rule wins. Objects without tree.browse are hidden and
  answer 404. Some permissions
  cannot be narrowed that far: terminal.use, monitor.*, serverlog.* and
  role.manage apply per server (psql can switch databases with \c: restrict
  them with REVOKE CONNECT in PostgreSQL), app.admin and query.history only
  globally.

  Permissions: app.admin tree.browse data.read data.write query.run
  query.history ddl.create ddl.alter ddl.drop ddl.action role.manage
  maintenance.view maintenance.run monitor.view monitor.cancel
  monitor.terminate monitor.repair serverlog.view serverlog.rotate
  terminal.use ai.use ai.sample_rows

=cut

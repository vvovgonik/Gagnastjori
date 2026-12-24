package Gagnastjori::Command::user;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Command';
use Carp          qw(croak);
use Mojo::Util    qw(getopt);
use POSIX         qw(isatty);
use Term::ReadKey qw(ReadMode);
use Gagnastjori::Service::Authz;

has 'description' => 'Manage Gagnastjori user accounts';
has 'usage'       => sub ($self) { $self->extract_usage; };

# Password source for tests; defaults to STDIN / interactive prompt
has 'input' => sub { \*STDIN; };

sub run ($self, @args) {
    my %options = ('group' => []);
    getopt \@args,
        'password-stdin' => \$options{'from_stdin'},
        'admin'          => \$options{'admin'},
        'group=s@'       => $options{'group'},
        map { ("$_=s" => \$options{$_}) } qw(server db schema object kind);
    my ($action, @rest) = @args;

    my %actions = (
        'add'     => \&_add,
        'passwd'  => \&_passwd,
        'delete'  => \&_delete,
        'list'    => \&_list,
        'admin'   => \&_admin,
        'disable' => \&_disable,
        'enable'  => \&_enable,
        'groups'  => \&_groups,
        'can'     => \&_can,
    );
    my $handler = $actions{$action // q{}} or croak $self->usage;
    return $self->$handler(\%options, @rest);
}

# New users get the groups named with --group, otherwise the configured
# permissions.default_group. Without an enabled administrator the new user
# becomes one, so a fresh installation is never locked out.
sub _add ($self, $options, $username = undef, @ignored) {
    croak $self->usage unless defined $username && length $username;
    my $users = $self->app->users;
    die qq{User "$username" already exists\n} if $users->find_by_username($username);

    my @names   = @{$options->{'group'}};
    my $default = ($self->app->config->{'permissions'} // {})->{'default_group'};
    @names = ($default) if !@names && defined $default && length $default;
    my @groups = map { $self->_group($_) } @names;

    my $is_admin = $options->{'admin'} || !$users->count_active_admins;
    my $hash     = $self->_new_password_hash($options->{'from_stdin'});
    my $id       = $users->add($username, $hash, 'is_admin' => $is_admin);
    $self->app->groups->set_user_groups($id, map { $_->{'id'} } @groups);
    $self->_audit('admin.user_add', {'user' => $username, 'admin' => $is_admin ? 1 : 0, 'groups' => [map { $_->{'name'} } @groups]});

    say qq{Created user "$username" (id $id)} . ($is_admin ? ' as administrator' : q{});
    say 'Groups: ' . join ', ', map { $_->{'name'} } @groups if @groups;
    return;
}

sub _passwd ($self, $options, $username = undef, @ignored) {
    my $user = $self->_user($username);
    $self->app->users->change_password($user->{'id'}, $self->_new_password_hash($options->{'from_stdin'}));
    $self->_audit('admin.user_password', {'user' => $user->{'username'}});
    say qq{Password changed for "$user->{'username'}" (running sessions ended)};
    return;
}

sub _delete ($self, $options, $username = undef, @ignored) {
    my $user = $self->_user($username);
    $self->_keep_an_admin($user);
    $self->app->users->remove($user->{'id'});
    $self->_audit('admin.user_delete', {'user' => $user->{'username'}});
    say qq{Deleted user "$user->{'username'}" including query history and diagram layouts};
    return;
}

# id, name, created, flags (admin, disabled), groups
sub _list ($self, @ignored) {
    my $groups = $self->app->groups;
    for my $user (@{$self->app->users->list}) {
        my @flags = (($user->{'is_admin'} ? 'admin' : ()), ($user->{'disabled'} ? 'disabled' : ()));
        say join "\t", $user->{'id'}, $user->{'username'}, $user->{'created_at'}, join(q{,}, @flags) || q{-},
            join(q{,}, map { $_->{'name'} } @{$groups->of_user($user->{'id'})}) || q{-};
    }
    return;
}

sub _admin ($self, $options, $username = undef, $state = q{}, @ignored) {
    my $user = $self->_user($username);
    croak $self->usage if $state !~ m/\A(?:on|off)\z/x;
    my $enable = $state eq 'on';
    $self->_keep_an_admin($user) if !$enable;
    $self->app->users->set_admin($user->{'id'}, $enable);
    $self->_audit('admin.user_admin', {'user' => $user->{'username'}, 'admin' => $enable ? 1 : 0});
    say qq{"$user->{'username'}" is } . ($enable ? 'an administrator now' : 'no administrator any more');
    return;
}

sub _disable ($self, $options, $username = undef, @ignored) {
    my $user = $self->_user($username);
    $self->_keep_an_admin($user);
    $self->app->users->set_disabled($user->{'id'}, 1);
    $self->_audit('admin.user_disable', {'user' => $user->{'username'}});
    say qq{Disabled "$user->{'username'}" (running sessions ended)};
    return;
}

sub _enable ($self, $options, $username = undef, @ignored) {
    my $user = $self->_user($username);
    $self->app->users->set_disabled($user->{'id'}, 0);
    $self->_audit('admin.user_enable', {'user' => $user->{'username'}});
    say qq{Enabled "$user->{'username'}"};
    return;
}

# Replaces the groups of a user; without group names lists them
sub _groups ($self, $options, $username = undef, @names) {
    my $user   = $self->_user($username);
    my $groups = $self->app->groups;
    if (@names) {
        my @found = map { $self->_group($_) } @names;
        $groups->set_user_groups($user->{'id'}, map { $_->{'id'} } @found);
        $self->_audit('admin.user_groups', {'user' => $user->{'username'}, 'groups' => [map { $_->{'name'} } @found]});
    }
    say $_->{'name'} for @{$groups->of_user($user->{'id'})};
    return;
}

# Diagnosis: may the user use a capability (globally, or with --server and
# --db on a server profile or database)?
sub _can ($self, $options, $username = undef, $capability = undef, @ignored) {
    my $user = $self->_user($username);
    die "Unknown permission; known: @{[Gagnastjori::Service::Authz->capabilities]}\n"
        if !Gagnastjori::Service::Authz->is_capability($capability);
    my %target = %{Gagnastjori::Service::Authz->scope_from_options($self->app->servers, $options)};
    my $authz  = $self->app->authz;
    my $rules  = $authz->rules($user);
    my $ok     = $authz->allowed($user, $rules, $capability, \%target);
    my $why    = $user->{'disabled'} ? ' (user disabled)' : $user->{'is_admin'} ? ' (administrator)' : q{};
    if (defined $target{'server_id'} && !$user->{'is_admin'}) {
        if (!$self->app->servers->assigned($user->{'id'}, $target{'server_id'})) {
            ($ok, $why) = (0, q{ (server not assigned to any of the user's groups)});
        } elsif (my $hidden = $authz->hidden($user, $rules, \%target)) {
            my ($level) = split m/[ ]/x, $hidden; # "Schema not found" → schema
            ($ok, $why) = (0, ' (' . lc($level) . ' hidden: no tree.browse)');
        }
    }
    say(($ok ? 'yes' : 'no') . $why);
    return;
}

sub _user ($self, $username) {
    croak $self->usage unless defined $username && length $username;
    return $self->app->users->find_by_username($username) // die qq{User "$username" not found\n};
}

sub _group ($self, $name) {
    return $self->app->groups->find_by_name($name) // die qq{Group "$name" not found\n};
}

# The last enabled administrator can neither be demoted, disabled nor deleted
sub _keep_an_admin ($self, $user) {
    return                                                            if !$user->{'is_admin'} || $user->{'disabled'};
    die qq{"$user->{'username'}" is the last enabled administrator\n} if !$self->app->users->count_active_admins($user->{'id'});
    return;
}

sub _audit ($self, $action, $target) {
    $self->app->audit_log->add({'action' => $action, 'target' => {%{$target}, 'via' => 'cli'}});
    return;
}

sub _new_password_hash ($self, $from_stdin) {
    my $password;
    if ($from_stdin) {
        $password = $self->_read_line;
    } else {
        $password = $self->_prompt('Password: ');
        my $again = $self->_prompt('Repeat password: ');
        die "Passwords do not match\n" unless defined $password && defined $again && $password eq $again;
    }

    my $passwords = $self->app->passwords;
    if (my $error = $passwords->check_policy($password)) { die "$error\n"; }
    return $passwords->hash($password);
}

sub _read_line ($self) {
    my $input = $self->input;
    my $line  = readline $input;
    return unless defined $line;
    chomp $line;
    utf8::decode($line);
    return $line;
}

sub _prompt ($self, $label) {
    die "No terminal; use --password-stdin\n" unless isatty($self->input);
    print {*STDERR} $label;
    ReadMode('noecho', $self->input);
    my $line = eval { $self->_read_line };
    ReadMode('restore', $self->input);
    print {*STDERR} "\n";
    return $line;
}

1;

=encoding utf8

=head1 SYNOPSIS

  Usage: APPLICATION user add USERNAME [--admin] [--group GROUP ...] [--password-stdin]
         APPLICATION user passwd USERNAME [--password-stdin]
         APPLICATION user delete USERNAME
         APPLICATION user list
         APPLICATION user admin USERNAME on|off
         APPLICATION user disable|enable USERNAME
         APPLICATION user groups USERNAME [GROUP ...]
         APPLICATION user can USERNAME PERMISSION [--server SERVER [--db DATABASE [--schema S [--object O]]]] [--kind K]

    ./bin/gagnastjori user add admin
    echo 'long secret password' | ./bin/gagnastjori user add alice --group Analyst --password-stdin
    ./bin/gagnastjori user groups alice Analyst Viewer
    ./bin/gagnastjori user can alice terminal.use
    ./bin/gagnastjori user can alice data.read --server Prod --db shop

  Options:
    --admin            Administrator: may do everything (the first user
                       becomes one automatically)
    --group GROUP      Member of this group (repeatable); default: the
                       configured permissions.default_group
    --password-stdin   Read the password from the first line of STDIN
                       instead of prompting (never pass it as argument)
    --server SERVER    "can": check on this server profile (name or id)
    --db DATABASE      "can": check on this database of the server
    --schema, --object, --kind
                       "can": check on this schema, object or object kind

  "groups" replaces the groups of the user with the given ones, or lists
  them. The last enabled administrator can neither lose that role nor be
  disabled or deleted.

=cut

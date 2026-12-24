package Gagnastjori::Command::server;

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

has 'description' => 'Manage server profiles, their logins and their groups';
has 'usage'       => sub ($self) { $self->extract_usage; };

# Password source for tests; defaults to STDIN / interactive prompt
has 'input' => sub { \*STDIN; };

my $MAX_PASSWORD = 1024;

sub run ($self, @args) {
    my %options;
    getopt \@args,
        'name=s'         => \$options{'name'},
        'host=s'         => \$options{'host'},
        'port=i'         => \$options{'port'},
        'db=s'           => \$options{'maintenance_db'},
        'ssl-mode=s'     => \$options{'ssl_mode'},
        'login=s'        => \$options{'login'},
        'credential=s'   => \$options{'credential'},
        'priority=i'     => \$options{'priority'},
        'default'        => \$options{'default'},
        'no-password'    => \$options{'no_password'},
        'password-stdin' => \$options{'from_stdin'};
    my ($action, @rest) = @args;

    my %actions = (
        'list'       => \&_list,
        'show'       => \&_show,
        'add'        => \&_add,
        'edit'       => \&_edit,
        'delete'     => \&_delete,
        'credential' => \&_credential,
        'assign'     => \&_assign,
        'unassign'   => \&_unassign,
    );
    my $handler = $actions{$action // q{}} or croak $self->usage;
    return $self->$handler(\%options, @rest);
}

sub _list ($self, @ignored) {
    for my $server (@{$self->app->servers->list}) {
        my $access = $self->app->servers->access($server->{'id'});
        say join "\t", $server->{'id'}, $server->{'name'}, "$server->{'host'}:$server->{'port'}/$server->{'maintenance_db'}",
            join(q{,}, map { $_->{'group_name'} } @{$access}) || q{-};
    }
    return;
}

sub _show ($self, $options, $name = undef, @ignored) {
    my $server = $self->_server($name);
    my $app    = $self->app;
    say qq{Server "$server->{'name'}" (id $server->{'id'}): $server->{'host'}:$server->{'port'}, } .
        "database $server->{'maintenance_db'}, sslmode $server->{'ssl_mode'}";
    say 'Credentials:';
    for my $credential (@{$app->server_credentials->list($server->{'id'})}) {
        say join q{ }, q{ }, $credential->{'name'}, "login=$credential->{'username'}",
            ($credential->{'has_password'} ? 'password' : 'no-password'), ($credential->{'is_default'} ? 'default' : ());
    }
    say 'Groups:';
    say "  $_->{'group_name'} credential=$_->{'credential_name'} priority=$_->{'priority'}" for @{$app->servers->access($server->{'id'})};
    return;
}

# New profile with its default credential "default"
sub _add ($self, $options, $name = undef, @ignored) {
    croak $self->usage unless defined $name && length $name && defined $options->{'host'} && defined $options->{'login'};
    my $servers = $self->app->servers;
    die qq{Server "$name" already exists\n} if $servers->find_by_name($name);
    my %profile = (
        'name'           => $name,
        'host'           => $options->{'host'},
        'port'           => $options->{'port'}           // 5432,
        'maintenance_db' => $options->{'maintenance_db'} // 'postgres',
        'ssl_mode'       => $options->{'ssl_mode'}       // 'require',
    );
    $self->_check_profile(\%profile);
    my $password = $self->_password($options);

    my $id = $self->app->add_server(\%profile, {'username' => $options->{'login'}, 'password' => $password});
    $self->_audit('admin.server_add', {'server' => $name});
    say qq{Created server "$name" (id $id)};
    return;
}

sub _edit ($self, $options, $name = undef, @ignored) {
    my $server  = $self->_server($name);
    my %changes = map { defined $options->{$_} ? ($_ => $options->{$_}) : () } qw(name host port maintenance_db ssl_mode);
    croak $self->usage unless %changes;
    if (defined $changes{'name'}) {
        my $clash = $self->app->servers->find_by_name($changes{'name'});
        die qq{Server "$changes{'name'}" already exists\n} if $clash && $clash->{'id'} != $server->{'id'};
    }
    $self->_check_profile({%{$server}, %changes});
    $self->app->servers->update($server->{'id'}, \%changes);
    $self->_audit('admin.server_update', {'server' => $server->{'name'}, 'changes' => [sort keys %changes]});
    say qq{Changed server "$server->{'name'}"};
    return;
}

sub _delete ($self, $options, $name = undef, @ignored) {
    my $server = $self->_server($name);
    $self->app->servers->remove($server->{'id'});
    $self->_audit('admin.server_delete', {'server' => $server->{'name'}});
    say qq{Deleted server "$server->{'name'}" including its credentials and assignments};
    return;
}

# credential add|passwd|default|delete SERVER NAME
sub _credential ($self, $options, $action = q{}, $name = undef, $credential_name = undef, @ignored) {
    my %actions = (
        'add'     => \&_credential_add,
        'passwd'  => \&_credential_passwd,
        'default' => \&_credential_default,
        'delete'  => \&_credential_delete,
    );
    my $handler = $actions{$action} or croak $self->usage;
    croak $self->usage unless defined $credential_name && length $credential_name;
    return $self->$handler($options, $self->_server($name), $credential_name);
}

sub _credential_add ($self, $options, $server, $name) {
    croak $self->usage unless defined $options->{'login'} && length $options->{'login'};
    my $credentials = $self->app->server_credentials;
    die qq{Credential "$name" already exists\n} if $credentials->find_by_name($server->{'id'}, $name);
    my $password = $self->_password($options);
    my $id       = $credentials->add($server->{'id'}, {'name' => $name, 'username' => $options->{'login'}});
    $self->_save_password($id, $password);
    $credentials->set_default($server->{'id'}, $id) if $options->{'default'};
    $self->_audit('admin.credential_add', {'server' => $server->{'name'}, 'credential' => $name});
    say qq{Added credential "$name" to "$server->{'name'}"};
    return;
}

sub _credential_passwd ($self, $options, $server, $name) {
    my $credential = $self->_credential_of($server, $name);
    $self->_save_password($credential->{'id'}, $self->_password($options));
    $self->_audit('admin.credential_update', {'server' => $server->{'name'}, 'credential' => $credential->{'name'}});
    say qq{Password of "$credential->{'name'}" changed};
    return;
}

sub _credential_default ($self, $options, $server, $name) {
    my $credential = $self->_credential_of($server, $name);
    $self->app->server_credentials->set_default($server->{'id'}, $credential->{'id'});
    $self->_audit('admin.credential_update', {'server' => $server->{'name'}, 'credential' => $credential->{'name'}, 'default' => 1});
    say qq{"$credential->{'name'}" is the default credential of "$server->{'name'}" now};
    return;
}

sub _credential_delete ($self, $options, $server, $name) {
    my $credential = $self->_credential_of($server, $name);
    $self->app->server_credentials->remove($server->{'id'}, $credential->{'id'});
    $self->_audit('admin.credential_delete', {'server' => $server->{'name'}, 'credential' => $credential->{'name'}});
    say qq{Deleted credential "$credential->{'name'}" and its assignments};
    return;
}

# The group's members use the server with the credential (default: the
# default credential); the highest priority wins for members of several groups
sub _assign ($self, $options, $name = undef, $group_name = undef, @ignored) {
    my $server      = $self->_server($name);
    my $group       = $self->_group($group_name);
    my $credentials = $self->app->server_credentials;
    my $credential  = defined $options->{'credential'} ? $self->_credential_of($server, $options->{'credential'}) :
        $credentials->default_of($server->{'id'}) // die qq{Server "$server->{'name'}" has no credential\n};
    my $priority = $options->{'priority'} // 0;
    $self->app->servers->assign($server->{'id'}, $group->{'id'}, $credential->{'id'}, $priority);
    $self->_audit(
        'admin.server_access',
        {'server' => $server->{'name'}, 'group' => $group->{'name'}, 'credential' => $credential->{'name'}, 'priority' => $priority},
    );
    say
qq{Group "$group->{'name'}" uses "$server->{'name'}" as "$credential->{'username'}" (credential $credential->{'name'}, priority $priority)};
    return;
}

sub _unassign ($self, $options, $name = undef, $group_name = undef, @ignored) {
    my $server = $self->_server($name);
    my $group  = $self->_group($group_name);
    my $done   = $self->app->servers->unassign($server->{'id'}, $group->{'id'});
    $self->_audit('admin.server_access', {'server' => $server->{'name'}, 'group' => $group->{'name'}, 'removed' => 1}) if $done;
    say $done ? qq{Group "$group->{'name'}" no longer uses "$server->{'name'}"} : 'Not assigned';
    return;
}

sub _server ($self, $name) {
    croak $self->usage unless defined $name && length $name;
    return $self->app->servers->find_by_name($name) // die qq{Server "$name" not found\n};
}

sub _group ($self, $name) {
    croak $self->usage unless defined $name && length $name;
    return $self->app->groups->find_by_name($name) // die qq{Group "$name" not found\n};
}

sub _credential_of ($self, $server, $name) {
    return $self->app->server_credentials->find_by_name($server->{'id'}, $name)
        // die qq{Credential "$name" of "$server->{'name'}" not found\n};
}

# host, port and ssl_mode as the connection manager accepts them
sub _check_profile ($self, $profile) {
    die "Name must be 1-100 characters\n" if !length $profile->{'name'} || length $profile->{'name'} > 100;
    my $ok = eval { $self->app->connmgr->dsn_for($profile); 1 };
    return if $ok;
    my $err     = $@;
    my $message = ref $err && $err->can('detail') ? $err->detail // $err->error : "$err";
    chomp $message;
    die "$message\n";
}

# Password from STDIN (first line) or prompted twice; undef with --no-password
sub _password ($self, $options) {
    return if $options->{'no_password'};
    my $password;
    if ($options->{'from_stdin'}) {
        $password = $self->_read_line;
        die "Password is required on STDIN (or use --no-password)\n" unless defined $password;
    } else {
        $password = $self->_prompt('PostgreSQL password: ');
        my $again = $self->_prompt('Repeat password: ');
        die "Passwords do not match\n" unless defined $password && defined $again && $password eq $again;
    }
    die "Password must be at most $MAX_PASSWORD characters\n" if length $password > $MAX_PASSWORD;
    return $password;
}

sub _save_password ($self, $credential_id, $password) {
    $self->app->set_credential_password($credential_id, $password);
    return;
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
    die "No terminal; use --password-stdin or --no-password\n" unless isatty($self->input);
    print {*STDERR} $label;
    ReadMode('noecho', $self->input);
    my $line = eval { $self->_read_line };
    ReadMode('restore', $self->input);
    print {*STDERR} "\n";
    return $line;
}

sub _audit ($self, $action, $target) {
    $self->app->audit_log->add({'action' => $action, 'target' => {%{$target}, 'via' => 'cli'}});
    return;
}

1;

=encoding utf8

=head1 SYNOPSIS

  Usage: APPLICATION server list
         APPLICATION server show NAME
         APPLICATION server add NAME --host HOST --login ROLE [--port P] [--db DB]
                                [--ssl-mode MODE] [--password-stdin | --no-password]
         APPLICATION server edit NAME [--name NEW] [--host H] [--port P] [--db DB] [--ssl-mode M]
         APPLICATION server delete NAME
         APPLICATION server credential add NAME CREDENTIAL --login ROLE [--default]
                                [--password-stdin | --no-password]
         APPLICATION server credential passwd|default|delete NAME CREDENTIAL
         APPLICATION server assign NAME GROUP [--credential CREDENTIAL] [--priority N]
         APPLICATION server unassign NAME GROUP

    ./bin/gagnastjori server add Prod --host db.example.org --login gs_dba --ssl-mode require
    ./bin/gagnastjori server credential add Prod readonly --login gs_readonly
    ./bin/gagnastjori server assign Prod Analyst --credential readonly
    ./bin/gagnastjori server assign Prod DBA --priority 10

  Server profiles are managed by administrators; users see the profiles
  assigned to one of their groups and connect with the credential (PostgreSQL
  login) of that assignment. For members of several groups the assignment
  with the highest priority wins. Administrators without an assignment use
  the default credential (the first one; "credential default" changes it).

  Options:
    --ssl-mode         disable, allow, prefer, require (default of new profiles),
                       verify-ca or verify-full
    --password-stdin   Read the password from the first line of STDIN
                       instead of prompting (never pass it as argument)
    --no-password      No password (e.g. certificate or trust authentication)

=cut

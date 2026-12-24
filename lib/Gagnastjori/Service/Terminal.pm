package Gagnastjori::Service::Terminal;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;
use Carp qw(croak);
use Cwd  qw(realpath);
use File::Spec;
use Mojo::File qw(path tempdir);
use Mojo::IOLoop;
use Mojo::Util qw(steady_time);

use Gagnastjori::Exception;
use Gagnastjori::Service::Terminal::Process;

has 'connmgr'; # Gagnastjori::Service::ConnMgr: profiles, crypto, connection rules
has 'log';

has 'enabled'      => 0;
has 'psql'         => 'psql';  # program name (searched in PATH) or absolute path
has 'sandbox'      => 'bwrap'; # bwrap | none (no isolation, explicit opt-in)
has 'bwrap'        => 'bwrap';
has 'idle_timeout' => 1800;    # seconds without input until psql is ended
has 'max_sessions' => 3;       # running terminals per app user (and worker)
has 'history_dir';             # absolute; psql history per app user, none if unset
has 'psqlrc';                  # absolute path of a psqlrc for every terminal, none if unset
has 'lang'             => 'C.UTF-8';
has 'application_name' => 'Gagnastjori psql';

# Whether a login session goes on: ($session_id, $user_id) → bool
has 'session_open' => sub {
    return sub ($session_id, $user_id) { return 1; };
};

# Whether the user may use terminals on the server: ($user_id, $server_id) → bool
has 'permitted' => sub {
    return sub ($user_id, $server_id) { return 1; };
};

has 'search_path' => sub { [File::Spec->path]; };

my %SANDBOXES = map { $_ => 1 } qw(none bwrap);

# Program directories visible in the sandbox (read-only; a symbolic link on
# the host, e.g. /bin -> usr/bin, is recreated as one, so that masked files
# below /usr stay masked)
my @SANDBOX_SYSTEM = qw(/usr /bin /sbin /lib /lib32 /lib64);

# The shell psql uses for every escape (\!, \o |cmd, \g |cmd, \copy ...
# program, \e, the pager): system() and popen() run /bin/sh. In the sandbox
# it is replaced by /dev/null, so none of them can start a program.
my @SANDBOX_SHELLS = qw(/bin/sh /usr/bin/sh);

# Seconds after the start of psql (on top of connect_timeout) until the
# passfile is emptied even without output
my $PASSFILE_GRACE = 2;

# Files and directories of /etc that psql, libpq, readline, the pager and
# name resolution need. The rest of /etc (and everything else of the host,
# the application's files included) stays outside the sandbox.
my @SANDBOX_ETC = map { "/etc/$_" } qw(
    alternatives ca-certificates crypto-policies gai.conf group host.conf hosts inputrc krb5.conf
    ld.so.cache ld.so.conf ld.so.conf.d localtime nsswitch.conf passwd pki postgresql-common
    protocols resolv.conf services ssl terminfo
);

# Where the per-terminal files appear inside the sandbox
my $SANDBOX_DIR = '/run/gagnastjori';

# Start psql for a server profile (with the credential user_id is assigned) and database on a new
# pseudo terminal. Returns the running Gagnastjori::Service::Terminal::Process;
# throws Gagnastjori::Exception (401 session ended, 403 permission, 404 server,
# 400 profile, 429 limit, 503 psql/sandbox missing).
sub open_terminal ($self, %args) {
    my ($session_id, $user_id, $server_id) = @args{qw(session_id user_id server_id)};

    # Checked at the handshake, but the client chooses when to send "start"
    Gagnastjori::Exception->throw(401, 'Authentication required') unless $self->session_open->($session_id, $user_id);
    Gagnastjori::Exception->throw(
        403, 'Permission denied',
        'detail' => 'Your account lacks the permission terminal.use',
    ) unless $self->permitted->($user_id, $server_id);

    my $running = grep { $_->user_id == $user_id } values %{$self->{'terminals'} // {}};
    Gagnastjori::Exception->throw(
        429, 'Too many open terminals',
        'detail' => 'Limit is ' . $self->max_sessions . ' per user; close a terminal first',
    ) if $running >= $self->max_sessions;

    my $login    = $self->_login_key($user_id, $server_id);
    my $server   = $self->connmgr->resolve($user_id, $server_id);
    my $password = delete $server->{'password'};
    my $dbname   = $args{'dbname'} // $server->{'maintenance_db'};
    # validates host, port, ssl_mode and maintenance_db; psql gets the database
    # name through PGDATABASE, so it is not part of a DSN here
    $self->connmgr->dsn_for($server);

    my $dir   = tempdir('gagnastjori-psql-XXXXXXXX', 'TMPDIR' => 1);
    my $files = $self->_prepare_files($dir, $server, $password, $user_id);
    my ($argv, $env) = $self->command($server, $dbname, $files);

    my $process = Gagnastjori::Service::Terminal::Process->new(
        'argv'       => $argv,
        'env'        => $env,
        'dir'        => $dir,
        'session_id' => $session_id,
        'user_id'    => $user_id,
        'server_id'  => $server->{'id'},
        'login_key'  => $login,
    );
    $process->start($args{'cols'} // 80, $args{'rows'} // 24);
    $self->_empty_passfile_after_connect($process, $files);

    my $key = refaddr $process;
    $self->{'terminals'}{$key} = $process;
    weaken(my $weak = $self);
    $process->on('exit' => sub ($process, $info) { delete $weak->{'terminals'}{$key} if $weak; return; });
    $self->_start_sweeper;
    $self->log->info("Terminal for server $server->{'id'} (database \"$dbname\") started, pid " . $process->pid) if $self->log;
    return $process;
}

# Program and environment for psql. $files holds host paths: passfile,
# history, psqlrc, home, socket_dir (each may be undef).
sub command ($self, $server, $dbname, $files) {
    my $psql = $self->program($self->psql) or
        Gagnastjori::Exception->throw(503, 'psql not found', 'detail' => 'Install the PostgreSQL client or set terminal.psql');

    my %inside = %{$files};
    my @argv   = ($psql);
    if ($self->sandbox eq 'bwrap') {
        my $bwrap = $self->program($self->bwrap) or
            Gagnastjori::Exception->throw(503, 'bwrap not found', 'detail' => 'Install bubblewrap or set terminal.bwrap');
        my @binds = $self->_sandbox_system;
        for my $name (qw(passfile psqlrc history)) {
            next unless defined $files->{$name};
            $inside{$name} = "$SANDBOX_DIR/$name";
            push @binds, ($name eq 'history' ? '--bind' : '--ro-bind'), $files->{$name}, $inside{$name};
        }
        push @binds, '--ro-bind-try', $files->{'socket_dir'}, $files->{'socket_dir'} if defined $files->{'socket_dir'};
        $inside{'home'} = '/tmp';
        @argv = (
            $bwrap,
            '--die-with-parent', '--unshare-all', '--share-net',
            (map { ('--ro-bind-try', $_, $_) } @SANDBOX_ETC),
            '--proc', '/proc', '--dev', '/dev', '--tmpfs', '/tmp',
            @binds,
            (map { ('--ro-bind', '/dev/null', $_) } $self->shells),
            '--chdir', '/tmp',
            '--',      $psql,
        );
    }
    my $env = $self->environment($server, $dbname, \%inside);

    # Without a shell no pager can start: psql prints directly
    $env->{'PSQL_PAGER'} = q{} if $self->sandbox eq 'bwrap';
    return (\@argv, $env);
}

# bwrap arguments for the system directories: read-only binds, symbolic
# links as links
sub _sandbox_system ($self) {
    my @args;
    for my $dir (@SANDBOX_SYSTEM) {
        if (-l $dir) {
            push @args, '--symlink', readlink($dir), $dir;
        } elsif (-d $dir) {
            push @args, '--ro-bind', $dir, $dir;
        }
    }
    return @args;
}

# Files to mask in the sandbox: what /bin/sh resolves to (bwrap cannot bind
# onto a symbolic link)
sub shells ($self) {
    my %seen;
    return grep { !$seen{$_}++ } map { -e $_ ? realpath($_) // () : () } @SANDBOX_SHELLS;
}

# psql reads the passfile while connecting. Afterwards it is emptied (the
# file inside the sandbox is the same), so the password cannot be read with
# \i, \copy ... from or \lo_import. The first output of psql comes after the
# connection attempt; a timer covers a psql that stays silent.
sub _empty_passfile_after_connect ($self, $process, $files) {
    my $passfile = $files->{'passfile'};
    return if !defined $passfile || !$files->{'own_passfile'};
    my $timer;
    my $empty = sub (@ignored) {
        Mojo::IOLoop->remove($timer) if defined $timer;
        truncate $passfile, 0 if -e $passfile;
        return;
    };
    $process->once('output' => $empty);
    $process->once('exit'   => $empty);
    $timer = Mojo::IOLoop->timer($self->connmgr->connect_timeout + $PASSFILE_GRACE => $empty);
    return;
}

# Environment of psql: connection only via PG* variables (the password via
# PGPASSFILE, never on the command line), nothing inherited from the
# application (master key, AI keys, ...).
sub environment ($self, $server, $dbname, $files) {
    my $home = $files->{'home'} // '/nonexistent';
    my %env  = (
        'PATH'              => '/usr/local/bin:/usr/bin:/bin',
        'HOME'              => $home,
        'TERM'              => 'xterm-256color',
        'COLORTERM'         => 'truecolor',
        'LANG'              => $self->lang,
        'PGHOST'            => $server->{'host'},
        'PGPORT'            => $server->{'port'}     // 5432,
        'PGUSER'            => $server->{'username'} // '',
        'PGDATABASE'        => $dbname,
        'PGSSLMODE'         => $server->{'ssl_mode'} // 'prefer',
        'PGAPPNAME'         => $self->application_name,
        'PGCONNECT_TIMEOUT' => $self->connmgr->connect_timeout,
        'PGPASSFILE'        => $files->{'passfile'} // '/nonexistent/gagnastjori-no-pgpass',
        'PGSYSCONFDIR'      => $home,                                                       # no system pg_service.conf/psqlrc
        'PSQLRC'            => $files->{'psqlrc'}  // '/dev/null',
        'PSQL_HISTORY'      => $files->{'history'} // '/dev/null',
        'PAGER'             => 'less',
        'LESS'              => '-iMRSX',
        'LESSSECURE'        => 1,                                                           # no shell escapes in less
        'LESSHISTFILE'      => '-',
    );
    return \%env;
}

# Absolute path of an executable program (name searched in search_path).
# The directory is resolved (/bin -> /usr/bin on merged-/usr systems: psql
# finds its translations relative to it); the file itself is kept, because
# Debian's /usr/bin/psql is a symlink to a wrapper that dispatches on it.
sub program ($self, $name) {
    return unless defined $name && length $name;
    my @candidates = $name =~ m{/}x ? ($name) : map { "$_/$name" } @{$self->search_path};
    my ($found) = grep { -f && -x _ } @candidates;
    return unless defined $found;
    my $file = path($found);
    my $dir  = realpath($file->dirname->to_string) // return $found;
    return path($dir, $file->basename)->to_string;
}

# End terminals: one, all of a login session (logout) or of a server profile
# (changed or deleted).
sub close_terminal ($self, $process, $reason = 'closed') {
    $process->stop($reason);
    return;
}

sub close_session ($self, $session_id) {
    my @found = grep { ($_->session_id // '') eq ($session_id // '') } values %{$self->{'terminals'} // {}};
    $_->stop('logout') for @found;
    return scalar @found;
}

# End the terminals of a profile (changed, deleted, assignments changed)
sub close_server ($self, $server_id) {
    my @found = grep { $_->server_id == $server_id } values %{$self->{'terminals'} // {}};
    $_->stop('server_changed') for @found;
    return scalar @found;
}

# End the terminals of a user (groups or administrator role changed)
sub close_user ($self, $user_id) {
    my @found = grep { $_->user_id == $user_id } values %{$self->{'terminals'} // {}};
    $_->stop('server_changed') for @found;
    return scalar @found;
}

# End terminals without input for idle_timeout seconds.
sub sweep ($self, $now = steady_time) {
    my @idle = grep { $_->last_input + $self->idle_timeout <= $now } values %{$self->{'terminals'} // {}};
    $_->stop('idle') for @idle;
    return scalar @idle;
}

# End terminals that could not be started again like this: another process
# (command line, other worker) ended the login session, took the permission
# away or changed the connection. Changes made in this process end them at
# once (close_session, close_user, close_server).
sub sweep_access ($self) {
    my $ended = 0;
    for my $process (values %{$self->{'terminals'} // {}}) {
        my $reason = $self->_access_lost($process) // next;
        $process->stop($reason);
        $ended++;
    }
    return $ended;
}

# Reason to end the terminal, undef if everything is as it was at the start
sub _access_lost ($self, $process) {
    my ($user_id, $server_id) = ($process->user_id, $process->server_id);
    return 'logout'         if !$self->session_open->($process->session_id, $user_id);
    return 'server_changed' if !$self->permitted->($user_id, $server_id);

    my $login = eval { $self->_login_key($user_id, $server_id) };
    if (!defined $login) {
        my $err = $@;
        croak $err unless blessed $err && $err->isa('Gagnastjori::Exception'); # not an answer: checked again next time
        return 'server_changed';                                               # profile not assigned any more, no login
    }
    return $login eq $process->login_key ? undef : 'server_changed';
}

# What the user connects to the server with, to notice changes; throws like
# ConnMgr#connection
sub _login_key ($self, $user_id, $server_id) {
    my $connection = $self->connmgr->connection($user_id, $server_id);
    return join "\0", map { $_ // q{} } @{$connection}{qw(host port ssl_mode credential_id username encrypted_password)};
}

sub count ($self) { return scalar keys %{$self->{'terminals'} // {}}; }

# Passfile (0600 in the private temporary directory, removed with it when
# the terminal ends; host:port:*:user:password, so \c to another database
# of the same server works), history file, home directory.
sub _prepare_files ($self, $dir, $server, $password, $user_id) {
    my $home  = $dir->child('home')->make_path({'mode' => oct 700});
    my %files = ('home' => $home->to_string);

    my $host = $server->{'host'} // '';
    $files{'socket_dir'} = $host if $host =~ m{\A/}x;

    if (defined $password && length $password) {
        my $user = $server->{'username'} // '';
        my $line = sub ($host_name) {
            return join(':', map { _pgpass_quote($_) } $host_name, $server->{'port'} // 5432, '*', $user, $password) . "\n";
        };
        my $pass  = $dir->child('pgpass');
        my $lines = $line->($host) . ($host =~ m{\A/}x ? $line->('localhost') : '');
        _write_private($pass, $lines);
        $files{'passfile'}     = $pass->to_string;
        $files{'own_passfile'} = 1;
    } elsif ($self->connmgr->allow_pgpass) {
        my $own = $ENV{'PGPASSFILE'} // (defined $ENV{'HOME'} ? "$ENV{'HOME'}/.pgpass" : undef);
        $files{'passfile'} = $own if defined $own && -f $own;
    }

    if (defined(my $history = $self->history_dir)) {
        my $file = path($history)->make_path({'mode' => oct 700})->child("user-$user_id");
        _write_private($file, '') unless -e $file;
        $files{'history'} = $file->to_string;
    }
    $files{'psqlrc'} = $self->psqlrc if defined $self->psqlrc;
    return \%files;
}

sub _write_private ($file, $content) {
    my $handle = $file->open('>>');
    chmod oct 600, $handle or die "chmod $file: $!\n";
    print {$handle} $content or die "write $file: $!\n";
    close $handle            or die "close $file: $!\n";
    return;
}

sub _pgpass_quote ($value) {
    return ($value // '') =~ s/([\\:])/\\$1/gxr;
}

sub _start_sweeper ($self) {
    return if $self->{'sweeper'};
    weaken(my $weak = $self);
    my $interval = $self->idle_timeout < 60 ? 1 : 10;
    $self->{'sweeper'} = Mojo::IOLoop->recurring(
        $interval => sub ($loop) {
            return unless $weak;
            $weak->sweep;
            $weak->sweep_access;
            $loop->remove(delete $weak->{'sweeper'}) unless %{$weak->{'terminals'} // {}};
            return;
        },
    );
    return;
}

# Configuration errors are fatal at startup. An enabled terminal needs
# bubblewrap unless the sandbox is switched off explicitly (sandbox: none).
sub validate ($self) {
    die 'terminal.sandbox must be one of: ' . join(', ', sort keys %SANDBOXES) . "\n" unless $SANDBOXES{$self->sandbox // ''};
    if ($self->enabled && $self->sandbox eq 'bwrap' && !$self->program($self->bwrap)) {
        die "terminal.enabled needs bubblewrap: install it, set terminal.bwrap, or (not recommended) terminal.sandbox: none\n";
    }
    if ($self->enabled && $self->sandbox eq 'none' && $self->log) {
        $self->log->warn('psql terminal without sandbox (terminal.sandbox: none): users with terminal.use can run ' .
                'shell commands as the application user');
    }
    for my $name (qw(idle_timeout max_sessions)) {
        my $value = $self->$name // '';
        die "terminal.$name must be a positive number\n" if $value !~ m/\A\d+\z/x || $value == 0;
    }
    return $self;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Terminal - psql on a pseudo terminal for the browser

=head1 SYNOPSIS

  my $process = $c->terminals->open_terminal(
    session_id => $c->session_id, user_id => $user->{id},
    server_id  => $server_id, dbname => $dbname, cols => 80, rows => 24);
  $process->on(output => sub ($process, $bytes) { ... });
  $c->terminals->input($process, $bytes);

=head1 DESCRIPTION

Starts C<psql> for a stored server profile (see
L<Gagnastjori::Service::Terminal::Process>). Connection parameters come from
C<PG*> environment variables only; the decrypted password is written to a
passfile (mode 0600) in a private temporary directory that is removed when
the terminal ends; it is emptied as soon as psql has connected, so C<\c>
to another database needs a new terminal. The environment is built from
scratch, so no secret of the application reaches psql.

B<Security:> psql runs shell commands (C<\!>, C<\o |cmd>, C<\copy ...
program>) and reads and writes files (C<\i>, C<\o>, C<\w>) as the
application's operating system user. The terminal is therefore switched off
unless C<terminal.enabled> is set. By default (C<sandbox: bwrap>) psql runs
in a L<bubblewrap|https://github.com/containers/bubblewrap> sandbox: own
namespaces (network shared), read-only system directories and a few files of
C</etc>, a fresh C</tmp>; the application directory, its database and
configuration are not visible. C</bin/sh> is replaced by C</dev/null>, so
no shell escape can start a program (no pager either). C<sandbox: none>
switches all of this off and is logged as a warning.

Terminals end on logout (C<close_session>), when their server profile
changes (C<close_server>), when the user loses the right to use them
(C<close_user>; C<sweep_access> for changes made by another process, e.g. on
the command line), after C<idle_timeout> seconds without input
(C<sweep>), and when the WebSocket closes.

=cut

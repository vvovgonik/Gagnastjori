package Gagnastjori::Service::Terminal::Process;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojo::EventEmitter';
use IO::Pty;
use Mojo::IOLoop;
use Mojo::IOLoop::Stream;
use Mojo::Util qw(steady_time);
use POSIX      qw(WNOHANG);

has 'argv';                                        # [program, args...]
has 'env';                                         # complete environment of the child
has 'dir';                                         # working directory (and owner of the temporary files)
has 'pid';
has 'kill_grace'    => 2;                          # seconds between SIGHUP and SIGKILL
has 'reap_interval' => 0.25;                       # seconds between waitpid checks
has 'last_input'    => sub { return steady_time; };
has 'exit_info';                                   # {code, signal, reason} once the program has ended
has [qw(session_id user_id server_id login_key)];

my @RESET_SIGNALS = qw(HUP INT QUIT PIPE TERM CHLD ALRM USR1 USR2 TTIN TTOU);

# Start the program on a new pseudo terminal of $cols x $rows.
sub start ($self, $cols, $rows) {
    my $pty = IO::Pty->new or die "Cannot allocate a pseudo terminal: $!\n";
    $pty->slave->set_winsize($rows, $cols, 0, 0);

    my $pid = fork;
    die "Cannot fork: $!\n"                                unless defined $pid;
    _exec_child($pty, $self->argv, $self->env, $self->dir) unless $pid;

    $pty->close_slave;
    $self->pid($pid);
    $self->{'pty'} = $pty;

    weaken(my $weak = $self);
    my $stream = Mojo::IOLoop::Stream->new($pty)->timeout(0);
    $stream->on('read' => sub ($stream, $bytes) { $weak->emit('output' => $bytes) if $weak; });

    # Reading the pty master fails with EIO once the program has exited
    $stream->on('error' => sub ($stream, $err) { });
    $stream->on('close' => sub ($stream) { $weak->_closed if $weak; });
    $stream->start;
    $self->{'stream'} = $stream;

    $self->_watch_child($pid);
    return $self;
}

# Keyboard input (bytes) for the program.
sub write ($self, $bytes) { ## no critic (ProhibitBuiltinHomonyms) - stream-like interface
    my $stream = $self->{'stream'} or return $self;
    $self->last_input(steady_time);
    $stream->write($bytes);
    return $self;
}

# New terminal size; the kernel sends SIGWINCH to the program.
sub resize ($self, $cols, $rows) {
    my $pty = $self->{'pty'} or return $self;
    $pty->set_winsize($rows, $cols, 0, 0);
    return $self;
}

# Flow control while the WebSocket cannot keep up.
sub pause ($self) {
    my $stream = $self->{'stream'} or return $self;
    $stream->stop unless $self->{'paused'}++;
    return $self;
}

sub resume ($self) {
    my $stream = $self->{'stream'} or return $self;
    $stream->start if delete $self->{'paused'};
    return $self;
}

sub is_running ($self) { return !$self->{'finished'}; }

# End the program: SIGHUP to its process group (psql and anything started
# from it), SIGKILL after kill_grace seconds. Emits "exit" once it is gone.
sub stop ($self, $reason = 'closed') {
    return $self if $self->{'finished'};
    $self->{'reason'} //= $reason;
    return $self if $self->{'stopping'}++;
    $self->_signal('HUP');
    weaken(my $weak = $self);
    $self->{'killer'} = Mojo::IOLoop->timer(
        $self->kill_grace => sub ($loop) {
            return unless $weak;
            delete $weak->{'killer'};
            $weak->_signal('KILL');
        },
    );
    return $self;
}

sub _signal ($self, $signal) {
    my $pid = $self->pid or return;
    return if $self->{'finished'};
    kill $signal, -$pid; # process group: the child is a session leader
    return;
}

# The EV reactor reaps every child itself (libev's SIGCHLD handler), so
# waitpid would only see ECHILD: ask EV for the status instead.
sub _watch_child ($self, $pid) {
    weaken(my $weak = $self);
    if (Mojo::IOLoop->singleton->reactor->isa('Mojo::Reactor::EV')) {
        require EV;
        $self->{'child'} = EV::child($pid, 0, sub ($watcher, $revents) { $weak->_exited($watcher->rstatus) if $weak; });
        return;
    }
    $self->{'reaper'} = Mojo::IOLoop->recurring(
        $self->reap_interval => sub ($loop) {
            return unless $weak;
            my $result = waitpid $pid, WNOHANG;
            $weak->_exited($result == -1 ? -1 : $?) if $result;
        },
    );
    return;
}

sub _exited ($self, $status) {
    return if defined $self->{'status'};
    $self->{'status'} = $status;
    delete $self->{'child'};
    Mojo::IOLoop->remove(delete $self->{'reaper'}) if $self->{'reaper'};
    return $self->_finish unless $self->{'stream'};

    # Background jobs of the program may still hold the terminal open; the
    # remaining output is read for a moment, then the terminal is closed
    $self->_signal('HUP');
    weaken(my $weak = $self);
    $self->{'closer'} = Mojo::IOLoop->timer(1 => sub ($loop) { $weak->{'stream'}->close if $weak && $weak->{'stream'}; });
    return;
}

sub _closed ($self) {
    delete $self->{'stream'};
    $self->_finish if defined $self->{'status'};
    return;
}

sub _finish ($self) {
    return if $self->{'finished'}++;
    Mojo::IOLoop->remove(delete $self->{$_}) for grep { $self->{$_} } qw(killer closer);
    delete $self->{'pty'};
    my $status = $self->{'status'};
    $self->exit_info({
            'code'   => $status >= 0 && !($status & 127) ? $status >> 8  : undef,
            'signal' => $status >= 0 && $status & 127    ? $status & 127 : undef,
            'reason' => $self->{'reason'} // 'exit',
        },
    );
    $self->emit('exit' => $self->exit_info);
    return;
}

# In the forked child: make the pty its controlling terminal (new session,
# so the whole process group can be signalled), connect it to STDIN,
# STDOUT and STDERR, and exec. Never returns.
sub _exec_child ($pty, $argv, $env, $dir) {
    eval {
        local $SIG{'__DIE__'} = 'DEFAULT';
        $SIG{$_} = 'DEFAULT' for @RESET_SIGNALS; ## no critic (RequireLocalizedPunctuationVars) - child, replaced by exec
        $pty->make_slave_controlling_terminal;
        my $slave = $pty->slave;
        close $pty                 or die "Cannot close the pty master: $!\n";
        open(STDIN, '<&', $slave)  or die "Cannot redirect STDIN: $!\n";
        open(STDOUT, '>&', $slave) or die "Cannot redirect STDOUT: $!\n";
        open(STDERR, '>&', $slave) or die "Cannot redirect STDERR: $!\n";
        close($slave)              or die "Cannot close the pty slave: $!\n";
        chdir("$dir")              or die "Cannot change to $dir: $!\n";
        %ENV = %{$env};                          ## no critic (RequireLocalizedPunctuationVars) - replaced before exec
        exec {$argv->[0]} @{$argv} or die "Cannot start $argv->[0]: $!\n";
        1;
    } or
        do {
        my $error = ($@ || 'unknown error') =~ s/\s+\z//xr;
        syswrite(STDERR, "gagnastjori: $error\r\n");
        };
    POSIX::_exit(127);
    return;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Terminal::Process - A program on a pseudo terminal, driven by the event loop

=head1 SYNOPSIS

  my $process = Gagnastjori::Service::Terminal::Process->new(
    argv => ['/usr/bin/psql'], env => {...}, dir => $tempdir);
  $process->on(output => sub ($process, $bytes) { ... });
  $process->on(exit   => sub ($process, $info) { ... }); # {code, signal, reason}
  $process->start(80, 24);
  $process->write("SELECT 1;\r");
  $process->resize(120, 40);
  $process->stop('idle');

=head1 DESCRIPTION

Forks, makes a new L<IO::Pty> the child's controlling terminal (the child
leads its own session and process group) and execs C<argv> with exactly
C<env> as environment. The pty master is read and written non-blocking
through a L<Mojo::IOLoop::Stream>. With L<Mojo::Reactor::EV>, which reaps
every child itself, the exit status comes from an C<EV::child> watcher;
otherwise a recurring timer calls C<waitpid(WNOHANG)>. No C<SIGCHLD> handler
is installed.

C<stop> sends C<SIGHUP> to the process group and C<SIGKILL> after
C<kill_grace> seconds. When the program exits by itself, remaining
processes of its group (background jobs) get C<SIGHUP> too. C<exit> is
emitted exactly once, after the child was reaped and the terminal closed.

=cut

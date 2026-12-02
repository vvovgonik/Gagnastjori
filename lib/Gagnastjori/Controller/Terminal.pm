package Gagnastjori::Controller::Terminal;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json);
use Mojo::URL;
use Mojo::Util qw(secure_compare);

# psql in the browser (see Gagnastjori::Service::Terminal):
#
#   WebSocket /api/connections/:conn_id/db/:dbname/terminal
#
# Binary frames carry terminal bytes in both directions. Text frames are
# JSON control messages:
#
#   client → server
#     {"type": "start", "cols": 80, "rows": 24, "csrf_token": "..."}   first message
#     {"type": "resize", "cols": 120, "rows": 40}
#     {"type": "ping"}                                                  keeps proxies from timing out
#   server → client
#     {"type": "started"}
#     {"type": "exit", "code": 0, "signal": null, "reason": "exit|idle|logout|server_changed|closed"}
#     {"type": "error", "status": 503, "error": "...", "detail": "..."}
#
# The handshake requires a login (Auth#require_login) and an Origin of this
# host; the start message must carry the session's CSRF token.

my $WS_TIMEOUT  = 90;  # seconds; the client pings every 30
my $MAX_PENDING = 32;  # unsent output frames before reading from psql pauses
my $MIN_SIZE    = 2;
my $MAX_SIZE    = 1000;
my $CLOSE_DELAY = 2;   # seconds

sub start ($self) {
    return $self->reply->json_error(403, 'Cross-origin WebSocket refused', 'detail' => 'Origin does not match the host')
        unless $self->_same_origin;

    my $user_id = $self->current_user->{'id'};
    my $conn_id = $self->stash('conn_id');
    return $self->reply->json_error(404, 'Server not found') unless $self->accessible_server($conn_id);

    my %context = (
        'session_id' => $self->session_id,
        'user_id'    => $user_id,
        'server_id'  => $conn_id,
        'dbname'     => $self->stash('dbname'),
        'csrf_token' => $self->session('csrf_token') // '',
    );
    my $state = {'pending' => 0};

    $self->inactivity_timeout($WS_TIMEOUT);
    $self->on('text' => sub ($c, $text) { _control($c, $state, \%context, $text); });
    $self->on(
        'binary' => sub ($c, $bytes) {
            my $process = $state->{'process'} or return;
            $process->write($bytes);
        },
    );
    $self->on(
        'finish' => sub ($c, $code, $reason = undef) {
            my $process   = delete $state->{'process'} or return;
            my $callbacks = delete $state->{'callbacks'};        # they hold $state: break the cycle
                                                                 # Only our own callbacks: the terminal service watches "exit" too
            $process->unsubscribe($_ => $callbacks->{$_}) for keys %{$callbacks};
            $c->terminals->close_terminal($process, 'closed');
        },
    );
    return;
}

sub _control ($c, $state, $context, $text) {
    return if $state->{'failed'};
    my $message = eval { decode_json($text) };
    return _fail($c, $state, 400, 'Invalid control message', 'Expected a JSON object') unless ref $message eq 'HASH';
    my $type = $message->{'type'} // '';

    return if $type eq 'ping';
    if ($type eq 'resize') {
        my ($cols, $rows) = _size($message) or return;
        $state->{'process'}->resize($cols, $rows) if $state->{'process'};
        return;
    }
    return _fail($c, $state, 400, 'Invalid control message', "Unknown type '$type'") unless $type eq 'start';
    return _fail($c, $state, 409, 'Terminal already started') if $state->{'started'}++;

    return _fail($c, $state, 403, 'Invalid or missing CSRF token', 'Send csrf_token in the start message')
        unless _valid_token($message->{'csrf_token'}, $context->{'csrf_token'});

    my ($cols, $rows) = _size($message) or return _fail($c, $state, 400, 'Invalid terminal size', "cols and rows: $MIN_SIZE-$MAX_SIZE");
    my $process =
        eval { $c->terminals->open_terminal(%{$context}{qw(session_id user_id server_id dbname)}, 'cols' => $cols, 'rows' => $rows) };
    unless ($process) {
        my $err = $@;
        return _fail($c, $state, $err->status, $err->error, $err->detail) if blessed $err && $err->isa('Gagnastjori::Exception');
        $c->app->log->error("Terminal could not be started: $err");
        return _fail($c, $state, 500, 'Terminal could not be started');
    }
    $state->{'process'} = $process;
    $c->audit('terminal.start', {'server_id' => $context->{'server_id'}, 'dbname' => $context->{'dbname'}}, 'terminal.use');

    weaken(my $weak = $c);
    $state->{'callbacks'}{'output'} = $process->on(
        'output' => sub ($process, $bytes) {
            return unless $weak && $weak->tx;
            $process->pause if ++$state->{'pending'} >= $MAX_PENDING;
            $weak->send({'binary' => $bytes} => sub ($transaction) { $process->resume if --$state->{'pending'} <= $MAX_PENDING / 2; });
        },
    );
    $state->{'callbacks'}{'exit'} = $process->on(
        'exit' => sub ($process, $info) {
            delete @{$state}{qw(process callbacks)};
            return unless $weak && $weak->tx;
            $weak->send({'json' => {'type' => 'exit', %{$info}}});
            _close_later($weak, 1000);
        },
    );
    $c->send({'json' => {'type' => 'started'}});
    return;
}

sub _valid_token ($token, $expected) {
    return 0 if !defined $token || ref $token || !length $token;
    return secure_compare($token, $expected);
}

# Columns and rows of a control message, or nothing if invalid.
sub _size ($message) {
    my @size = map { $message->{$_} // '' } qw(cols rows);
    return if grep { ref || !m/\A\d{1,4}\z/x || $_ < $MIN_SIZE || $_ > $MAX_SIZE } @size;
    return @size;
}

# Error message to the client, then close (1008 policy violation for
# refused requests, 1011 for server problems). Ignores further messages.
sub _fail ($c, $state, $status, $error, $detail = undef) {
    $state->{'failed'} = 1;
    $c->send({'json' => {'type' => 'error', 'status' => $status, 'error' => $error, 'detail' => $detail}});
    _close_later($c, $status >= 500 ? 1011 : 1008);
    return;
}

# The client closes the WebSocket when it gets "exit" or "error"; the
# server only closes if it does not (closing first, Mojolicious answers the
# client's close echo with a second close frame, which browsers report).
sub _close_later ($c, $code) {
    weaken(my $weak = $c);
    Mojo::IOLoop->timer($CLOSE_DELAY => sub ($loop) { $weak->finish($code) if $weak && $weak->tx; });
    return;
}

# Browsers send Origin with every WebSocket handshake; a page of another
# site must not open terminals with the user's cookie.
sub _same_origin ($self) {
    my $origin = $self->req->headers->origin        // return 0;
    my $host   = Mojo::URL->new($origin)->host_port // return 0;
    return lc $host eq lc($self->req->url->to_abs->host_port // '');
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::Terminal - psql over a WebSocket

=head1 DESCRIPTION

Connects a WebSocket to a psql process started by
L<Gagnastjori::Service::Terminal>. Output is forwarded as binary frames;
while more than 32 frames wait to be sent, reading from psql pauses (flow
control). Closing the WebSocket ends psql.

=cut

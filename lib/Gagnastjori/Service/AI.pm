package Gagnastjori::Service::AI;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;
use File::Temp qw();
use IPC::Open3 qw(open3);
use Mojo::IOLoop;
use Mojo::IOLoop::Stream;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Promise;
use Mojo::UserAgent;
use Mojo::Util qw(encode decode);
use POSIX      qw(WNOHANG);
use Symbol     qw(gensym);

use Gagnastjori::Exception;

# Sends one prompt to an AI provider and returns its answer, without
# blocking the event loop:
#
#   claude-api   Claude Messages API (POST /v1/messages) via Mojo::UserAgent
#   claude-code  the local Claude Code CLI (claude -p, no tools) as a child
#                process with non-blocking pipes; only if enabled
#   ollama       a local Ollama server (POST /api/chat); only if configured
#
# There is no official Perl SDK for the Claude API, so the requests are plain
# HTTPS with JSON (see README, "AI assistant").

my %DEFAULTS = (
    'api_url'         => 'https://api.anthropic.com/v1/messages',
    'api_version'     => '2026-10-21',
    'model'           => 'claude-opus-5-5',
    'models'          => [qw(claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5)],
    'effort'          => 'low',
    'optimize_effort' => 'medium',
    'plan_timeout'    => 30,
    'max_tokens'      => 16_000,
    'timeout'         => 180,
    'fallbacks'       => 1,
    'claude_code'     => 0,
    'claude_path'     => 'claude',
    'ollama_url'      => undef,
    'max_answer'      => 4 * 1024 * 1024,

    # further name parts of columns never sent as sample values
    'sensitive_columns' => [],
);

# Models answering a refusal with another model on the server side
# ("fallbacks": "default"); Haiku has no server-side fallback
my %FALLBACK_MODELS = map { $_ => 1 } qw(claude-opus-5-5 claude-opus-5 claude-sonnet-5-5 claude-fable-5-2 claude-fable-5-1);
my $FALLBACK_BETA   = 'server-side-fallback-2026-07-01';

my $KILL_GRACE    = 2;
my $REAP_INTERVAL = 0.05;
my $STDERR_KEEP   = 4096;
my $TAGS_TIMEOUT  = 3;

# Options from the "ai" config section, merged with %DEFAULTS
has 'options' => sub { +{}; };
has 'log';
has 'ua' => sub ($self) {
    my $timeout = $self->option('timeout');
    return Mojo::UserAgent->new->connect_timeout(10)->inactivity_timeout($timeout)->request_timeout($timeout)->max_redirects(0);
};

has 'tags_ua' => sub { Mojo::UserAgent->new->request_timeout($TAGS_TIMEOUT)->max_redirects(0); };

sub option ($self, $name) {
    return exists $self->options->{$name} ? $self->options->{$name} : $DEFAULTS{$name};
}

# Global API key (environment first, then config) or undef
sub global_api_key ($self) {
    my $key = $ENV{'GAGNASTJORI_ANTHROPIC_API_KEY'} // $self->options->{'api_key'};
    return defined $key && length $key ? $key : undef;
}

# Promise of [{id, label, models: [...], needs_key}] - the providers this
# installation offers; Ollama models are asked from the server (3 s)
sub providers_p ($self) {
    my @providers = ({'id' => 'claude-api', 'label' => 'Claude API', 'models' => [@{$self->option('models')}], 'needs_key' => \1});
    push @providers, {'id' => 'claude-code', 'label' => 'Claude Code', 'models' => [@{$self->option('models')}], 'needs_key' => \0}
        if $self->option('claude_code');
    my $ollama = $self->option('ollama_url');
    return Mojo::Promise->resolve(\@providers) if !$ollama;
    return $self->tags_ua->get_p("$ollama/api/tags")->then(sub ($transaction) {
        my $json = $transaction->res->is_success ? $transaction->res->json : undef;
        return [
            map { $_->{'name'} }
            grep { ref $_ eq 'HASH' && defined $_->{'name'} }
                @{ref $json eq 'HASH' && ref $json->{'models'} eq 'ARRAY' ? $json->{'models'} : []},
        ];
    })->catch(sub { []; })->then(sub ($models) {
        push @providers, {'id' => 'ollama', 'label' => 'Ollama', 'models' => $models, 'needs_key' => \0};
        return \@providers;
    });
}

# Is the provider offered here?
sub has_provider ($self, $provider) {
    return 1 if $provider eq 'claude-api';
    return $self->option('claude_code') ? 1 : 0 if $provider eq 'claude-code';
    return $self->option('ollama_url')  ? 1 : 0 if $provider eq 'ollama';
    return 0;
}

# { provider, model?, effort?, api_key?, system, context?, prompt, max_tokens? }
# → promise of { text, model, provider, stop_reason, truncated, usage }
#
# $request->{'cancel'} is set to a code ref that aborts the request (closes
# the connection or ends the child process); the promise is then rejected.
sub ask_p ($self, $request) {
    my $provider = $request->{'provider'} // 'claude-api';
    return $self->_claude_api_p($request)  if $provider eq 'claude-api';
    return $self->_claude_code_p($request) if $provider eq 'claude-code' && $self->option('claude_code');
    return $self->_ollama_p($request)      if $provider eq 'ollama'      && $self->option('ollama_url');
    return Mojo::Promise->reject(_error(422, 'Unknown AI provider', 'detail' => $provider));
}

sub _claude_api_p ($self, $request) {
    my $key    = $request->{'api_key'} // return Mojo::Promise->reject(_error(422, 'No API key for the Claude API'));
    my $model  = $request->{'model'}   // $self->option('model');
    my @system = ({'type' => 'text', 'text' => $request->{'system'}});

    # Schema context: stable between requests, so it is the cached prefix
    push @system, {'type' => 'text', 'text' => $request->{'context'}, 'cache_control' => {'type' => 'ephemeral'}}
        if defined $request->{'context'} && length $request->{'context'};
    my %body = (
        'model'         => $model,
        'max_tokens'    => $request->{'max_tokens'} // $self->option('max_tokens'),
        'system'        => \@system,
        'messages'      => [{'role' => 'user', 'content' => $request->{'prompt'}}],
        'output_config' => {'effort' => $request->{'effort'} // $self->option('effort')},
    );
    my %headers = ('x-api-key' => $key, 'anthropic-version' => $self->option('api_version'));
    if ($self->option('fallbacks') && $FALLBACK_MODELS{$model}) {
        $body{'fallbacks'}         = 'default';
        $headers{'anthropic-beta'} = $FALLBACK_BETA;
    }

    my $transaction = $self->ua->build_tx('POST' => $self->option('api_url'), \%headers, 'json' => \%body);
    my $cancelled;
    $request->{'cancel'} = sub {
        $cancelled = 1;
        Mojo::IOLoop->remove($transaction->connection) if defined $transaction->connection;
    };
    return $self->ua->start_p($transaction)->catch(sub ($err) {
        _throw(499, 'Request cancelled') if $cancelled;
        _connection_error($err);
    })->then(sub ($done) {
        _throw(499, 'Request cancelled') if $cancelled;
        return _claude_answer($done->res, $model);
    });
}

# Answer or error of the Messages API
sub _claude_answer ($res, $model) {
    my $json = eval { $res->json };
    if (!$res->is_success) {
        my $message = ref $json eq 'HASH' && ref $json->{'error'} eq 'HASH' ? $json->{'error'}{'message'} : undef;
        my $code    = $res->code // 0;
        my %extra   = ('provider_status' => $code, 'detail' => $message);
        _throw(502, 'The AI provider rejected the API key',         %extra) if $code == 401 || $code == 403;
        _throw(422, 'The request is too large for the AI provider', %extra) if $code == 413;
        _throw(429, 'Rate limit of the AI provider reached',        %extra, 'retry_after' => $res->headers->header('retry-after'))
            if $code == 429;
        _throw(503, 'The AI provider is overloaded, please try again later', %extra) if $code == 529 || $code == 503;
        _throw(502, 'The AI provider rejected the request',                  %extra);
    }
    _throw(502, 'Unexpected answer of the AI provider') if ref $json ne 'HASH' || ref $json->{'content'} ne 'ARRAY';
    my $stop = $json->{'stop_reason'} // '';
    if ($stop eq 'refusal') {
        my $details = ref $json->{'stop_details'} eq 'HASH' ? $json->{'stop_details'} : {};
        _throw(422, 'The model declined the request', 'category' => $details->{'category'}, 'detail' => $details->{'explanation'});
    }
    my $usage = ref $json->{'usage'} eq 'HASH' ? $json->{'usage'} : {};
    return {
        'provider' => 'claude-api',
        'model'    => $json->{'model'} // $model,
        'text'     => join("\n\n", map { $_->{'text'} } grep { ref $_ eq 'HASH' && ($_->{'type'} // '') eq 'text' } @{$json->{'content'}}),
        'stop_reason' => $stop,
        'truncated'   => $stop eq 'max_tokens' ? 1 : 0,
        'usage'       =>
            {map { $_ => ($usage->{$_} // 0) + 0 } qw(input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens)},
    };
}

sub _ollama_p ($self, $request) {
    my $model       = $request->{'model'} // return Mojo::Promise->reject(_error(422, 'No Ollama model chosen'));
    my $url         = $self->option('ollama_url');
    my $user        = join "\n\n", grep { defined && length } $request->{'context'}, $request->{'prompt'};
    my $transaction = $self->ua->build_tx(
        'POST' => "$url/api/chat",
        'json' => {
            'model'    => $model,
            'stream'   => \0,
            'options'  => {'temperature' => 0.1},
            'messages' => [{'role' => 'system', 'content' => $request->{'system'}}, {'role' => 'user', 'content' => $user}],
        },
    );
    my $cancelled;
    $request->{'cancel'} = sub {
        $cancelled = 1;
        Mojo::IOLoop->remove($transaction->connection) if defined $transaction->connection;
    };
    return $self->ua->start_p($transaction)->catch(sub ($err) {
        _throw(499, 'Request cancelled') if $cancelled;
        _connection_error($err);
    })->then(sub ($done) {
        _throw(499, 'Request cancelled') if $cancelled;
        my $res  = $done->res;
        my $json = eval { $res->json };
        _throw(502, 'Ollama model not found', 'detail' => "ollama pull $model", 'provider_status' => 404) if ($res->code // 0) == 404;
        _throw(
            502, 'Ollama rejected the request', 'provider_status' => $res->code,
            'detail' => ref $json eq 'HASH' ? $json->{'error'} : undef,
        ) if !$res->is_success;
        _throw(502, 'Unexpected answer of Ollama') if ref $json ne 'HASH' || ref $json->{'message'} ne 'HASH';
        return {
            'provider'    => 'ollama',
            'model'       => $json->{'model'}              // $model,
            'text'        => $json->{'message'}{'content'} // '',
            'stop_reason' => $json->{'done_reason'}        // '',
            'truncated' => ($json->{'done_reason'} // '') eq 'length' ? 1 : 0,
            'usage'     => {'input_tokens' => ($json->{'prompt_eval_count'} // 0) + 0, 'output_tokens' => ($json->{'eval_count'} // 0) + 0},
        };
    });
}

# claude -p with tools switched off, no settings, no MCP servers, no session
# files, in an empty temporary directory. The prompt (with the schema
# context) goes through STDIN, so it is not limited by the size of an
# argument.
sub _claude_code_p ($self, $request) {
    my $dir     = File::Temp->newdir('gagnastjori-ai-XXXXXXXX', 'TMPDIR' => 1);
    my @command = (
        $self->option('claude_path'), '-p', '--output-format', 'json', '--no-session-persistence', '--tools', q{},
        '--strict-mcp-config',        '--setting-sources', q{}, '--system-prompt', $request->{'system'},
    );
    push @command, '--model', $request->{'model'} if defined $request->{'model'};
    my $input = encode('UTF-8', join "\n\n", grep { defined && length } $request->{'context'}, $request->{'prompt'});

    my ($stdin, $stdout, $stderr) = (gensym, gensym, gensym);

    # sh only changes the directory; the command and its arguments stay
    # separate words ("$@"), nothing is interpreted by the shell
    my $pid = eval { open3($stdin, $stdout, $stderr, 'sh', '-c', 'cd "$1" && shift && exec "$@"', 'sh', $dir->dirname, @command) }; ## no critic (RequireInterpolationOfMetachars) - shell positional parameters
    return Mojo::Promise->reject(_error(502, 'Claude Code could not be started', 'detail' => $@ =~ s/\s+at\s.*\z//sxr)) if !$pid;

    my $promise = Mojo::Promise->new;
    my ($out, $err, $status, $finished, $timer, $reaper) = (q{}, q{});
    my $loop = Mojo::IOLoop->singleton;
    my $max  = $self->option('max_answer');
    my %open = ('out' => 1, 'err' => 1);

    my $finish = sub ($error = undef) {
        return                if $finished++;
        $loop->remove($timer) if $timer;
        undef $dir; # removes the temporary directory
        return $promise->reject($error) if $error;
        return $promise->reject(_error(502, 'Claude Code failed', 'detail' => _last_line($err) // 'exit status ' . ($status >> 8)))
            if $status;
        my $json = eval { decode_json($out) };
        if (ref $json ne 'HASH') {
            my $message = _last_line($err);
            return $promise->reject(
                defined $message ? _error(502, 'Claude Code failed', 'detail' => $message) :
                    _error(502, 'Unexpected answer of Claude Code'),
            );
        }
        return $promise->reject(_error(502, 'Claude Code failed', 'detail' => $json->{'result'})) if $json->{'is_error'};
        my $usage = ref $json->{'usage'} eq 'HASH' ? $json->{'usage'} : {};
        my ($used) = sort keys %{ref $json->{'modelUsage'} eq 'HASH' ? $json->{'modelUsage'} : {}};
        return $promise->resolve({
                'provider'    => 'claude-code',
                'model'       => $used                  // $request->{'model'},
                'text'        => $json->{'result'}      // q{},
                'stop_reason' => $json->{'stop_reason'} // q{},
                'truncated'   => ($json->{'stop_reason'} // q{}) eq 'max_tokens' ? 1 : 0,
                'usage'       => {
                    map { $_ => ($usage->{$_} // 0) + 0 }
                        qw(input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens),
                },
            },
        );
    };
    my $reap = sub {
        return if %open || defined $status;
        $reaper = $loop->recurring(
            $REAP_INTERVAL => sub ($loop_) {
                my $reaped = waitpid $pid, WNOHANG;
                return if $reaped == 0;

                # -1: already reaped by the event loop (EV does that), status unknown
                $status = $reaped == $pid ? $? : 0;
                $loop_->remove($reaper);
                $finish->();
            },
        );
    };
    my $kill = sub ($error) {
        kill 'TERM', $pid;
        $loop->timer($KILL_GRACE => sub { kill 'KILL', $pid if !defined $status; });
        $finish->($error);
    };

    my $out_stream = Mojo::IOLoop::Stream->new($stdout)->timeout(0);
    $out_stream->on(
        'read' => sub ($stream, $bytes) {
            $out .= $bytes;
            $kill->(_error(502, 'The answer of Claude Code is too large')) if length $out > $max;
        },
    );
    $out_stream->on('close' => sub { delete $open{'out'}; $reap->(); });
    my $err_stream = Mojo::IOLoop::Stream->new($stderr)->timeout(0);
    $err_stream->on('read'  => sub ($stream, $bytes) { $err = substr $err . $bytes, -$STDERR_KEEP; });
    $err_stream->on('close' => sub { delete $open{'err'}; $reap->(); });
    my $in_stream = Mojo::IOLoop::Stream->new($stdin)->timeout(0);
    $loop->stream($_) for $out_stream, $err_stream, $in_stream;
    $in_stream->write($input => sub ($stream) { $stream->close_gracefully; });

    $timer = $loop->timer($self->option('timeout') => sub { $kill->(_error(504, 'Claude Code did not answer in time')); });
    $request->{'cancel'} = sub { $kill->(_error(499, 'Request cancelled')); };
    return $promise;
}

sub _last_line ($text) {
    my ($line) = reverse grep { m/\S/x } split m/\n/x, decode('UTF-8', $text // q{});
    return $line;
}

# Dies with the error of a failed connection (timeout or not reachable)
sub _connection_error ($err) {
    my $message = "$err";
    _throw(504, 'The AI provider did not answer in time', 'detail' => $message) if $message =~ m/timeout/ix;
    return _throw(502, 'AI provider not reachable', 'detail' => $message);
}

sub _throw ($status, $error, %fields) {
    return Gagnastjori::Exception->throw($status, $error, %fields);
}

# The exception object without throwing it (to reject a promise with)
sub _error ($status, $error, %fields) {
    my $exception = Gagnastjori::Exception->new($error)->status($status)->error($error);
    $exception->$_($fields{$_}) for grep { defined $fields{$_} } sort keys %fields;
    return $exception;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::AI - Non-blocking requests to Claude (API or Claude Code) and Ollama

=cut

package Gagnastjori::Controller::AI;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::Date;
use Mojo::JSON qw(to_json);
use Mojo::Promise;
use Mojo::Util   qw(encode steady_time);
use Scalar::Util qw(blessed);

use Gagnastjori::Service::AI::Context    qw(context_p);
use Gagnastjori::Service::AI::Plan       qw(statement_kind plan_p @PLAN_MODES);
use Gagnastjori::Service::AI::Relations  qw(check_relations_p);
use Gagnastjori::Service::AI::Prompt     qw(system_prompt task_prompt extract_sql analyse_sql fixable_sqlstate @SOURCES);
use Gagnastjori::Service::AI::Suggestion qw(optimize_suggestions relation_suggestions);
use Gagnastjori::Service::SQLScript      qw(split_statements statement_at statement_number);

# AI assistant (see Gagnastjori::Service::AI):
#
#   GET  /api/ai/settings        provider, model, effort, optimize_effort,
#                                sample_rows, consent, has_api_key,
#                                global_api_key, providers
#   PUT  /api/ai/settings        { provider?, model?, effort?, optimize_effort?,
#                                  sample_rows?, consent?, api_key? (null deletes it) }
#   POST /api/ai/test            { provider?, model?, api_key? } minimal request
#   POST .../db/:dbname/ai/:task task: sql | explain | fix | optimize | relations
#        → { answer, sql, statements, modifying, provider, model, usage,
#            truncated, context: {tables, views, truncated, matched},
#            statement?, duration_ms }
#
# explain: { sql, detail?: short|full, cursor?, source?, name? } - with
# cursor (character offset) only the statement at that position is
# explained, answered as statement: {offset, length, number, count}.
# fix: { sql, error: {message, detail?, hint?, sqlstate?, position?},
# statement? } - with statement (1-based number, as in the error answer of a
# run) only that statement of the script is sent, the position made relative
# to it; answered with statement and suggestion (false for errors no SQL
# change fixes, e.g. missing privileges or connection errors: then no sql).
# optimize: { sql, cursor?, plan_mode?: none|explain|analyze } - one
# statement (the selection, or the one at cursor): a query or a data change.
# explain (default) plans it without executing it, analyze executes it
# (EXPLAIN ANALYZE), both in a transaction that is rolled back (see
# Service::AI::Plan); the context adds indexes and statistics. Answered with
# statement, kind (query|dml), plan, plan_mode, sql (the improved statement
# or null) and indexes (Service::AI::Suggestion, with the schema of
# unqualified tables filled in from the context). Uses optimize_effort.
# relations: { schema?, tables?, check_data? (default true) } - foreign key
# suggestions as relations: [...] (Service::AI::Suggestion), each checked
# against the database by Service::AI::Relations (valid, problem, with
# check_data the rows that would violate it, within ai.plan_timeout).
# explain, fix and optimize describe only the tables and views named in the
# SQL (unless schema/tables are given), see Service::AI::Context.
#
# Generated SQL is only returned, never executed. Requests with schema data
# need the user's consent to the data notice (409 otherwise); one request per
# user at a time (429). The API key never leaves the server.

my $MAX_BODY       = 256 * 1024;
my $MAX_NAME_BYTES = 63;
my $MAX_TABLES     = 1000;
my $MAX_HISTORY    = 5;
my $MAX_QUESTION   = 10_000;
my $MAX_KEY        = 500;
my $MAX_OBJECT     = 500;
my $MAX_STATEMENT  = 100_000;
my $TEST_TOKENS    = 1024;
my $MAX_PLAN       = 100_000;
my @EFFORTS        = qw(low medium high xhigh max);

my %RUNNING; # user id → 1 while a request runs

sub settings ($self) {
    $self->render_later;
    return $self->ai->providers_p->then(sub ($providers) {
        $self->render('json' => $self->_settings_json($providers));
    });
}

sub save_settings ($self) {
    my $json = $self->req->json;
    return $self->reply->json_error(400, 'JSON object expected') if ref $json ne 'HASH';
    my $user_id = $self->current_user->{'id'};
    my %fields;
    if (exists $json->{'provider'}) {
        my $provider = $json->{'provider'};
        return $self->_invalid('provider', 'is not available')
            if defined $provider && (ref $provider || !$self->ai->has_provider($provider));
        $fields{'provider'} = $provider;
    }
    if (exists $json->{'model'}) {
        return $self->_invalid('model', 'is not a valid model name') if defined $json->{'model'} && !_model($json->{'model'});
        $fields{'model'} = $json->{'model'};
    }
    for my $name (qw(effort optimize_effort)) {
        next if !exists $json->{$name};
        my $effort = $json->{$name};
        return $self->_invalid($name, 'must be one of: ' . join ', ', @EFFORTS)
            if defined $effort && (ref $effort || !grep { $_ eq $effort } @EFFORTS);
        $fields{$name} = $effort;
    }
    if (exists $json->{'sample_rows'}) {
        return $self->_invalid('sample_rows', 'must be true or false') if !_boolean($json->{'sample_rows'});
        $fields{'sample_rows'} = $json->{'sample_rows'} ? 1 : 0;
        return if $fields{'sample_rows'} && !$self->require_permission('ai.sample_rows');
    }
    if (exists $json->{'consent'}) {
        return $self->_invalid('consent', 'must be true or false') if !_boolean($json->{'consent'});
        $fields{'consent_at'} = $json->{'consent'} ? _now() : undef;
    }
    if (exists $json->{'api_key'}) {
        my $key = $json->{'api_key'};
        return $self->_invalid('api_key', 'is not a valid API key') if defined $key && !_api_key($key);
        $fields{'api_key_encrypted'} = defined $key ? $self->crypto->encrypt($key, "ai:$user_id") : undef;
    }
    $self->ai_settings->save($user_id, \%fields);
    return $self->settings;
}

sub test ($self) {
    my $json = $self->req->json;
    return $self->reply->json_error(400, 'JSON object expected') if ref $json ne 'HASH';
    for my $name (qw(provider model api_key)) {
        return $self->_invalid($name, 'must be text') if ref $json->{$name};
    }
    return $self->_invalid('model',   'is not a valid model name') if defined $json->{'model'}   && !_model($json->{'model'});
    return $self->_invalid('api_key', 'is not a valid API key')    if defined $json->{'api_key'} && !_api_key($json->{'api_key'});
    my $request = $self->_request($json) or return;
    $request->{'system'}     = 'You check that the connection works.';
    $request->{'prompt'}     = 'Reply with the single word OK.';
    $request->{'max_tokens'} = $TEST_TOKENS;
    return $self->_run(
        $request,
        sub ($answer) {
            return {'ok' => \1, 'answer' => $answer->{'text'}, map { $_ => $answer->{$_} } qw(provider model usage)};
        },
    );
}

sub ask ($self) {
    return $self->reply->json_error(413, 'Request too large', 'detail' => "At most $MAX_BODY bytes") if length $self->req->body > $MAX_BODY;
    my $json = $self->req->json;
    return $self->reply->json_error(400, 'JSON object expected') if ref $json ne 'HASH';
    my $task  = $self->param('task');
    my $input = $self->_input($task, $json) or return;

    my $settings = $self->ai_settings->find($self->current_user->{'id'}) // {};
    return $self->reply->json_error(409, 'Data notice not accepted', 'detail' => 'Accept the data notice of the AI assistant first')
        if !$settings->{'consent_at'};
    my $request = $self->_request({}) or return;
    my $database =
        eval { $self->connmgr->database($self->session_id, $self->current_user->{'id'}, $self->param('conn_id'), $self->param('dbname')) }
        or
        return $self->reply->pg_error($@);

    my %scope = (
        'schema' => $input->{'schema'},
        'tables' => $input->{'tables'},
        'sql'    => $task ne 'sql' ? $input->{'sql'} : undef,

        # Sample rows only while the user still has the permission, and of
        # tables whose rows the user may read
        'sample_rows' => $settings->{'sample_rows'} && $task ne 'relations' && $self->permitted('ai.sample_rows'),
        'may_read'    => $self->_may_read,

        # Only objects the user may see (docs/berechtigungskonzept.md 4.1)
        'visible' => $self->current_user->{'is_admin'} ?
            undef :
            sub ($schema, $name) { $self->visible({'schema' => $schema, 'object' => $name}) },
        'sensitive'  => $self->ai->option('sensitive_columns'),
        'statistics' => $task eq 'optimize',
    );
    my $context;
    my $plan;
    $request->{'system'} = system_prompt($self->language);
    $request->{'effort'} = $settings->{'optimize_effort'} // $self->ai->option('optimize_effort') if $task eq 'optimize';
    return $self->_run(
        $request,
        sub ($answer) {
            my $suggest = $task ne 'fix' || $input->{'suggest'};
            my $found   = $task eq 'optimize' ? _resolve(optimize_suggestions($answer->{'text'}), $context->{'relations'}) : undef;
            my $sql     = $found ? $found->{'sql'} : $suggest ? extract_sql($answer->{'text'}) : undef;
            my %result  = (
                ($task eq 'fix' ? ('suggestion' => $suggest ? \1 : \0) : ()),
                (
                    $found ?
                        (
                        'indexes' => $found->{'indexes'}, 'kind' => $input->{'kind'}, 'plan_mode' => $input->{'plan_mode'},
                        'plan'    => $plan,
                        ) :
                        ()
                ),
                'answer' => $answer->{'text'},
                'sql'    => $sql,
                %{analyse_sql($sql)},
                'truncated' => $answer->{'truncated'} ? \1 : \0,
                'context'   => {map { $_ => $context->{$_} } qw(tables views truncated matched)},
                ($input->{'statement'} ? ('statement' => $input->{'statement'}) : ()),
                map { $_ => $answer->{$_} } qw(provider model usage),
            );
            return \%result if $task ne 'relations';
            my %check = ('check_data' => $input->{'check_data'}, 'timeout_ms' => $self->_plan_timeout, 'may_read' => $self->_may_read);
            return check_relations_p($database, relation_suggestions($answer->{'text'}), \%check)->then(sub ($checked) {
                $result{'relations'} = $checked;
                return \%result;
            });
        },
        sub {
            my $chain = Mojo::Promise->resolve;
            if ($task eq 'optimize' && $input->{'plan_mode'} ne 'none') {
                $chain = plan_p(
                    $database, $input->{'parsed'},
                    {'analyze' => $input->{'plan_mode'} eq 'analyze', 'timeout_ms' => $self->_plan_timeout},
                )->then(sub ($result) {
                    $plan = $result->{'plan'};
                    my $text = to_json($plan);
                    $input->{'plan'} = length $text > $MAX_PLAN ? substr($text, 0, $MAX_PLAN) . "\n... (plan cut)" : $text;
                });
            }
            return $chain->then(sub {
                $request->{'prompt'} = task_prompt($task, $input);
                return context_p($database, \%scope);
            })->then(sub ($found) {
                $context              = $found;
                $context->{$_}        = $context->{$_} ? \1 : \0 for qw(truncated matched);
                $request->{'context'} = $found->{'text'};
            });
        },
        $database,
    );
}

# Timeout of EXPLAIN and of the data check of relations (ms):
# ai.plan_timeout (seconds), at most the
# statement_timeout of the query tool
sub _plan_timeout ($self) {
    my $timeout = int(($self->ai->option('plan_timeout') // 0) * 1000);                         ## no critic (ProhibitMagicNumbers) - seconds to ms
    my $query   = int(($self->config('query')            // {})->{'statement_timeout_ms'} // 0);
    return $query > 0 && ($timeout <= 0 || $query < $timeout) ? $query : $timeout;
}

# Index suggestions with the schema of unqualified tables, when exactly one
# described table or materialized view has that name (else no dialog)
sub _resolve ($found, $relations) {
    for my $index (@{$found->{'indexes'}}) {
        next if !defined $index->{'table'} || defined $index->{'schema'};
        my @schemas = map { $_->[0] } grep { $_->[1] eq $index->{'table'} } @{$relations // []};
        if   (@schemas == 1) { $index->{'schema'} = $schemas[0]; }
        else                 { $index->{'dialog'} = \0; }
    }
    return $found;
}

# Provider, model, effort and key from the settings, overridable by $override
sub _request ($self, $override) {
    my $user_id  = $self->current_user->{'id'};
    my $settings = $self->ai_settings->find_with_secret($user_id) // {};
    my $provider = $override->{'provider'} // $settings->{'provider'} // 'claude-api';
    if (!$self->ai->has_provider($provider)) {
        $self->_invalid('provider', 'is not available');
        return;
    }
    my %request = ('provider' => $provider, 'model' => $override->{'model'} // $settings->{'model'}, 'effort' => $settings->{'effort'});
    if ($provider eq 'claude-api') {
        my $key = $override->{'api_key'};
        $key //= eval { $self->crypto->decrypt($settings->{'api_key_encrypted'}, "ai:$user_id") }
            if defined $settings->{'api_key_encrypted'};
        $key //= $self->ai->global_api_key;
        if (!defined $key) {
            $self->reply->json_error(
                422, 'No API key for the Claude API',
                'detail' => 'Enter an API key in the settings of the AI assistant',
            );
            return;
        }
        $request{'api_key'} = $key;
    }
    return \%request;
}

# Run a request (after $prepare, e.g. reading the schema context): one per
# user, aborted when the client goes away; $answer_json makes the answer (or
# a promise of it) from the provider's answer
sub _run ($self, $request, $answer_json, $prepare = undef, $database = undef) {
    my $user_id = $self->current_user->{'id'};
    return $self->reply->json_error(429, 'An AI request is already running', 'detail' => 'Wait for it or cancel it') if $RUNNING{$user_id};
    $RUNNING{$user_id} = 1;
    my $started = steady_time;
    my $done;
    $self->tx->on('finish' => sub { $request->{'cancel'}->() if !$done && $request->{'cancel'}; });
    $self->render_later;
    my $chain = $prepare ? $prepare->() : Mojo::Promise->resolve;
    my $usage;
    return $chain->then(sub { $self->ai->ask_p($request); })->then(sub ($answer) {
        $done  = 1;
        $usage = $answer->{'usage'};
        return $answer_json->($answer); # the answer, or a promise of it
    })->then(sub ($result) {
        $result->{'duration_ms'} = int((steady_time - $started) * 1000); ## no critic (ProhibitMagicNumbers) - seconds to ms
        $self->_log($request, $started, 'ok', $usage);
        return $self->render('json' => $result);
    })->catch(sub ($err) {
        $done = 1;
        my $status = blessed($err) && $err->can('status') ? $err->status : 500;
        $self->_log($request, $started, $status);
        return if !$self->tx || $self->tx->is_finished;                  # the client went away
        $self->res->headers->header('Retry-After' => $err->retry_after)
            if $status == 429 && blessed($err) && $err->can('retry_after') && defined $err->retry_after;
        return $self->reply->pg_error($err, $database);
    })->finally(sub { delete $RUNNING{$user_id}; });
}

# One log line without contents
sub _log ($self, $request, $started, $status, $usage = {}) {
    $self->app->log->info(
        sprintf 'AI request: user %s, %s %s, task %s, %d ms, %s, tokens in %d out %d cached %d',
        $self->current_user->{'id'},     $request->{'provider'}, $request->{'model'} // 'default', $self->param('task') // 'test',
        (steady_time - $started) * 1000, $status, map { $usage->{$_} // 0 } qw(input_tokens output_tokens cache_read_input_tokens),
    ); ## no critic (ProhibitMagicNumbers) - seconds to ms
    return;
}

# Input checks of the single tasks
my %TASK_INPUT = (
    'sql'       => \&_sql_input,
    'explain'   => \&_explain_input,
    'fix'       => \&_fix_input,
    'optimize'  => \&_optimize_input,
    'relations' => \&_relations_input,
);

# Validated input of a task or undef (error rendered)
sub _input ($self, $task, $json) {
    my %input;
    if (defined $json->{'schema'} && $json->{'schema'} ne '') {
        return $self->_invalid('schema', 'is not a valid name') if !_name($json->{'schema'});
        $input{'schema'} = $json->{'schema'};
    }
    if (defined $json->{'tables'}) {
        my $tables = $json->{'tables'};
        return $self->_invalid('tables', 'must be a list of [schema, name]')
            if ref $tables ne 'ARRAY' ||
            !@{$tables}               ||
            @{$tables} > $MAX_TABLES  ||
            grep { ref $_ ne 'ARRAY' || @{$_} != 2 || !_name($_->[0]) || !_name($_->[1]) } @{$tables};
        $input{'tables'} = $tables;
    }
    my $sql_required = $task ne 'sql' && $task ne 'relations';
    if ($sql_required || defined $json->{'sql'}) {
        return $self->_invalid('sql', 'is required') if !_text($json->{'sql'});
        $input{'sql'} = $json->{'sql'};
    }
    my $specific = $TASK_INPUT{$task};
    return $specific ? $self->$specific($json, \%input) : \%input;
}

sub _sql_input ($self, $json, $input) {
    return $self->_invalid('question', 'is required') if !_text($json->{'question'}, $MAX_QUESTION);
    $input->{'question'} = $json->{'question'};
    my $history = $json->{'history'} // [];
    return $self->_invalid('history', "must be a list of at most $MAX_HISTORY {question, sql?}")
        if ref $history ne 'ARRAY' ||
        @{$history} > $MAX_HISTORY ||
        grep { ref $_ ne 'HASH' || !_text($_->{'question'}, $MAX_QUESTION) || (defined $_->{'sql'} && !_text($_->{'sql'})) } @{$history};
    $input->{'history'} = [map { +{'question' => $_->{'question'}, 'sql' => $_->{'sql'}} } @{$history}];
    return $input;
}

sub _explain_input ($self, $json, $input) {
    my $detail = $json->{'detail'} // 'short';
    return $self->_invalid('detail', 'must be short or full') if ref $detail || ($detail ne 'short' && $detail ne 'full');
    $input->{'detail'} = $detail;
    if (defined $json->{'cursor'}) {
        my $statement = $self->_cursor_statement($json->{'cursor'}, $input) or return;
        _use_statement($input, $statement);
    }
    my $source = $json->{'source'};
    return $self->_invalid('source', 'must be one of ' . join ', ', @SOURCES)
        if defined $source && (ref $source || !grep { $_ eq $source } @SOURCES);
    $input->{'source'} = $source;
    my $name = $json->{'name'};
    return $self->_invalid('name', 'must be a short text') if defined $name && (!_text($name, $MAX_OBJECT) || $name =~ m/[\x00-\x1f\x7f]/x);
    $input->{'name'} = $name;
    return $input;
}

sub _fix_input ($self, $json, $input) {
    my $error = $json->{'error'};
    return $self->_invalid('error', 'must be {message, detail?, hint?, sqlstate?, position?}')
        if ref $error ne 'HASH' ||
        !_text($error->{'message'}) ||
        grep { defined $error->{$_} && ref $error->{$_} } qw(detail hint sqlstate position);
    return $self->_invalid('error', 'position must be a number') if defined $error->{'position'} && $error->{'position'} !~ m/\A\d{1,9}\z/x;
    $input->{'error'} = {map { $_ => $error->{$_} } qw(message detail hint sqlstate position)};
    if (defined(my $number = $json->{'statement'})) {
        return $self->_invalid('statement', 'must be the number of a statement in the SQL')
            if ref $number || $number !~ m/\A\d{1,6}\z/x || $number > $MAX_STATEMENT;
        my $statement = statement_number($input->{'sql'}, $number) or
            return $self->_invalid('statement', 'must be the number of a statement in the SQL');
        my $position = $input->{'error'}{'position'};
        $position -= $statement->{'offset'} if defined $position;
        $input->{'error'}{'position'} = defined $position && $position >= 1 && $position <= length $statement->{'sql'} ? $position : undef;
        _use_statement($input, $statement);
    }
    $input->{'suggest'} = fixable_sqlstate($input->{'error'}{'sqlstate'});
    return $input;
}

sub _optimize_input ($self, $json, $input) {
    my $mode = $json->{'plan_mode'} // 'explain';
    return $self->_invalid('plan_mode', 'must be one of: ' . join ', ', @PLAN_MODES) if ref $mode || !grep { $_ eq $mode } @PLAN_MODES;
    $input->{'plan_mode'} = $mode;
    my $statement;
    if (defined $json->{'cursor'}) {
        $statement = $self->_cursor_statement($json->{'cursor'}, $input) or return;
    } else {
        my $count = () = split_statements($input->{'sql'});
        return $self->_invalid('sql', 'contains no statement')                                              if !$count;
        return $self->_invalid('sql', 'must be a single statement (select one, or place the cursor in it)') if $count > 1;
        $statement = statement_number($input->{'sql'}, 1);
    }
    $input->{'kind'} = statement_kind($statement) // return $self->_invalid('sql', 'must be a query or INSERT, UPDATE, DELETE or MERGE');

    # EXPLAIN ANALYZE runs the statement (a data change until the rollback,
    # with triggers, sequences and locks): only for who may run it
    if ($mode eq 'analyze') {
        return if !$self->require_permission('query.run');
        return if $input->{'kind'} eq 'dml' && !$self->require_permission('data.write');
    }
    $input->{'parsed'} = $statement;
    _use_statement($input, $statement);
    return $input;
}

sub _relations_input ($self, $json, $input) {
    my $check = $json->{'check_data'} // 1;
    return $self->_invalid('check_data', 'must be true or false') if !_boolean($check);
    $input->{'check_data'} = $check ? 1 : 0;
    return $input;
}

# The statement at the character offset $cursor of the SQL (or undef, error rendered)
sub _cursor_statement ($self, $cursor, $input) {
    return $self->_invalid('cursor', 'must be a character offset in the SQL')
        if ref $cursor || $cursor !~ m/\A\d{1,9}\z/x || $cursor > length $input->{'sql'};
    return statement_at($input->{'sql'}, $cursor) // $self->_invalid('sql', 'contains no statement');
}

# Work on one statement of the SQL, answered as statement: {offset, length, number, count}
sub _use_statement ($input, $statement) {
    $input->{'sql'}       = $statement->{'sql'};
    $input->{'statement'} = {
        'offset' => $statement->{'offset'},
        'length' => length $statement->{'sql'},
        map { $_ => $statement->{$_} } qw(number count),
    };
    return;
}

# Code ref: may the user read the rows of a table (data.read)?
sub _may_read ($self) {
    return sub ($schema, $table) { $self->permitted('data.read', {'schema' => $schema, 'object' => $table}); };
}

sub _settings_json ($self, $providers) {
    my $settings = $self->ai_settings->find($self->current_user->{'id'}) // {};
    return {
        'provider'                => $settings->{'provider'},
        'model'                   => $settings->{'model'},
        'effort'                  => $settings->{'effort'},
        'optimize_effort'         => $settings->{'optimize_effort'},
        'sample_rows'             => $settings->{'sample_rows'}         ? \1 : \0,
        'sample_rows_allowed'     => $self->permitted('ai.sample_rows') ? \1 : \0,
        'consent'                 => $settings->{'consent_at'}          ? \1 : \0,
        'consent_at'              => $settings->{'consent_at'},
        'has_api_key'             => $settings->{'has_api_key'}        ? \1 : \0,
        'global_api_key'          => defined $self->ai->global_api_key ? \1 : \0,
        'default_model'           => $self->ai->option('model'),
        'default_effort'          => $self->ai->option('effort'),
        'default_optimize_effort' => $self->ai->option('optimize_effort'),
        'efforts'                 => [@EFFORTS],
        'providers'               => $providers,
    };
}

# Renders the field error; returns nothing, so "... or return" stops
sub _invalid ($self, $field, $message) {
    $self->reply->json_error(422, 'Invalid input', 'detail' => "$field: $message", 'fields' => {$field => $message});
    return;
}

sub _now () { return Mojo::Date->new->to_datetime; }

sub _text ($value, $max = $MAX_BODY) {
    return defined $value && !ref $value && $value =~ m/\S/x && length $value <= $max;
}

sub _name ($value) {
    return defined $value                                  &&
        !ref $value                                        &&
        $value ne ''                                       &&
        length(encode('UTF-8', $value)) <= $MAX_NAME_BYTES &&
        $value !~ m/[\x00-\x1f\x7f]/x;
}

# Claude model ids, Ollama names like qwen2.5-coder:7b or library/name:tag
sub _model ($value) {
    return !ref $value && $value =~ m{\A[A-Za-z0-9._:/\[\]-]{1,100}\z}x;
}

sub _api_key ($value) {
    return !ref $value && $value =~ m/\A[\x21-\x7e]{1,$MAX_KEY}\z/x;
}

sub _boolean ($value) {
    return (blessed($value) && $value->isa('JSON::PP::Boolean')) || (defined $value && !ref $value && $value =~ m/\A[01]\z/x);
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::AI - AI assistant: settings and requests (Claude, Claude Code, Ollama)

=cut

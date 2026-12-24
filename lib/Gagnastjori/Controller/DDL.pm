package Gagnastjori::Controller::DDL;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::Promise;
use Mojo::Util   qw(steady_time);
use Scalar::Util qw(blessed);

use Gagnastjori::Exception;
use Gagnastjori::Plugin::Errors;
use Gagnastjori::Service::DDL           qw(ddl_kind);
use Gagnastjori::Service::DDL::RunsText qw(called_functions_p called_runs_text_p);
use Gagnastjori::Service::DDL::Util     qw(calls_in_expressions);
use Gagnastjori::Service::DDL::Visible  qw(hide_message hide_names_p);
use Gagnastjori::Service::PgResults     qw(query_checked_p);

# Create, change and drop database objects (see Gagnastjori::Service::DDL).
#
#   POST   .../ddl/:kind  { "values": {...} | [{...}, ...],      "preview": false }
#   PATCH  .../ddl/:kind  { "target": {...}, "changes": {...},   "preview": false }
#   DELETE .../ddl/:kind  { "target": {...}, "cascade": false, "force": false, "drop_owned": false, "preview": false }
#   GET    .../ddl/:kind?name=...   properties for the edit/drop dialogs
#   GET    .../ddl/:kind/options    choices for the create dialog
#
# "..." is /api/connections/:conn_id/db/:dbname for objects in a database
# and /api/connections/:conn_id for objects of the server (databases; run on
# the maintenance database).
#
# values as a list creates several objects of a kind that runs in a
# transaction, all in one (at most $MAX_BATCH; field errors as "<index>.<field>").
#
# Answers { sql: [...], executed: bool, duration_ms } - with "preview" the
# statements are only built, not run. Executed DDL is logged and stored in
# the query history. If a statement fails, "statement" names it (1-based);
# without a transaction the statements before it stay executed.

my $MAX_BATCH = 100;

# Kinds whose objects belong to a table: the table is the object of the
# permission (column, constraint, trigger)
my %OF_TABLE = map { $_ => 1 } qw(column constraint trigger);

# Kinds whose requests carry a routine body: arbitrary SQL that later runs with
# the rights of the role, like a query (#150). Writing one needs query.run.
my %WRITES_CODE = map { $_ => 1 } qw(function);

my $SQL_ROLES = <<~'SQL';
  SELECT r.rolname AS name, r.rolcanlogin AS can_login, r.rolsuper AS is_superuser
    FROM pg_catalog.pg_roles r
   WHERE r.rolname !~ '^pg_'
   ORDER BY r.rolname
  SQL

sub create ($self) {
    my $json   = $self->_json or return;
    my $values = $json->{'values'};
    return $self->_create_all($json)                         if ref $values eq 'ARRAY';
    return $self->_bad_request('Expected {"values": {...}}') if ref $values ne 'HASH';
    return $self->_run(sub ($kind, $dbh) { $kind->create($dbh, $values); }, $json, 'create', $values, $values);
}

# Several objects of one kind in one transaction
sub _create_all ($self, $json) {
    my $list = $json->{'values'};
    return $self->_bad_request("Expected {\"values\": [{...}, ...]} with 1 to $MAX_BATCH objects")
        if !@{$list} || @{$list} > $MAX_BATCH || grep { ref $_ ne 'HASH' } @{$list};
    my $kind = $self->_kind or return;
    return $self->reply->json_error(422, 'Several objects at once are not possible for this kind', 'detail' => $self->param('kind'))
        if !$kind->transactional({'action' => 'create', 'request' => $json});
    my $build = sub ($kind, $dbh) {
        return map {
            _numbered($_, sub { $kind->create($dbh, $list->[$_]); })
        } 0 .. $#{$list};
    };
    return $self->_run($build, $json, 'create', $list, $list);
}

# Statements of one object of a list; field errors get its index in front
sub _numbered ($index, $build) {
    my @sql = eval { $build->() };
    my $err = $@ or return @sql;
    die $err if !blessed $err || !$err->isa('Gagnastjori::Exception') || !$err->fields; ## no critic (RequireCarping) - rethrow
    my %fields = map { ("$index.$_" => $err->fields->{$_}) } keys %{$err->fields};
    my $numbered =
        Gagnastjori::Exception->new($err->error)
        ->status($err->status)
        ->error($err->error)
        ->fields(\%fields)
        ->detail("$index." . ($err->detail // q{}));
    die $numbered;                                                                      ## no critic (RequireCarping) - exception object
}

# POST .../ddl/:kind/action/:operation  { "target": {...}, "options": {...}, "preview": false }
sub action ($self) {
    my $json = $self->_json or return;
    return $self->_bad_request('Expected {"target": {...}}') if ref $json->{'target'} ne 'HASH';
    my $name    = $self->param('operation');
    my $options = ref $json->{'options'} eq 'HASH' ? $json->{'options'} : {};
    my $kind    = ddl_kind($self->param('kind'));
    return $self->reply->json_error(404, 'Unknown action', 'detail' => $name)
        if !$kind || !$kind->can('actions') || !grep { $_ eq $name } $kind->actions;
    return $self->_run(
        sub ($kind, $dbh) { $kind->action($dbh, $name, $json->{'target'}, $options); },
        $json, $name, $json->{'target'}, $options,
    );
}

sub alter ($self) {
    my $json = $self->_json or return;
    return $self->_bad_request('Expected {"target": {...}, "changes": {...}}')
        if ref $json->{'target'} ne 'HASH' || ref $json->{'changes'} ne 'HASH';
    return $self->_run(
        sub ($kind, $dbh) { $kind->alter($dbh, $json->{'target'}, $json->{'changes'}); },
        $json, 'alter', $json->{'target'}, $json->{'changes'},
    );
}

sub drop ($self) {
    my $json = $self->_json or return;
    return $self->_bad_request('Expected {"target": {...}}') if ref $json->{'target'} ne 'HASH';
    my %options = map { $_ => $json->{$_} ? 1 : 0 } qw(cascade force concurrently drop_owned);
    return $self->_run(sub ($kind, $dbh) { $kind->drop($dbh, $json->{'target'}, \%options); }, $json, 'drop', $json->{'target'});
}

# GET .../ddl/:kind?name=...
sub properties ($self) {
    my $kind   = $self->_kind or return;
    my %target = %{$self->req->query_params->to_hash};
    return if !$self->_check_objects('properties', \%target);
    my $database = $self->_database or return;
    $self->render_later;
    return $self->_check_related_p($kind, $database, 'properties', \%target)->then(sub {
        $kind->properties_p($database, \%target, $self->visible_places);
    })->then(sub ($properties) {
        $self->render('json' => $properties);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# GET .../ddl/:kind/options[?...] - query parameters go to options_p
sub options ($self) {
    my $kind = $self->_kind or return;
    return $self->render('json' => {}) if !$kind->can('options_p');
    my $database = $self->_database or return;
    $self->render_later;
    return $kind->options_p($database, $self->req->query_params->to_hash, $self->visible_places)->then(sub ($options) {
        $self->render('json' => $options);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# GET .../roles - candidates for owners
sub roles ($self) {
    my $database = $self->_database or return;
    $self->render_later;
    return query_checked_p($database, $SQL_ROLES)->then(sub ($results) {
        $self->render(
            'json' => [
                map {
                    +{'name' => $_->{'name'}, 'can_login' => $_->{'can_login'} ? \1 : \0, 'is_superuser' => $_->{'is_superuser'} ? \1 : \0}
                } @{$results->hashes->to_array},
            ],
        );
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# Validate (kinds with validate_p check input against the database), build
# the statements, then preview or execute them
sub _run ($self, $build, $json, $action, $target, $input = undef) {
    my $kind = $self->_kind or return;
    return if !$self->_check_objects($action, $target, $input);
    return if !$self->_check_code($action, $input);
    return if !$self->_check_copy($action, $target, $input);
    return if !$self->_check_references($kind, $action, $input, $target);
    my $database = $self->_database or return;
    $self->render_later;
    my $validated = Mojo::Promise->resolve;
    if ($kind->can('validate_p') && ref $input eq 'ARRAY') {
        for my $one (@{$input}) {
            $validated = $validated->then(sub { $kind->validate_p($database, $action, $one, $one); });
        }
    } elsif ($kind->can('validate_p')) {
        $validated = $validated->then(sub { $kind->validate_p($database, $action, $input // {}, $target); });
    }
    return $validated->then(sub { $self->_check_related_p($kind, $database, $action, $target, $input); })->then(sub {
        $self->_build_and_run($kind, $database, $build, $json, $action, $target);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

sub _build_and_run ($self, $kind, $database, $build, $json, $action, $target) {
    my @sql;
    my $called = eval {
        calls_in_expressions(sub { @sql = $build->($kind, $database->dbh); });
    };
    return $self->reply->pg_error($@) if $@;

    # What leaves the server (answer, log, query history) - e.g. without passwords
    my $redact = $kind->can('redact') ? sub ($text) { $kind->redact($text); } : sub ($text) { $text; };
    my @shown  = map { $redact->($_) } @sql;
    return $self->render('json' => {'sql' => \@shown, 'executed' => \0}) if $json->{'preview'};

    if ($kind->can('prepare')) {
        my %context = ('connmgr' => $self->connmgr, 'user_id' => $self->current_user->{'id'}, 'server_id' => $self->param('conn_id'));
        $kind->prepare(\%context, $action, $target, $action eq 'alter' ? $json->{'changes'} : $json);
    }

    # Views whose query the request writes, by the index of the statement that
    # defines them: the relations they read are checked right after it, before
    # another statement can run the query (see _check_view_sources_p)
    my @views    = _defined_views($kind, $self->param('kind'), $action, $target, $json);
    my @defining = $kind->can('defines_view') ? grep { $kind->defines_view($sql[$_]) } 0 .. $#sql : ();
    return $self->reply->json_error(500, 'View definitions could not be checked', 'detail' => $self->param('kind'))
        if @views != @defining;
    my %defined_by;
    @defined_by{@defining} = @views;

    my $started        = steady_time;
    my $in_transaction = $kind->transactional({'action' => $action, 'request' => $json}) && (@sql > 1 || @views);
    return $self->reply->json_error(500, 'View definitions need a transaction', 'detail' => $self->param('kind'))
        if @views && !$in_transaction;
    my $chain    = $in_transaction ? query_checked_p($database, 'BEGIN') : Mojo::Promise->resolve;
    my $current  = 0;
    my $checking = 0;

    # Expressions of the user go to PostgreSQL verbatim (? is a jsonb operator)
    my $dbh = $database->dbh;
    $dbh->{'pg_placeholder_dollaronly'} = 1;
    $dbh->{'pg_placeholder_nocolons'}   = 1;
    for my $index (0 .. $#sql) {

        # Before the statement, as it may run an expression at once; before each
        # one, as an expression can change the search_path for the next
        $chain = $chain->then(sub { $checking = 1; $self->_check_called_p($database, $called); });
        $chain = $chain->then(sub {
            $checking = 0;
            $current  = $index;
            $self->connmgr->read_sql_as_checked($dbh);
            return query_checked_p($database, $sql[$index]);
        });
        my $view = $defined_by{$index} or next;
        $chain = $chain->then(sub { $checking = 1; $self->_check_view_sources_p($kind, $database, $view); });
    }
    $chain = $chain->then(sub { $checking = 0; query_checked_p($database, 'COMMIT'); }) if $in_transaction;

    # The objects the permission check covered, as the logs name them
    my @named = map { $kind->label($_) } @{_objects($target, $self->param('kind'), $action) // []};
    return $chain->then(sub {
        my $duration_ms = _ms($started);
        $self->app->log->info(
            sprintf 'User "%s" ran %s %s "%s" on server %s/%s',
            $self->current_user->{'username'}, $action, $self->param('kind'),
            join(', ', @named),
            $self->param('conn_id'), $self->param('dbname') // $database->dbh->{'pg_db'},
        );
        $self->_remember($database, \@shown, $duration_ms, undef);

        # Destructive statements are audited (docs/berechtigungskonzept.md section 12)
        if ($action eq 'drop' || $action eq 'truncate') {
            $self->audit(
                "ddl.$action", {
                    'server_id' => $self->param('conn_id'), 'dbname' => $self->param('dbname'), 'kind' => $self->param('kind'),
                    'objects'   => \@named,
                },
                $action eq 'drop' ? 'ddl.drop' : 'ddl.action',
            );
        }
        $self->render('json' => {'sql' => \@shown, 'executed' => \1, 'duration_ms' => $duration_ms});
    })->catch(sub ($err) {
        my $info        = Gagnastjori::Plugin::Errors::pg_error_info($err, $database); # before ROLLBACK resets it
        my $duration_ms = _ms($started);
        $info->{$_} = $redact->($info->{$_}) for grep { defined $info->{$_} } qw(error detail hint);
        $info->{'statement'} = $current + 1 if @sql > 1 && !$checking;
        my $done = $in_transaction ? $database->query_p('ROLLBACK')->catch(sub { }) : Mojo::Promise->resolve;
        my $own  = blessed $err && $err->isa('Gagnastjori::Exception');
        $done->then(sub { return $own ? undef : $self->_hide_names_p($database, $info, join "\n", @sql); })->then(sub {
            $self->_remember($database, \@shown, $duration_ms, $info->{'error'});
            my $status = delete $info->{'status'};
            my $error  = delete $info->{'error'};
            $self->reply->json_error($status, $error, %{$info}, 'sql' => \@shown);
        });
    });
}

# Messages of PostgreSQL name other objects, e.g. those that prevent a DROP:
# none the user may not see (#33). Without a SQLSTATE the text is not about
# objects (connection lost). If the names cannot be checked, none is shown.
sub _hide_names_p ($self, $database, $info, $sql) {
    my %server = ('dbname' => undef, 'schema' => undef, 'object' => undef, 'kind' => undef);
    return Mojo::Promise->resolve(undef)
        if !defined $info->{'sqlstate'} || $self->permitted('tree.browse', \%server, 'throughout' => 1);

    # Routes of the server work in the maintenance database
    my $places  = $self->visible_places;
    my $dbname  = $database->dbh->{'pg_db'};
    my $visible = sub ($place) { return $places->({'dbname' => $dbname, %{$place}}); };
    return hide_names_p($database, $info, $sql, $visible)->catch(sub ($err) {
        $self->app->log->warn("Could not check the names in a DDL error: $err");
        delete @{$info}{qw(detail hint)};
        hide_message($info);
    });
}

sub _remember ($self, $database, $sql, $duration_ms, $error) {
    my $user_id = $self->current_user->{'id'};
    eval {
        $self->query_history->add({
                'user_id'     => $user_id,
                'server_id'   => $self->param('conn_id'),
                'dbname'      => $self->param('dbname') // $database->dbh->{'pg_db'},
                'sql'         => join(";\n", @{$sql}) . ';',
                'duration_ms' => $duration_ms,
                'row_count'   => undef,
                'error'       => $error,
            },
        );
        1;
    } or $self->app->log->warn("Could not store query history: $@");
    return;
}

# Permissions on the objects of the request (docs/berechtigungskonzept.md
# section 7.1): every object must be visible (404) and allowed (403). The
# objects are taken from the fields the statements use, never from others.
# A new object needs its schema (database, server) to be visible, a moved or
# renamed one the permission at its new place too, where the user must not gain
# rights (_gain_error). Extensions belong to the
# database as a whole and need the permission on it: the route check is also
# satisfied by a right on a single schema (#6).
sub _check_objects ($self, $action, $target, $input = undef) {
    my $kind = $self->param('kind');
    return 1 if $kind eq 'role';                                 # role.manage on the server (Auth#require_login)
    return 1 if $kind eq 'extension' && $action eq 'properties'; # as the list of extensions in the object tree
    my $capability = $action eq 'properties' ? 'tree.browse' : $self->stash('perm');
    my $objects    = _objects($target, $kind, $action);
    # Nothing to check means nothing was checked: refused, never allowed
    if (!defined $objects || !@{$objects}) {
        my $message = 'must be a non-empty list of objects';
        $self->reply->json_error(422, 'Invalid input', 'detail' => "tables: $message", 'fields' => {'tables' => $message});
        return 0;
    }
    for my $object (@{$objects}) {

        # [target, whether it names a new object]
        my @places = map { [$_, $action eq 'create'] } _permission_targets($kind, $action, $object);
        if ($action eq 'alter' && ref $input eq 'HASH') {
            my %known = map { (_place_key($_->[0]) => 1) } @places;
            push @places, map { [$_, 1] } grep { !$known{_place_key($_)} } _permission_targets($kind, $action, {%{$object}, %{$input}});
        }
        for my $place (@places) {
            my ($where, $is_new) = @{$place};
            my %visible = %{$where};
            if ($is_new) {
                delete $visible{'object'} if !$OF_TABLE{$kind};
                delete $visible{'schema'} if $kind eq 'schema';
                delete $visible{'dbname'} if $kind eq 'database';
            }
            return 0 if !$self->require_object($capability, $where, \%visible);
        }
        next if $action ne 'alter' || $kind eq 'extension'; # an extension: _check_related_p
        my ($from, @new) = map { $_->[0] } @places;
        for my $where (@new) {
            my $error = $self->_gain_error($from, $where) // next;
            $self->reply->json_error(403, 'Permission denied', %{$error});
            return 0;
        }
    }
    return 1;
}

# Rules go by names. An object renamed or moved from one place to another must
# not give the user rights they lack now, on it or on something in it (#36):
# {detail, gained_permission} for an error if it would, otherwise undef
sub _gain_error ($self, $from, $where) {
    my @targets    = map { $self->permission_target($_) } $from, $where;
    my $capability = $self->authz->gained($self->current_user, $self->permission_rules, @targets) // return;
    $self->log_denied($capability, $from);
    return {
        'detail' => 'The new name or place would give your account the permission ' .
            "$capability on the object or something in it, which it lacks now",
        'gained_permission' => $capability,
    };
}

# A routine body is SQL the app rules cannot inspect (plpgsql, EXECUTE): a view
# or trigger over it could read what the user may not see. Creating or
# replacing one therefore needs query.run on the database, as the query tool
# does; attribute changes (rename, owner, ...) do not.
sub _check_code ($self, $action, $input) {
    return 1 if !$WRITES_CODE{$self->param('kind')};
    my @inputs = ref $input eq 'ARRAY' ? @{$input} : ($input);
    my $writes = $action eq 'create' || ($action eq 'alter' && grep { ref $_ eq 'HASH' && exists $_->{'definition'} } @inputs);
    return 1 if !$writes;
    return $self->require_permission('query.run', {'kind' => undef});
}

# A table copy also creates a table, which needs ddl.create at its place (by
# default the schema of the source), and with data it reads the rows of the
# source, which needs data.read. ddl.action on the source allows neither.
sub _check_copy ($self, $action, $target, $options) {
    return 1 if $action ne 'copy';
    my $kind      = $self->param('kind');
    my $schema    = $options->{'schema'};
    my %copy      = ('schema' => defined $schema && $schema ne '' ? $schema : $target->{'schema'}, 'name' => $options->{'name'});
    my ($created) = _permission_targets($kind, 'create', \%copy);
    return 0 if !$self->require_object('ddl.create', $created, {'schema' => $created->{'schema'}});
    return 1 if !$options->{'data'};

    # kind => undef: a right on the rows, not on a kind of objects
    my ($source) = _permission_targets($kind, $action, $target);
    return $self->require_permission('data.read', {%{$source}, 'kind' => undef});
}

# Objects the request names besides its target (kinds with references, #9): the
# table a foreign key refers to must be visible (404) and its rows readable
# (data.read, 403), as the key tells which values it holds; the function of a
# trigger must be visible, as one a view calls. The template of a database is
# copied with everything in it: it must be visible, and nothing in it may be
# hidden or unreadable (#32). The table a sequence belongs to must be visible (#34).
sub _check_references ($self, $kind, $action, $input, $target) {
    return 1 if !$kind->can('references');

    # Several new objects at once: each is input and target
    my @requests = ref $input eq 'ARRAY' ? map { [$_, $_] } @{$input} : [$input // {}, $target];
    for my $reference (map { $kind->references($action, @{$_}) } @requests) {
        if ($reference->{'type'} eq 'database') {
            return 0 if !$self->_check_template($reference->{'name'});
            next;
        }
        my %place = ('schema' => $reference->{'schema'}, 'object' => $reference->{'name'}, 'kind' => undef);
        return 0 if !$self->require_visible($self->permission_target(\%place));
        return 0 if $reference->{'type'} eq 'table' && !$self->require_permission('data.read', \%place);
    }
    return 1;
}

sub _check_template ($self, $dbname) {
    my %place = ('dbname' => $dbname, 'kind' => undef);
    return 0 if !$self->require_visible($self->permission_target(\%place));
    my %options = ('throughout' => 1, 'reason' => qq{on everything in "$dbname", which the new database would contain});
    for my $capability (qw(tree.browse data.read)) {
        return 0 if !$self->require_permission($capability, \%place, %options);
    }
    return 1;
}

# The same for objects only the database knows. Those the user may not see are
# not named.
sub _check_related_p ($self, $kind, $database, $action, $target, $input = undef) {
    if ($kind->can('catalog_references')) {
        for my $table ($kind->catalog_references($action, $input)) {
            my %place = ('schema' => $table->{'schema'}, 'object' => $table->{'name'}, 'kind' => undef);
            Gagnastjori::Exception->throw(
                404, 'Referenced table not found',
                'detail' => 'A foreign key refers to a table that is not visible; copy without the foreign keys',
            ) if !$self->visible(\%place);
            $self->_require_or_throw('data.read', \%place, qq{on "$table->{'schema'}"."$table->{'name'}", to which a foreign key refers});
        }
    }

    # The objects of an extension move with it
    if ($kind->can('moved_from_p')) {
        return $kind->moved_from_p($database, $action, $target, $input)->then(sub ($schema) {
            return if !defined $schema;
            my $error = $self->_gain_error({'schema' => $schema}, {'schema' => $input->{'schema'}}) // return;
            return Gagnastjori::Exception->throw(403, 'Permission denied', %{$error});
        });
    }
    return Mojo::Promise->resolve if !$kind->can('owning_table_p');

    # An index is a part of its table: rights on both are needed, and the index
    # of a hidden table does not exist
    return $kind->owning_table_p($database, $action, $target)->then(sub ($table) {
        return if !defined $table;
        my %place = ('schema' => $table->{'schema'}, 'object' => $table->{'name'});
        $kind->throw_missing($target) if !$self->visible(\%place);
        return                        if $action eq 'properties';
        return $self->_require_or_throw(
            $self->stash('perm'), \%place,
            qq{on "$table->{'schema'}"."$table->{'name'}", the table of the index},
        );
    });
}

# Views whose query the request writes ({schema, name}, kinds with defined_views)
sub _defined_views ($kind, $name, $action, $target, $json) {
    return if !$kind->can('defined_views');
    my $changes = $action eq 'alter' ? $json->{'changes'} : undef;
    return map { $kind->defined_views($action, $_, $changes) } @{_objects($target, $name, $action) // []};
}

# The relations a written view query reads (directly) must be visible (404)
# and their rows readable (data.read, 403): otherwise the view would show
# what the user may not see (issue #149). Views on visible views are fine,
# whatever those read. Functions it calls must be visible (#150): their
# bodies are not checked, writing one needs query.run (_check_code). So does
# calling a function that runs SQL given as text (#5, kind 'code'). Runs
# inside the transaction, so a rejection rolls the view back.
sub _check_view_sources_p ($self, $kind, $database, $view) {
    return $kind->view_sources_p($database, $view)->then(sub ($sources) {
        $self->_check_view_source($_) for @{$sources};
        return;
    });
}

# Functions called in an expression (default, CHECK, USING, ...) must be
# visible, and one that runs SQL given as text needs query.run, as in a view
# (#23, #20): it could read what the user may not see. Only calls by name are
# found, not operators and casts.
sub _check_called_p ($self, $database, $calls) {
    return Mojo::Promise->resolve if !@{$calls};
    return called_functions_p($database, $calls)->then(sub ($functions) {
        $self->_visible_or_throw({'schema' => $_->{'schema'}, 'object' => $_->{'name'}, 'kind' => undef}) for @{$functions};
        return if $self->permitted('query.run', {'kind' => undef});
        return called_runs_text_p($database, $calls)->then(sub ($function) {
            return if !defined $function;
            $self->_require_or_throw('query.run', {'kind' => undef}, qq{which an expression calling "$function" needs});
        });
    });
}

sub _check_view_source ($self, $source) {
    my $name = qq{"$source->{'schema'}"."$source->{'name'}"};
    return $self->_require_or_throw('query.run', {'kind' => undef}, "which a view calling $name needs") if $source->{'kind'} eq 'code';

    # kind => undef: the rights of the source, not those of the view kind
    my %place = ('schema' => $source->{'schema'}, 'object' => $source->{'name'}, 'kind' => undef);
    $self->_visible_or_throw(\%place);
    return if $source->{'kind'} eq 'function';
    return $self->_require_or_throw('data.read', \%place, "on $name, which the view reads");
}

sub _visible_or_throw ($self, $place) {
    my $target = $self->permission_target($place);
    my $error  = $self->authz->hidden($self->current_user, $self->permission_rules, $target) // return;
    my $path   = join q{.}, grep { defined } @{$target}{qw(dbname schema object)};
    return Gagnastjori::Exception->throw(404, $error, 'detail' => qq{"$path" does not exist or is not visible});
}

# require_permission for a check in the promise chain of the statements: throws,
# so no further one runs and a transaction is rolled back
sub _require_or_throw ($self, $capability, $place, $reason) {
    return if $self->permitted($capability, $place);
    $self->log_denied($capability, $place);
    return Gagnastjori::Exception->throw(
        403, 'Permission denied', 'detail' => "Your account lacks the permission $capability $reason", 'permission' => $capability,
    );
}

# (no hash slice: map aliases its elements and would create the keys)
sub _place_key ($place) {
    return join "\0", map { $place->{$_} // q{} } qw(dbname schema object);
}

# Objects of a request (array of objects, or one object as a hash). Only a
# table drop reads several objects from {tables: [...]}, the same key the
# builder reads; for every other kind and action the key is ignored, so the
# check covers the schema and name the statement uses. Undef for a malformed
# tables list (the builder refuses it too).
sub _objects ($target, $kind, $action) {
    return [grep { ref $_ eq 'HASH' } @{$target}] if ref $target eq 'ARRAY';
    return []                                     if ref $target ne 'HASH';
    if ($kind eq 'table' && $action eq 'drop' && exists $target->{'tables'}) {
        my $list = $target->{'tables'};
        return if ref $list ne 'ARRAY' || !@{$list} || grep { ref $_ ne 'HASH' } @{$list};
        return [@{$list}];
    }
    return [$target];
}

# Permission targets ({dbname} or {schema, object}; {} is the database of the
# route) of one object
sub _permission_targets ($kind, $action, $object) {
    my %field = map { $_ => (defined $object->{$_} && !ref $object->{$_} ? $object->{$_} : undef) } qw(schema name table);
    return ({'dbname' => $field{'name'}}) if $kind eq 'database';
    return ({'schema' => $field{'name'}}) if $kind eq 'schema';
    if ($kind eq 'extension') {
        my $schema = $field{'schema'} // q{}; # where its objects are put, '': the default
        return ({}, $schema ne q{} ? {'schema' => $schema} : ());
    }
    my $place = sub ($name) { return {'schema' => $field{'schema'}, 'object' => $name}; };
    return $place->($field{'table'}) if $OF_TABLE{$kind};
    if ($kind eq 'index') {

        # CREATE INDEX works on the table; clustering changes index and table
        return $place->($field{'table'})                             if $action eq 'create';
        return ($place->($field{'name'}), $place->($field{'table'})) if $action eq 'cluster_on' || $action eq 'without_cluster';
    }
    return $place->($field{'name'});
}

sub _json ($self) {
    my $json = $self->req->json;
    return $json if ref $json eq 'HASH';
    $self->_bad_request('JSON object expected');
    return;
}

sub _bad_request ($self, $detail) {
    return $self->reply->json_error(400, 'Invalid request', 'detail' => $detail);
}

# Kinds of the server only below /api/connections/:conn_id/ddl, the others
# only below .../db/:dbname/ddl
sub _kind ($self) {
    my $kind  = ddl_kind($self->param('kind'));
    my $level = $kind && $kind->can('level') ? $kind->level : 'database';
    return $kind if $kind && ($level eq 'server') == !defined $self->param('dbname');
    $self->reply->json_error(404, 'Unknown object kind', 'detail' => $self->param('kind'));
    return;
}

sub _database ($self) {
    my $database = eval {
        $self->connmgr->database(
            $self->session_id, $self->current_user->{'id'}, $self->param('conn_id'),
            $self->param('dbname'),
        );
    };
    return $database if $database;
    $self->reply->pg_error($@);
    return;
}

sub _ms ($started) { return sprintf('%.1f', (steady_time - $started) * 1000) + 0; }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::DDL - Preview and run DDL for database objects

=head1 DESCRIPTION

Statements are built by the object kinds of L<Gagnastjori::Service::DDL>
(identifiers quoted, literals quoted, options from whitelists) and run
non-blocking with C<query_p>; kinds that allow it run in one transaction.
PostgreSQL errors answer with SQLSTATE, detail and hint plus the statements
(C<sql>); invalid input answers C<422> with C<fields>.

=cut

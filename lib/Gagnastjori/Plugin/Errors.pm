package Gagnastjori::Plugin::Errors;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Plugin';
use Mojo::Promise;
use Scalar::Util qw(blessed);

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Visible qw(hidden_notices_p hide_message hide_names_p);

# HTTP status by SQLSTATE class (first two characters).
# 400: the connection itself could not be established with the given
#      parameters (bad host, credentials, database name).
# 403: insufficient privilege of the PostgreSQL role (42501).
# 422: the statement was understood but rejected (syntax, data, constraints,
#      transaction state, cancellation).
# Everything else is treated as a server-side failure (500).
my %STATUS_BY_CLASS = (
    '08' => 400, # connection_exception
    '28' => 400, # invalid_authorization_specification
    '3D' => 400, # invalid_catalog_name
    '0A' => 422, # feature_not_supported
    '21' => 422, # cardinality_violation
    '22' => 422, # data_exception
    '23' => 422, # integrity_constraint_violation
    '25' => 422, # invalid_transaction_state
    '2B' => 422, # dependent_privilege_descriptors_still_exist
    '34' => 422, # invalid_cursor_name
    '3F' => 422, # invalid_schema_name
    '40' => 422, # transaction_rollback (serialization, deadlock)
    '42' => 422, # syntax_error_or_access_rule_violation
    '44' => 422, # with_check_option_violation
    '54' => 422, # program_limit_exceeded
    '55' => 422, # object_not_in_prerequisite_state
    'P0' => 422, # plpgsql_error (RAISE EXCEPTION)
);

my %STATUS_BY_CODE = (
    '42501' => 403, # insufficient_privilege (see pg_error_info)
    '57014' => 422, # query_canceled (statement_timeout, pg_cancel_backend)
);

sub register ($self, $app, $conf = {}) {
    $app->helper('reply.json_error'      => \&_json_error);
    $app->helper('reply.pg_error'        => \&_pg_error);
    $app->helper('visible_error_p'       => \&_visible_error_p);
    $app->helper('visible_notices_p'     => \&_visible_notices_p);
    $app->helper('reply.visible_error_p' => \&_reply_visible_error_p);
    $app->hook('before_render' => \&_api_error_pages);
    return;
}

# $c->reply->json_error(422, 'Message', detail => '...', position => 7)
sub _json_error ($c, $status, $error, %extra) {
    my %body = (
        'error'    => $error,
        'detail'   => $extra{'detail'},
        'position' => $extra{'position'},
    );
    for my $key (
        qw(sqlstate hint fields statement duration_ms sql notices notices_collected provider_status retry_after category permission
        gained_permission hidden)
        )
    {
        $body{$key} = $extra{$key} if defined $extra{$key};
    }
    return $c->render('status' => $status, 'json' => \%body);
}

# $c->reply->pg_error($err, $database) - $database (Mojo::Pg::Database) or a DBI handle
# is optional but needed for SQLSTATE and statement position.
sub _pg_error ($c, $err, $handle = undef) { return _answer($c, $err, pg_error_info($err, $handle)); }

# The same for statements on objects of the user: see visible_error_p
sub _reply_visible_error_p ($c, $err, $database, %options) {
    return $c->visible_error_p($err, $database, %options)->then(sub ($info) {
        return _answer($c, $err, $info);
    });
}

# $c->visible_error_p($err, $database, known => [...], rollback => 1) - promise of
# the fields of pg_error_info. Messages of PostgreSQL name other objects, e.g.
# those that prevent a DROP or refer to a row: none the user may not see (#33,
# #39). known: statement and values of the request, whose names are no news;
# rollback: ends the transaction first (a failed one takes no queries). Texts
# without a SQLSTATE or about the connection or a cancelled statement (classes 08
# and 57) are not about objects. If the names cannot be checked, nothing of the
# text is shown.
sub _visible_error_p ($c, $err, $database, %options) {

    # Read before ROLLBACK resets it
    my $info = pg_error_info($err, $database);
    my $done = $options{'rollback'} ? $database->query_p('ROLLBACK')->catch(sub { }) : Mojo::Promise->resolve;
    return $done->then(sub {
        return $info if blessed $err && $err->isa('Gagnastjori::Exception');
        return $info if ($info->{'sqlstate'} // '08') =~ m/\A(?:08|57)/x;
        my $visible = _visibility($c, $database) // return $info;
        my $known   = join "\n", grep { defined } @{$options{'known'} // []};
        return hide_names_p($database, $info, $known, $visible)->catch(sub ($failure) {
            $c->app->log->warn("Could not check the names in an error: $failure");
            hide_message($info);
            return $info;
        });
    });
}

# $c->visible_notices_p(\@notices, $database, known => [...]) - promise of the
# notices without those that name an object the user may not see, and their
# number (#41). If the names cannot be checked, none is shown.
sub _visible_notices_p ($c, $notices, $database, %options) {
    my $visible = @{$notices} ? _visibility($c, $database) : undef;
    return Mojo::Promise->resolve($notices, 0) if !$visible;
    my $known = join "\n", @{$options{'known'} // []};
    return hidden_notices_p($database, $notices, $known, $visible)->then(sub ($hidden) {
        my @shown = map { $notices->[$_] } grep { !$hidden->[$_] } 0 .. $#{$notices};
        return (\@shown, @{$notices} - @shown);
    })->catch(sub ($failure) {
        $c->app->log->warn("Could not check the names in notices: $failure");
        return ([], scalar @{$notices});
    });
}

# Function that tells whether the user may see a place in the database of the
# connection (routes of the server work in the maintenance database), undef
# if they may see everything on the server
sub _visibility ($c, $database) {
    my %server = map { $_ => undef } qw(dbname schema object kind);
    return if $c->permitted('tree.browse', \%server, 'throughout' => 1);
    my $places = $c->visible_places;
    my $dbname = $database->dbh->{'pg_db'};
    return sub ($place) { return $places->({'dbname' => $dbname, %{$place}}); };
}

sub _answer ($c, $err, $info) {
    $c->app->log->debug("PostgreSQL error ($info->{'sqlstate'}): $info->{'error'}")
        if defined $info->{'sqlstate'};
    if ($info->{'status'} >= 500) {
        $c->app->log->error("Unexpected database error: $err");
        delete $info->{'detail'} if $c->app->mode eq 'production';
    }
    my $status = delete $info->{'status'};
    my $error  = delete $info->{'error'};
    return $c->reply->json_error($status, $error, %{$info});
}

# Turn a DBD::Pg / Mojo::Pg error into
# { status, error, detail, position, sqlstate, hint }.
sub pg_error_info ($err, $handle = undef) {
    return _exception_info($err) if blessed $err && $err->isa('Gagnastjori::Exception');

    my %info       = _handle_info(scalar _dbh($handle));
    my $message    = _clean_message($err);
    my $is_connect = !$info{'sqlstate'} && $message =~ m/\ADBI[ ]connect\(/x;

    if (!defined $info{'error'}) {
        my ($primary, $rest) = split m/\n/x, $message, 2;
        $info{'error'} = $primary;
        $info{'detail'} //= $rest;
    }
    if ($is_connect) {
        $info{'error'}  = 'Could not connect to database server';
        $info{'detail'} = $message =~ s/\ADBI[ ]connect\(.*?\)[ ]failed:\s*//sxr;
    }
    ($info{'position'}) = $message =~ m/\bat[ ]character[ ](\d+)\b/x unless defined $info{'position'};

    $info{$_} = fix_text($info{$_}) for grep { defined $info{$_} } qw(error detail hint);
    $info{'position'} += 0 if defined $info{'position'} && length $info{'position'};
    delete @info{grep { !defined $info{$_} || !length $info{$_} } qw(detail hint position)};

    $info{'status'} = _status_for($info{'sqlstate'}, $is_connect);

    # Missing privileges of the PostgreSQL role (grants, column privileges,
    # row-level security): 403 with the server's message as detail
    if (($info{'sqlstate'} // q{}) eq '42501') {
        $info{'detail'} = join "\n", grep { defined } $info{'error'}, $info{'detail'};
        $info{'error'}  = 'Permission denied';
    }
    return \%info;
}

sub _exception_info ($err) {
    my %info = ('status' => $err->status, 'error' => $err->error);
    for my $key (Gagnastjori::Exception->field_names) {
        my $value = $err->$key;
        $info{$key} = $value if defined $value;
    }
    return \%info;
}

# SQLSTATE and message fields of the last error on a DBD::Pg handle
sub _handle_info ($dbh) {
    return () unless $dbh;
    my $state = $dbh->state // '';
    return () if $state !~ m/\A[0-9A-Z]{5}\z/x || $state eq '00000';
    return ('sqlstate' => $state) unless $dbh->can('pg_error_field');
    return (
        'sqlstate' => $state,
        'error'    => $dbh->pg_error_field('primary'),
        'detail'   => $dbh->pg_error_field('detail'),
        'hint'     => $dbh->pg_error_field('hint'),
        'position' => $dbh->pg_error_field('statement_position'),
    );
}

# DBD::Pg returns server messages either as undecoded UTF-8 bytes (errstr)
# or as UTF-8 bytes wrongly flagged as characters (pg_error_field). Decode
# both; strings that are not valid UTF-8 are left alone.
sub fix_text ($text) {
    return $text if !defined $text || $text !~ m/[\x80-\xff]/x || $text =~ m/[^\x00-\xff]/x;
    my $bytes = $text;
    utf8::downgrade($bytes, 1) or return $text;
    return utf8::decode($bytes) ? $bytes : $text;
}

sub _status_for ($sqlstate, $is_connect) {
    return 400 if $is_connect;
    return 500 unless $sqlstate;
    return $STATUS_BY_CODE{$sqlstate} // $STATUS_BY_CLASS{substr $sqlstate, 0, 2} // 500;
}

sub _dbh ($handle) {
    return unless blessed $handle;
    return $handle->dbh if $handle->isa('Mojo::Pg::Database');
    return $handle->can('state') ? $handle : undef;
}

# Strip DBI prefixes, PostgreSQL severity and Perl "at FILE line N." suffixes.
sub _clean_message ($err) {
    my $msg = blessed $err && $err->can('message') ? $err->message : "$err";
    $msg =~ s/\s+at[ ]\S+[ ]line[ ]\d+\.?\s*\z//x;
    $msg =~ s/\ADBD::Pg::\w+[ ]\w+[ ]failed:\s*//x;
    $msg =~ s/\A(?:ERROR|FATAL|PANIC):\s+//x;
    $msg =~ s/\A[^\s:]{2,20}:[ ]{2}//x;            # localized severity ("FEHLER:  ...")
    $msg =~ s/\s+\z//x;
    return $msg;
}

# Render 404 and exception pages as JSON for API requests.
sub _api_error_pages ($c, $args) {
    my $template = $args->{'template'} // return;
    my ($page)   = $template =~ m/\A(not_found|exception)(?:\.\w+)?\z/x or return;
    return unless $c->req->url->path->to_route =~ m{\A/api(?:/|\z)}x;

    if ($page eq 'not_found') {
        $args->{'json'} = {'error' => 'Not found', 'detail' => undef, 'position' => undef};
        return;
    }

    my $exception = $args->{'exception'} // $c->stash('exception');
    my $detail =
        $c->app->mode eq 'production' || !defined $exception ? undef :
        blessed $exception && $exception->can('message')     ? $exception->message :
        "$exception";
    $detail =~ s/\s+\z//x if defined $detail;
    $args->{'json'} = {'error' => 'Internal server error', 'detail' => $detail, 'position' => undef};
    return;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Plugin::Errors - Structured JSON error responses

=head1 SYNOPSIS

  $c->reply->json_error(400, 'Invalid port', detail => 'must be 1-65535');

  my $database = $pool->db;
  $database->query_p($sql)->then(...)->catch(sub ($err) {
    $c->reply->pg_error($err, $database);
  });

=head1 DESCRIPTION

All API errors use the shape C<< { "error": ..., "detail": ..., "position": ... } >>,
optionally extended by C<sqlstate> and C<hint>. PostgreSQL errors are mapped
to HTTP status codes by SQLSTATE class: connection problems yield 400,
missing privileges (42501) 403 "Permission denied" with the server message
in C<detail>, rejected statements 422 and everything else 500. Unhandled
exceptions and unknown routes below C</api> are rendered as JSON as well;
exception details are hidden in production mode.

=cut

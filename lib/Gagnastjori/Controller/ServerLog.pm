package Gagnastjori::Controller::ServerLog;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::IOLoop;
use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Plugin::Errors;
use Gagnastjori::Service::PgResults qw(query_checked_p);
use Gagnastjori::Service::ServerLog qw(read_range chunk_lines log_hints valid_log_name log_format @LOG_SETTINGS);

# Server log of a connection (see Gagnastjori::Service::ServerLog):
#
#   GET  /api/connections/:conn_id/log
#        → { enabled, settings: {name => value}, hints: [...], current_logfile,
#            privileges: {list, read, rotate, superuser} }
#   GET  /api/connections/:conn_id/log/files
#        → { files: [{name, size, modified, format}], missing? }
#   GET  /api/connections/:conn_id/log/files/:name?offset=&length=
#        → { name, size, format, start, end, text }   whole lines of one block
#   POST /api/connections/:conn_id/log/rotate   → { rotated }
#
# Logs may hold sensitive data (passwords in DDL, row values in errors), so
# the viewer can be switched off in the configuration (server_log: {enabled: 0});
# PostgreSQL itself only lets privileged roles list and read them. Log
# contents never go to the application log or the query history. A block is
# at most server_log.max_read_bytes (256 KiB) and is cancelled after
# server_log.read_timeout seconds (10).

my $DEFAULT_MAX_READ = 256 * 1024;
my $DEFAULT_TIMEOUT  = 10;

my $SQL_SETTINGS = 'SELECT jsonb_object_agg(name, setting) AS settings FROM pg_catalog.pg_settings WHERE name = ANY ($1)';

# Reading: EXECUTE on pg_read_binary_file, and outside the data directory
# (absolute log_directory) also pg_read_server_files
my $SQL_PRIVILEGES = <<~'SQL';
  SELECT current_setting('is_superuser') = 'on' AS superuser,
         pg_catalog.has_function_privilege('pg_catalog.pg_ls_logdir()', 'EXECUTE') AS list,
         pg_catalog.has_function_privilege('pg_catalog.pg_read_binary_file(text, bigint, bigint)', 'EXECUTE')
           AND (current_setting('is_superuser') = 'on'
                OR pg_catalog.pg_has_role('pg_read_server_files', 'USAGE')
                OR left(current_setting('log_directory'), 1) <> '/') AS read,
         pg_catalog.has_function_privilege('pg_catalog.pg_rotate_logfile()', 'EXECUTE') AS rotate,
         pg_catalog.has_function_privilege('pg_catalog.pg_current_logfile()', 'EXECUTE') AS current
  SQL

my $SQL_FILES = 'SELECT name, size, modification AS modified FROM pg_catalog.pg_ls_logdir() ORDER BY modification DESC, name';

my $SQL_FILE = 'SELECT size FROM pg_catalog.pg_ls_logdir() WHERE name = $1';

my $SQL_READ = q{SELECT pg_catalog.pg_read_binary_file(current_setting('log_directory') || '/' || $1, $2, $3) AS bytes};

sub info ($self) {
    my $database = $self->_database or return;
    my %answer   = ('enabled' => \1);
    $self->render_later;
    return query_checked_p($database, $SQL_SETTINGS, [@LOG_SETTINGS])->then(sub ($results) {
        $answer{'settings'} = $results->expand->hash->{'settings'} // {};
        $answer{'hints'}    = log_hints($answer{'settings'});
        return query_checked_p($database, $SQL_PRIVILEGES);
    })->then(sub ($results) {
        my $row = $results->hash;
        $answer{'privileges'} = {map { ($_ => $row->{$_} ? \1 : \0) } qw(list read rotate superuser)};
        return $row->{'current'} ? query_checked_p($database, 'SELECT pg_catalog.pg_current_logfile() AS file') : undef;
    })->then(
        sub ($results = undef) {
            $answer{'current_logfile'} = $results ? $results->hash->{'file'} : undef;
            return $self->render('json' => \%answer);
        },
    )->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

sub files ($self) {
    my $database = $self->_database or return;
    $self->render_later;
    return query_checked_p($database, $SQL_FILES)->then(
        sub ($results) {
            my @files = map { +{%{$_}, 'size' => $_->{'size'} + 0, 'format' => log_format($_->{'name'})} } @{$results->hashes->to_array};
            return $self->render('json' => {'files' => \@files});
        },
        sub ($err) {

            # no log directory (e.g. without logging_collector): an empty list
            my $info = Gagnastjori::Plugin::Errors::pg_error_info($err, $database);
            return $self->render('json' => {'files' => [], 'missing' => \1}) if ($info->{'sqlstate'} // q{}) eq '58P01';
            return Mojo::Promise->reject($err);
        },
    )->catch(sub ($err) {
        $self->_render_error($err, $database);
    });
}

sub block ($self) {
    my $name = $self->param('name');
    return $self->reply->json_error(
        422, 'Invalid input', 'detail' => 'name: not a file of the log directory',
        'fields' => {'name' => 'not a file of the log directory'},
    ) if !valid_log_name($name);
    my ($offset, $length) = map { $self->param($_) } qw(offset length);
    for my $pair (['offset', $offset], ['length', $length]) {
        return $self->reply->json_error(
            422, 'Invalid input', 'detail' => "$pair->[0]: must be a whole number",
            'fields' => {$pair->[0] => 'must be a whole number'},
        ) if defined $pair->[1] && $pair->[1] !~ m/\A\d{1,15}\z/x;
    }
    my $options  = $self->config->{'server_log'} // {};
    my $max      = $options->{'max_read_bytes'}  // $DEFAULT_MAX_READ;
    my $timeout  = $options->{'read_timeout'}    // $DEFAULT_TIMEOUT;
    my $database = $self->_database or return;
    my %answer   = ('name' => $name, 'format' => log_format($name));
    $self->render_later;

    # After the timeout (504 already answered) nothing more is queried or
    # rendered: pg_cancel only stops a query that is running at that moment
    my $timed_out = 0;

    # only names pg_ls_logdir lists: no paths outside the log directory
    my $read = query_checked_p($database, $SQL_FILE, $name)->then(sub ($results) {
        return if $timed_out;
        my $row = $results->hash or Gagnastjori::Exception->throw(404, 'Log file not found', 'detail' => $name);
        $answer{'size'} = $row->{'size'} + 0;
        ($offset, $length) = read_range($answer{'size'}, $offset, $length, $max);
        return query_checked_p($database, $SQL_READ, $name, $offset, $length);
    })->then(
        sub ($results = undef) {
            return if $timed_out || $self->tx->is_finished;
            my $chunk = chunk_lines($results->hash->{'bytes'} // q{}, $offset, $answer{'size'});
            return $self->render('json' => {%answer, %{$chunk}});
        },
    );

    # the timer goes once the read is done - a late cancel would hit the next query
    my $timer_id;
    my $timer = Mojo::Promise->new(
        sub ($resolve, $reject) {
            $timer_id = Mojo::IOLoop->timer(
                $timeout => sub (@ignored) {
                    $timed_out = 1;
                    eval { $database->dbh->pg_cancel; 1 } or 1; # stop the read on the server
                    my $message = 'Reading the log file took too long';
                    $reject->(Gagnastjori::Exception->new($message)->status(504)->error($message)->detail("More than $timeout s"));
                },
            );
        },
    );
    $read = $read->finally(sub (@ignored) {
        Mojo::IOLoop->remove($timer_id);
    });
    $read->catch(sub (@ignored) {
        return;
    }); # rejected after a timeout: already answered
    return Mojo::Promise->race($read, $timer)->catch(sub ($err) {
        $self->_render_error($err, $database);
    });
}

sub rotate ($self) {
    my $database = $self->_database or return;
    $self->render_later;
    return query_checked_p($database, 'SELECT pg_catalog.pg_rotate_logfile() AS rotated')->then(sub ($results) {
        my $rotated = $results->hash->{'rotated'};
        $self->app->log->info(
            sprintf 'User "%s" rotated the server log of server %d', $self->current_user->{'username'},
            $self->param('conn_id'),
        );
        return $self->render('json' => {'rotated' => $rotated ? \1 : \0});
    })->catch(sub ($err) {
        $self->_render_error($err, $database);
    });
}

# Missing privileges (42501) answer 403 with a readable message, a missing
# log directory (58P01) 404
sub _render_error ($self, $err, $database) {
    my $info = Gagnastjori::Plugin::Errors::pg_error_info($err, $database);
    $info->{'status'} = 404 if ($info->{'sqlstate'} // q{}) eq '58P01';
    if (($info->{'sqlstate'} // q{}) eq '42501') {
        $info->{'status'} = 403;
        $info->{'hint'} //=
            'Reading the server log needs superuser, pg_monitor (list) and pg_read_server_files or EXECUTE on pg_read_binary_file (read).';
    }
    my $status = delete $info->{'status'};
    my $error  = delete $info->{'error'};
    return $self->reply->json_error($status, $error, %{$info});
}

# Pooled connection to the server's maintenance database; 404 when the
# viewer is switched off
sub _database ($self) {
    if (!$self->server_log_enabled) {
        $self->reply->json_error(404, 'The server log viewer is switched off', 'detail' => 'server_log.enabled is 0 in the configuration');
        return;
    }
    my $database = eval { $self->connmgr->database($self->session_id, $self->current_user->{'id'}, $self->param('conn_id')) };
    return $database if $database;
    $self->reply->pg_error($@);
    return;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::ServerLog - Server log files: settings, list, blocks, rotation

=cut

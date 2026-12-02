package Gagnastjori::Controller::ERD;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::JSON   qw(decode_json);
use Mojo::Util   qw(encode);
use Scalar::Util qw(blessed);

use Gagnastjori::Service::ERD         qw(diagram_p);
use Gagnastjori::Service::ERD::Script qw(script_p);

# Entity-relationship diagrams (see Gagnastjori::Service::ERD):
#
#   GET    .../db/:dbname/erd?schema=...[&table=...]   tables, columns, keys
#   GET    .../db/:dbname/erd/script?schema=...[&table=...][&tables=[[schema, name], ...]]
#          [&drop=1][&indexes=0][&comments=0]   DDL script { sql, tables, truncated }
#   GET    .../db/:dbname/erd/layout?scope=...         saved positions and details
#   PUT    .../db/:dbname/erd/layout  { scope, details, positions: [{schema, name, x, y, details?}] }
#   DELETE .../db/:dbname/erd/layout?scope=...         back to the automatic layout
#
# Without schema the diagram shows all schemas except the system ones; with
# table the table and its neighbours along foreign keys. Scopes: "database",
# "schema:<name>", "table:<schema>.<name>". The script can be limited to
# some tables of the diagram (tables: JSON list of [schema, name]).

my $MAX_NAME_BYTES = 63;
my $MAX_POSITIONS  = 1000;
my $MAX_COORDINATE = 1_000_000;
my $MAX_SCOPE      = 300;
my $MAX_SELECTED   = 1000;

sub diagram ($self) {
    return $self->_with_scope(sub ($database, $scope) { diagram_p($database, $scope); });
}

sub script ($self) {
    my %options;
    for my $name (qw(drop indexes comments)) {
        my $value = $self->param($name);
        next                                            if !defined $value;
        return $self->_invalid($name, 'must be 0 or 1') if $value !~ m/\A[01]\z/x;
        $options{$name} = $value;
    }
    my $tables = $self->param('tables');
    if (defined $tables) {
        my $list = eval { decode_json($tables) };
        return $self->_invalid('tables', 'must be a list of [schema, name]')
            if ref $list ne 'ARRAY'  ||
            !@{$list}                ||
            @{$list} > $MAX_SELECTED ||
            grep { ref $_ ne 'ARRAY' || @{$_} != 2 || !_name($_->[0]) || !_name($_->[1]) } @{$list};
        $options{'tables'} = $list;
    }
    return $self->_with_scope(sub ($database, $scope) { script_p($database, {%{$scope}, %options}); });
}

# Run a service function for the scope given by the query parameters
sub _with_scope ($self, $service) {
    my %scope;
    for my $name (qw(schema table)) {
        my $value = $self->param($name);
        next                                                 if !defined $value || $value eq '';
        return $self->_invalid($name, 'is not a valid name') if !_name($value);
        $scope{$name} = $value;
    }
    return $self->_invalid('schema', 'is required') if defined $scope{'table'} && !defined $scope{'schema'};

    return if !$self->require_visible($self->permission_target({'schema' => $scope{'schema'}, 'object' => $scope{'table'}}));

    # Only tables the user may see (docs/berechtigungskonzept.md section 7.2)
    $scope{'visible'} = sub ($schema, $name) { $self->visible({'schema' => $schema, 'object' => $name}) }
        if !$self->current_user->{'is_admin'};
    my $database = $self->_database or return;
    $self->render_later;
    return $service->($database, \%scope)->then(sub ($answer) {
        $self->render('json' => $answer);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

sub layout ($self) {
    my $scope  = $self->_scope($self->param('scope')) or return;
    my $server = $self->_server                       or return;
    my $layout = $self->erd_layouts->find($self->current_user->{'id'}, $server->{'id'}, $self->param('dbname'), $scope);
    return $self->render(
        'json' => {
            'scope'     => $scope,
            'positions' => $layout                          ? $layout->{'positions'} : undef,
            'details'   => !$layout || $layout->{'details'} ? \1                     : \0,
        },
    );
}

sub save_layout ($self) {
    my $json = $self->req->json;
    return $self->reply->json_error(400, 'JSON object expected') if ref $json ne 'HASH';
    my $scope     = $self->_scope($json->{'scope'}) or return;
    my $positions = $json->{'positions'};
    return $self->_invalid('positions', 'must be a list')                                 if ref $positions ne 'ARRAY';
    return $self->_invalid('positions', "must not have more than $MAX_POSITIONS entries") if @{$positions} > $MAX_POSITIONS;
    my $details = $json->{'details'} // 1;
    return $self->_invalid('details', 'must be a boolean') if !_boolean($details);

    my @clean;
    for my $index (0 .. $#{$positions}) {
        my $entry = $positions->[$index];
        return $self->_invalid("positions.$index", 'must be {schema, name, x, y, details?}')
            if ref $entry ne 'HASH'     ||
            !_name($entry->{'schema'})  ||
            !_name($entry->{'name'})    ||
            !_coordinate($entry->{'x'}) ||
            !_coordinate($entry->{'y'}) ||
            (defined $entry->{'details'} && !_boolean($entry->{'details'}));
        push @clean, {
            'schema' => $entry->{'schema'},
            'name'   => $entry->{'name'},
            'x'      => 0 + sprintf('%.1f', $entry->{'x'}),
            'y'      => 0 + sprintf('%.1f', $entry->{'y'}),

            # Only tables that differ from the diagram's choice
            (
                defined $entry->{'details'} &&
                    ($entry->{'details'} ? 1 : 0) != ($details ? 1 : 0) ? ('details' => $entry->{'details'} ? \1 : \0) : ()
            ),
        };
    }
    my $server = $self->_server or return;
    $self->erd_layouts->save($self->current_user->{'id'}, $server->{'id'}, $self->param('dbname'), $scope, \@clean, $details ? 1 : 0);
    return $self->render('json' => {'scope' => $scope, 'saved' => scalar @clean});
}

sub reset_layout ($self) {
    my $scope   = $self->_scope($self->param('scope')) or return;
    my $server  = $self->_server                       or return;
    my $removed = $self->erd_layouts->remove($self->current_user->{'id'}, $server->{'id'}, $self->param('dbname'), $scope);
    return $self->render('json' => {'scope' => $scope, 'removed' => $removed ? \1 : \0});
}

# Scopes are short strings written by the frontend
sub _scope ($self, $scope) {
    return $scope
        if defined $scope           &&
        !ref $scope                 &&
        length $scope <= $MAX_SCOPE &&
        $scope =~ m/\A(?:database|schema:.+|table:.+)\z/xs &&
        $scope !~ m/[\x00-\x1f\x7f]/x;
    $self->_invalid('scope', 'must be database, schema:<name> or table:<schema>.<name>');
    return;
}

sub _invalid ($self, $field, $message) {
    return $self->reply->json_error(422, 'Invalid input', 'detail' => "$field: $message", 'fields' => {$field => $message});
}

# The user may use the server profile (404 otherwise)
sub _server ($self) {
    my $server = $self->accessible_server($self->param('conn_id'));
    return $server if $server;
    $self->reply->json_error(404, 'Server not found');
    return;
}

sub _database ($self) {
    my $database =
        eval { $self->connmgr->database($self->session_id, $self->current_user->{'id'}, $self->param('conn_id'), $self->param('dbname')) };
    return $database if $database;
    $self->reply->pg_error($@);
    return;
}

sub _name ($value) {
    return defined $value                                  &&
        !ref $value                                        &&
        $value ne ''                                       &&
        length(encode('UTF-8', $value)) <= $MAX_NAME_BYTES &&
        $value !~ m/[\x00-\x1f\x7f]/x;
}

# JSON true/false (or 0/1)
sub _boolean ($value) {
    return (blessed($value) && $value->isa('JSON::PP::Boolean')) || (defined $value && !ref $value && $value =~ m/\A[01]\z/x);
}

sub _coordinate ($value) {
    return defined $value && !ref $value && $value =~ m/\A-?\d+(?:\.\d+)?\z/x && abs $value <= $MAX_COORDINATE;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::ERD - Entity-relationship diagrams and their saved layouts

=cut

package Gagnastjori::Controller::Tree;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::JSON qw(decode_json);
use Mojo::Util qw(url_escape);

use Gagnastjori::Service::DDL::Visible qw(hide_definition);
use Gagnastjori::Service::Wraparound   qw(wraparound_state worst_level);

# Lazy-loading object tree. Every action answers with an array of nodes:
#   { id, label, type, has_children, metadata }
# Node ids are unique per server: "conn/<id>/db/<name>/schema/<name>/..."
# with every name URL-escaped.

# GET /api/connections/:conn_id/databases - only those the user may see
sub databases ($self) {
    my $conn = $self->param('conn_id');
    return $self->_run(
        undef,
        sub ($database) { $self->inspector->databases_p($database); },
        sub ($row) {
            my $id = _id('conn', $conn, 'db', $row->{'name'});
            return {
                'id'           => $id,
                'label'        => $row->{'name'},
                'type'         => 'database',
                'has_children' => ($row->{'allow_connections'} && $row->{'can_connect'}) ? \1 : \0,
                'metadata'     => {
                    'conn_id'           => $conn + 0,
                    'dbname'            => $row->{'name'},
                    'owner'             => $row->{'owner'},
                    'encoding'          => $row->{'encoding'},
                    'size_bytes'        => _num($row->{'size_bytes'}),
                    'allow_connections' => _bool($row->{'allow_connections'}),
                    'can_connect'       => _bool($row->{'can_connect'}),
                    'comment'           => $row->{'comment'},
                    'xid_age'           => _num($row->{'xid_age'}),
                    'mxid_age'          => _num($row->{'mxid_age'}),
                    'wraparound_level'  => _wraparound_level($row),
                },
            };
        },
        sub ($row) { $self->visible({'dbname' => $row->{'name'}}) },
    );
}

# Most severe wraparound level of a database (Service::Wraparound)
sub _wraparound_level ($row) {
    my $settings = ref $row->{'wraparound_settings'} ? $row->{'wraparound_settings'} : decode_json($row->{'wraparound_settings'} // '{}');
    return worst_level(
        map { ($_->{'level'}) } grep { defined } wraparound_state($row->{'xid_age'}, $settings, 'xid'),
        wraparound_state($row->{'mxid_age'}, $settings, 'mxid'),
    );
}

# GET /api/connections/:conn_id/tree/roles - login roles and groups (roles
# without LOGIN) of the server
sub roles ($self) {
    my $conn = $self->param('conn_id');
    return $self->_run(
        undef,
        sub ($database) { $self->inspector->roles_p($database); },
        sub ($row) {
            return {
                'id'           => _id('conn', $conn, 'role', $row->{'name'}),
                'label'        => $row->{'name'},
                'type'         => $row->{'can_login'} ? 'login_role' : 'group_role',
                'has_children' => \0,
                'metadata'     => {
                    'conn_id'          => $conn + 0,
                    'role'             => $row->{'name'},
                    'can_login'        => _bool($row->{'can_login'}),
                    'is_superuser'     => _bool($row->{'is_superuser'}),
                    'connection_limit' => _num($row->{'connection_limit'}),
                    'valid_until'      => $row->{'valid_until'},
                    'member_of'        => $row->{'member_of'} // [],
                    'is_current'       => _bool($row->{'is_current'}),
                    'comment'          => $row->{'comment'},
                },
            };
        },
    );
}

# GET /api/connections/:conn_id/db/:dbname/schemas
sub schemas ($self) {
    my ($conn, $dbname) = ($self->param('conn_id'), $self->param('dbname'));
    return $self->_run(
        $dbname,
        sub ($database) { $self->inspector->schemas_p($database); },
        sub ($row) {
            return {
                'id'           => _id('conn', $conn, 'db', $dbname, 'schema', $row->{'name'}),
                'label'        => $row->{'name'},
                'type'         => 'schema',
                'has_children' => \1,
                'metadata'     => {
                    'conn_id'   => $conn + 0,
                    'dbname'    => $dbname,
                    'schema'    => $row->{'name'},
                    'owner'     => $row->{'owner'},
                    'is_system' => _bool($row->{'is_system'}),
                    'comment'   => $row->{'comment'},
                },
            };
        },
        sub ($row) { $self->visible({'schema' => $row->{'name'}}) },
    );
}

# GET /api/connections/:conn_id/db/:dbname/extensions
sub extensions ($self) {
    my ($conn, $dbname) = ($self->param('conn_id'), $self->param('dbname'));
    my $visible = $self->visible_places;
    return $self->_run(
        $dbname,
        sub ($database) { $self->inspector->extensions_p($database); },
        sub ($row) {
            return {
                'id'           => _id('conn', $conn, 'db', $dbname, 'extension', $row->{'name'}),
                'label'        => $row->{'name'},
                'type'         => 'extension',
                'has_children' => \0,
                'metadata'     => {
                    'conn_id'         => $conn + 0,
                    'dbname'          => $dbname,
                    'extension'       => $row->{'name'},
                    'version'         => $row->{'version'},
                    'default_version' => $row->{'default_version'},
                    'schema'          => $visible->({'schema' => $row->{'schema'}}) ? $row->{'schema'} : undef,
                    'relocatable'     => _bool($row->{'relocatable'}),
                    'comment'         => $row->{'comment'},
                },
            };
        },
    );
}

# GET /api/connections/:conn_id/db/:dbname/schemas/:schema/relations
sub relations ($self) {
    my ($conn, $dbname, $schema) = map { $self->param($_) } qw(conn_id dbname schema);
    return $self->_run(
        $dbname, sub ($database) { $self->inspector->relations_p($database, $schema); },
        sub ($row) { _relation_node($conn, $dbname, $schema, $row); },
        $self->_visible_object,
    );
}

# GET /api/connections/:conn_id/db/:dbname/schemas/:schema/functions
# Functions (kind function, window, aggregate) and procedures; overloads
# share a name, the identity arguments tell them apart.
sub functions ($self) {
    my ($conn, $dbname, $schema) = map { $self->param($_) } qw(conn_id dbname schema);
    my %kinds = ('f' => 'function', 'w' => 'window', 'a' => 'aggregate', 'p' => 'procedure');
    return $self->_run(
        $dbname,
        sub ($database) { $self->inspector->routines_p($database, $schema); },
        sub ($row) {
            my $kind = $kinds{$row->{'kind'}} // 'function';
            return {
                'id'           => _id('conn', $conn, 'db', $dbname, 'routine', $schema, $row->{'name'}, $row->{'arguments'}),
                'label'        => "$row->{'name'}($row->{'arguments'})",
                'type'         => $kind eq 'procedure' ? 'procedure' : 'function',
                'has_children' => \0,
                'metadata'     => {
                    'conn_id'   => $conn + 0,
                    'dbname'    => $dbname,
                    'schema'    => $schema,
                    'name'      => $row->{'name'},
                    'arguments' => $row->{'arguments'},
                    'kind'      => $kind,
                    'returns'   => $row->{'returns'},
                    'language'  => $row->{'language'},
                    'owner'     => $row->{'owner'},
                    'comment'   => $row->{'comment'},
                },
            };
        },
        $self->_visible_object,
    );
}

# GET /api/connections/:conn_id/db/:dbname/schemas/:schema/types
# Enum, composite and range types (type "type") and domains (type "domain")
sub types ($self) {
    my ($conn, $dbname, $schema) = map { $self->param($_) } qw(conn_id dbname schema);
    return $self->_run(
        $dbname,
        sub ($database) { $self->inspector->types_p($database, $schema); },
        sub ($row) {
            return {
                'id'           => _id('conn', $conn, 'db', $dbname, 'type', $schema, $row->{'name'}),
                'label'        => $row->{'name'},
                'type'         => $row->{'kind'} eq 'domain' ? 'domain' : 'type',
                'has_children' => \0,
                'metadata'     => {
                    'conn_id'    => $conn + 0,
                    'dbname'     => $dbname,
                    'schema'     => $schema,
                    'name'       => $row->{'name'},
                    'kind'       => $row->{'kind'},
                    'base_type'  => $row->{'base_type'},
                    'not_null'   => _bool($row->{'not_null'}),
                    'values'     => $row->{'values'},
                    'attributes' => _num($row->{'attributes'}),
                    'owner'      => $row->{'owner'},
                    'comment'    => $row->{'comment'},
                },
            };
        },
        $self->_visible_object,
    );
}

# GET /api/connections/:conn_id/db/:dbname/tables/:schema/:table/partitions
sub partitions ($self) {
    my ($conn, $dbname, $schema, $table) = map { $self->param($_) } qw(conn_id dbname schema table);
    return $self->_run(
        $dbname, sub ($database) { $self->inspector->partitions_p($database, $schema, $table); },
        sub ($row) { _relation_node($conn, $dbname, $row->{'schema'}, $row); },
        sub ($row) { $self->visible({'schema' => $row->{'schema'}, 'object' => $row->{'name'}}) },
    );
}

# GET /api/connections/:conn_id/db/:dbname/tables/:schema/:table/columns
sub columns ($self) {
    my ($conn, $dbname, $schema, $table) = map { $self->param($_) } qw(conn_id dbname schema table);
    my $base = _id('conn', $conn, 'db', $dbname, 'rel', $schema, $table);
    return $self->_run(
        $dbname,
        sub ($database) { $self->inspector->columns_p($database, $schema, $table); },
        sub ($row) {
            return {
                'id'           => "$base/column/" . url_escape($row->{'name'}),
                'label'        => $row->{'name'},
                'type'         => 'column',
                'has_children' => \0,
                'metadata'     => {
                    'position'       => _num($row->{'position'}),
                    'data_type'      => $row->{'data_type'},
                    'udt_name'       => $row->{'udt_name'},
                    'nullable'       => _bool($row->{'nullable'}),
                    'default_value'  => $row->{'default_value'},
                    'is_identity'    => _bool($row->{'is_identity'}),
                    'is_generated'   => _bool($row->{'is_generated'}),
                    'is_primary_key' => _bool($row->{'is_primary_key'}),
                    'comment'        => $row->{'comment'},
                },
            };
        },
    );
}

# GET /api/connections/:conn_id/db/:dbname/tables/:schema/:table/indexes
sub indexes ($self) {
    my ($conn, $dbname, $schema, $table) = map { $self->param($_) } qw(conn_id dbname schema table);
    my $base = _id('conn', $conn, 'db', $dbname, 'rel', $schema, $table);
    return $self->_run(
        $dbname,
        sub ($database) { $self->inspector->indexes_p($database, $schema, $table); },
        sub ($row) {
            return {
                'id'           => "$base/index/" . url_escape($row->{'name'}),
                'label'        => $row->{'name'},
                'type'         => 'index',
                'has_children' => \0,
                'metadata'     => {
                    'definition'   => $row->{'definition'},
                    'method'       => $row->{'method'},
                    'tablespace'   => $row->{'tablespace'},
                    'is_unique'    => _bool($row->{'is_unique'}),
                    'is_primary'   => _bool($row->{'is_primary'}),
                    'is_valid'     => _bool($row->{'is_valid'}),
                    'is_leftover'  => _bool($row->{'is_leftover'}),
                    'is_clustered' => _bool($row->{'is_clustered'}),
                    'size_bytes'   => _num($row->{'size_bytes'}),
                },
            };
        },
    );
}

# GET /api/connections/:conn_id/db/:dbname/tables/:schema/:table/constraints
sub constraints ($self) {
    my ($conn, $dbname, $schema, $table) = map { $self->param($_) } qw(conn_id dbname schema table);
    my $base    = _id('conn', $conn, 'db', $dbname, 'rel', $schema, $table);
    my $visible = $self->visible_places;
    return $self->_run(
        $dbname,
        sub ($database) { $self->inspector->constraints_p($database, $schema, $table); },
        sub ($row) {
            my $hidden = hide_definition($row, $visible, {'schema' => $row->{'ref_schema'}, 'object' => $row->{'ref_name'}});
            return {
                'id'           => "$base/constraint/" . url_escape($row->{'name'}),
                'label'        => $row->{'name'},
                'type'         => 'constraint',
                'has_children' => \0,
                'metadata'     => {
                    'kind'             => $row->{'kind'},
                    'definition'       => $row->{'definition'},
                    'references_table' => $hidden ? undef : $row->{'references_table'},
                    'hidden'           => $row->{'hidden'},
                    'deferrable'       => _bool($row->{'deferrable'}),
                    'deferred'         => _bool($row->{'deferred'}),
                    'validated'        => _bool($row->{'validated'}),
                    'comment'          => $row->{'comment'},
                },
            };
        },
    );
}

# GET /api/connections/:conn_id/db/:dbname/tables/:schema/:table/triggers
sub triggers ($self) {
    my ($conn, $dbname, $schema, $table) = map { $self->param($_) } qw(conn_id dbname schema table);
    my $base    = _id('conn', $conn, 'db', $dbname, 'rel', $schema, $table);
    my %enabled = ('O' => 'origin', 'D' => 'disabled', 'R' => 'replica', 'A' => 'always');
    my $visible = $self->visible_places;
    return $self->_run(
        $dbname,
        sub ($database) { $self->inspector->triggers_p($database, $schema, $table); },
        sub ($row) {
            hide_definition(
                $row, $visible,
                map { +{'schema' => $row->{"${_}_schema"}, 'object' => $row->{"${_}_name"}} } qw(function from),
            );
            return {
                'id'           => "$base/trigger/" . url_escape($row->{'name'}),
                'label'        => $row->{'name'},
                'type'         => 'trigger',
                'has_children' => \0,
                'metadata'     => {
                    'enabled'       => $enabled{$row->{'enabled'}} // $row->{'enabled'},
                    'definition'    => $row->{'definition'},
                    'hidden'        => $row->{'hidden'},
                    'is_constraint' => _bool($row->{'is_constraint'}),
                    'inherited'     => _bool($row->{'inherited'}),
                    'comment'       => $row->{'comment'},
                },
            };
        },
    );
}

# Get a pooled connection, run the catalog query and render the nodes.
# $keep: optional filter of the rows (objects the user may see)
sub _run ($self, $dbname, $query, $to_node, $keep = undef) {
    my $database = eval { $self->connmgr->database($self->session_id, $self->current_user->{'id'}, $self->param('conn_id'), $dbname) } or
        return $self->reply->pg_error($@);

    $self->render_later;
    return $query->($database)->then(sub ($rows) {
        $self->render('json' => [map { $to_node->($_) } grep { !$keep || $keep->($_) } @{$rows}]);
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# Filter for _run: objects ({name}) of the route's schema the user may see
sub _visible_object ($self) {
    return sub ($row) { $self->visible({'object' => $row->{'name'}}) };
}

sub _relation_node ($conn, $dbname, $schema, $row) {
    return {
        'id'           => _id('conn', $conn, 'db', $dbname, 'rel', $schema, $row->{'name'}),
        'label'        => $row->{'name'},
        'type'         => $row->{'kind'},
        'has_children' => $row->{'kind'} eq 'sequence' ? \0 : \1,
        'metadata'     => {
            'conn_id'         => $conn + 0,
            'dbname'          => $dbname,
            'schema'          => $schema,
            'table'           => $row->{'name'},
            'relkind'         => $row->{'relkind'},
            'owner'           => $row->{'owner'},
            'estimated_rows'  => _num($row->{'estimated_rows'}),
            'total_bytes'     => _num($row->{'total_bytes'}),
            'partition_bound' => $row->{'partition_bound'},
            'comment'         => $row->{'comment'},
        },
    };
}

sub _id (@parts) {
    return join '/', map { url_escape($_ // '') } @parts;
}

sub _num ($value) { return defined $value ? $value + 0 : undef; }

sub _bool ($value) { return $value ? \1 : \0; }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::Tree - Lazy-loading object tree endpoints

=head1 DESCRIPTION

Each endpoint returns the child nodes of one tree level, queried
non-blocking through L<Gagnastjori::Service::Inspector> on the session's
pooled connection to the requested database.

Known limitation: object names containing C</> cannot be addressed, because
the path is decoded before routing.

=cut

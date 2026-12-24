package Gagnastjori::Service::DDL;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

use Gagnastjori::Service::DDL::Column;
use Gagnastjori::Service::DDL::Constraint;
use Gagnastjori::Service::DDL::Database;
use Gagnastjori::Service::DDL::Domain;
use Gagnastjori::Service::DDL::Extension;
use Gagnastjori::Service::DDL::Function;
use Gagnastjori::Service::DDL::Index;
use Gagnastjori::Service::DDL::MaterializedView;
use Gagnastjori::Service::DDL::Role;
use Gagnastjori::Service::DDL::Schema;
use Gagnastjori::Service::DDL::Sequence;
use Gagnastjori::Service::DDL::Table;
use Gagnastjori::Service::DDL::Trigger;
use Gagnastjori::Service::DDL::Type;
use Gagnastjori::Service::DDL::View;

our @EXPORT_OK = qw(ddl_kind ddl_kinds);

# Creating, changing and dropping database objects. Every object kind is a
# class with the same interface (see Gagnastjori::Service::DDL::Schema):
#
#   transactional(\%request)      statements may run in one transaction
#                                 (request: {action, request => JSON body})
#   create($dbh, \%values)        → list of SQL statements
#   alter($dbh, \%target, \%changes)
#   drop($dbh, \%target, \%options)
#   properties_p($database, \%target, $visible) → promise of a hash (edit/drop
#                                 dialogs)
#   label(\%target)               → name for logs
#
# Optional:
#   level                         'server' for objects of the whole server
#                                 (run on the maintenance database), default
#                                 'database'
#   options_p($database, \%query, $visible) → promise of choices for the dialogs
#                                 (query: parameters of GET .../options)
#   prepare(\%context, $action, \%target, \%input) before execution
#                                 (context: connmgr, user_id, server_id)
#   validate_p($database, $action, \%input, \%target) → promise; checks input
#                                 against the database (e.g. type names) before building
#                                 (input: values, changes or the options of an action)
#   actions, action($dbh, $action, \%target, \%options) further operations
#                                 (e.g. truncate), POST .../ddl/:kind/action/:action
#   redact($sql)                  statement as shown, logged and stored
#                                 (e.g. passwords masked)
#   defined_views($action, \%object, \%changes), defines_view($sql),
#   view_sources_p($database, \%view)  views whose query the request writes,
#                                 the statement that does so, and what the
#                                 query reads: checked right after the statement
#
# $visible tells whether the user may see a place ({schema}, {schema, object},
# {dbname}): names from the catalog that end up in an answer go through it
# (Gagnastjori::Service::DDL::Visible).
#
# Builders only produce SQL: identifiers are quoted with quote_identifier,
# literals (comments) with quote - DDL statements take no bind parameters.
# Invalid input dies with a 422 Gagnastjori::Exception naming the field
# (helpers in Gagnastjori::Service::DDL::Util).

my %KINDS = (
    'column'     => 'Gagnastjori::Service::DDL::Column',
    'constraint' => 'Gagnastjori::Service::DDL::Constraint',
    'database'   => 'Gagnastjori::Service::DDL::Database',
    'domain'     => 'Gagnastjori::Service::DDL::Domain',
    'extension'  => 'Gagnastjori::Service::DDL::Extension',
    'function'   => 'Gagnastjori::Service::DDL::Function',
    'index'      => 'Gagnastjori::Service::DDL::Index',
    'matview'    => 'Gagnastjori::Service::DDL::MaterializedView',
    'role'       => 'Gagnastjori::Service::DDL::Role',
    'schema'     => 'Gagnastjori::Service::DDL::Schema',
    'sequence'   => 'Gagnastjori::Service::DDL::Sequence',
    'table'      => 'Gagnastjori::Service::DDL::Table',
    'trigger'    => 'Gagnastjori::Service::DDL::Trigger',
    'type'       => 'Gagnastjori::Service::DDL::Type',
    'view'       => 'Gagnastjori::Service::DDL::View',
);

# Class of an object kind, or undef
# Names of all kinds, sorted
sub ddl_kinds () { my @names = sort keys %KINDS; return @names; }

sub ddl_kind ($name) {
    return defined $name ? $KINDS{$name} : undef;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL - SQL builders for creating, changing and dropping objects

=head1 DESCRIPTION

Registry of object kinds (C<ddl_kind>). The controller L<Gagnastjori::Controller::DDL> previews or
executes the statements a kind builds.

=cut

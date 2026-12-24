package Gagnastjori::Service::DDL::RunsText;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK = qw(runs_text_symbols called_runs_text_p called_functions_p);

# What the functions called in views and expressions do and where they are,
# for the permission checks of Controller::DDL.

# Functions that run SQL given as text or read a table named by it, by their C
# symbol: name, schema and other attributes can be changed with ddl.alter.
# Views (#5) and expressions (#20) calling one need query.run.
my @RUNS_TEXT = (
    qw(query_to_xml query_to_xmlschema query_to_xml_and_xmlschema cursor_to_xml cursor_to_xmlschema),
    qw(table_to_xml table_to_xmlschema table_to_xml_and_xmlschema),
    qw(schema_to_xml schema_to_xmlschema schema_to_xml_and_xmlschema),
    qw(database_to_xml database_to_xmlschema database_to_xml_and_xmlschema),
    qw(ts_stat1 ts_stat2 tsquery_rewrite_query),

    # row changes of any table
    qw(pg_logical_slot_get_changes pg_logical_slot_get_binary_changes),
    qw(pg_logical_slot_peek_changes pg_logical_slot_peek_binary_changes),

    # extensions tablefunc, xml2, dblink
    qw(crosstab crosstab_hash connectby_text connectby_text_serial xpath_table),
    qw(dblink_record dblink_exec dblink_open dblink_send_query),
    qw(dblink_build_sql_insert dblink_build_sql_update dblink_build_sql_delete),
);

# prosrc = $2 also holds for a function created under another name for the
# same C symbol. The cast to name shortens long names as PostgreSQL does.
my $SQL_CALLED = <<~'SQL';
  SELECT p.proname AS name
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_language l ON l.oid = p.prolang
   WHERE p.proname = ANY ($1::pg_catalog.name[])
     AND l.lanname IN ('internal', 'c')
     AND p.prosrc = ANY ($2)
   ORDER BY p.proname
   LIMIT 1
  SQL

# Without a schema, a name means the functions in the search_path; which of
# them depends on the arguments, so all count. Not those of an extension that
# overload a built-in function (citext: replace, ...), or its use would depend
# on where the extension is.
my $SQL_FUNCTIONS = <<~'SQL';
  SELECT DISTINCT n.nspname AS schema, p.proname AS name
    FROM unnest($1::pg_catalog.name[], $2::pg_catalog.name[]) AS c(schema, name)
    JOIN pg_catalog.pg_proc p ON p.proname = c.name
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
     AND (n.nspname = c.schema
          OR c.schema IS NULL AND n.nspname = ANY (pg_catalog.current_schemas(true))
             AND NOT (EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                               WHERE d.classid = 'pg_catalog.pg_proc'::pg_catalog.regclass AND d.objid = p.oid AND d.deptype = 'e')
                      AND EXISTS (SELECT 1 FROM pg_catalog.pg_proc b
                                   WHERE b.proname = p.proname AND b.pronamespace = 'pg_catalog'::pg_catalog.regnamespace)))
   ORDER BY 1, 2
  SQL

sub runs_text_symbols () { return [@RUNS_TEXT]; }

# Promise of the name of a function that runs text among the called functions
# (see calls_in_expressions), or undef. The schema is not looked at: which
# function a name means is only known when PostgreSQL has parsed the call.
sub called_runs_text_p ($database, $calls) {
    return query_checked_p($database, $SQL_CALLED, [map { $_->[1] } @{$calls}], \@RUNS_TEXT)->then(sub ($results) {
        return ($results->hash // {})->{'name'};
    });
}

# Promise of the functions the calls (see calls_in_expressions) may mean at this
# moment, without built-in ones: [{schema, name}, ...]
sub called_functions_p ($database, $calls) {
    my @schemas = map { $_->[0] } @{$calls};
    my @names   = map { $_->[1] } @{$calls};
    return query_checked_p($database, $SQL_FUNCTIONS, \@schemas, \@names)->then(sub ($results) {
        $results->hashes->to_array;
    });
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::RunsText - Functions that run SQL given as text, and what calls mean

=cut

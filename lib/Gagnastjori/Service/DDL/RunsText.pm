package Gagnastjori::Service::DDL::RunsText;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK = qw(runs_text_symbols called_runs_text_p);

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

sub runs_text_symbols () { return [@RUNS_TEXT]; }

# Promise of the name of a function that runs text among the called names
# (see calls_in_expressions), or undef. The schema is not looked at: which
# function a name means is only known when PostgreSQL has parsed the call.
sub called_runs_text_p ($database, $names) {
    return query_checked_p($database, $SQL_CALLED, $names, \@RUNS_TEXT)->then(sub ($results) {
        return ($results->hash // {})->{'name'};
    });
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::RunsText - Functions that run SQL given as text

=cut

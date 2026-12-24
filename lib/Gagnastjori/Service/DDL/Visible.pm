package Gagnastjori::Service::DDL::Visible;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK = qw(visible_schemas visible_rows keep_visible is_hidden hide_definition dependents_p dependent_views_p);

# Names from the catalog in the answers of the DDL dialogs and the object
# tree, limited to what the user may see (#8).
#
# $visible is a function that tells whether a place ({schema}, {schema,
# object} or {dbname}) is visible (helper visible_place). Rows of a list have
# a label (what is shown) and the place that decides: schema and object, the
# table for what belongs to one. What is left out of a list is counted in
# "hidden" ({list => number}): a DROP ... CASCADE affects it all the same.

# Views and materialized views reading the relation $1
my $SQL_DEPENDENT_VIEWS = <<~'SQL';
  SELECT DISTINCT v.oid::pg_catalog.regclass::text AS label, n.nspname AS schema, v.relname AS object
    FROM pg_catalog.pg_depend d
    JOIN pg_catalog.pg_rewrite r ON r.oid = d.objid
    JOIN pg_catalog.pg_class v ON v.oid = r.ev_class
    JOIN pg_catalog.pg_namespace n ON n.oid = v.relnamespace
   WHERE d.classid = 'pg_catalog.pg_rewrite'::pg_catalog.regclass
     AND d.refclassid = 'pg_catalog.pg_class'::pg_catalog.regclass
     AND d.refobjid = $1 AND v.oid <> $1
   ORDER BY 1
  SQL

# Description (in the server's language) and place of objects given by a
# query for classid, objid and objsubid. Views are named by their relation;
# indexes, triggers, defaults, constraints, policies and statistics belong to
# their table, constraints of a domain to the domain. Other objects without a
# schema (casts, ...) have no place.
my $SQL_DEPENDENTS = <<~'SQL';
  WITH dependent AS (
    SELECT DISTINCT s.classid, s.objid, s.objsubid, cat.relname AS catalog
      FROM (%s) s
      JOIN pg_catalog.pg_class cat ON cat.oid = s.classid
  ), owner AS (
    SELECT d.*, r.ev_class,
           COALESCE(r.ev_class, ad.adrelid, NULLIF(con.conrelid, 0), tg.tgrelid, pol.polrelid, st.stxrelid, ix.indrelid,
                    CASE d.catalog WHEN 'pg_class' THEN d.objid END) AS relation,
           COALESCE(NULLIF(con.contypid, 0), CASE d.catalog WHEN 'pg_type' THEN d.objid END) AS type
      FROM dependent d
      LEFT JOIN pg_catalog.pg_rewrite r ON d.catalog = 'pg_rewrite' AND r.oid = d.objid
      LEFT JOIN pg_catalog.pg_attrdef ad ON d.catalog = 'pg_attrdef' AND ad.oid = d.objid
      LEFT JOIN pg_catalog.pg_constraint con ON d.catalog = 'pg_constraint' AND con.oid = d.objid
      LEFT JOIN pg_catalog.pg_trigger tg ON d.catalog = 'pg_trigger' AND tg.oid = d.objid
      LEFT JOIN pg_catalog.pg_policy pol ON d.catalog = 'pg_policy' AND pol.oid = d.objid
      LEFT JOIN pg_catalog.pg_statistic_ext st ON d.catalog = 'pg_statistic_ext' AND st.oid = d.objid
      LEFT JOIN pg_catalog.pg_index ix ON d.catalog = 'pg_class' AND ix.indexrelid = d.objid
  )
  SELECT DISTINCT
         CASE WHEN o.ev_class IS NOT NULL
              THEN pg_catalog.pg_describe_object('pg_catalog.pg_class'::pg_catalog.regclass, o.ev_class, 0)
              ELSE pg_catalog.pg_describe_object(o.classid, o.objid, o.objsubid) END AS label,
         n.nspname AS schema,
         COALESCE(c.relname, element.typname, t.typname, p.proname, op.oprname, opc.opcname, opf.opfname) AS object
    FROM owner o
    LEFT JOIN pg_catalog.pg_class c ON c.oid = o.relation
    LEFT JOIN pg_catalog.pg_type t ON t.oid = o.type
    LEFT JOIN pg_catalog.pg_type element ON element.typarray = t.oid
    LEFT JOIN pg_catalog.pg_proc p ON o.catalog = 'pg_proc' AND p.oid = o.objid
    LEFT JOIN pg_catalog.pg_operator op ON o.catalog = 'pg_operator' AND op.oid = o.objid
    LEFT JOIN pg_catalog.pg_opclass opc ON o.catalog = 'pg_opclass' AND opc.oid = o.objid
    LEFT JOIN pg_catalog.pg_opfamily opf ON o.catalog = 'pg_opfamily' AND opf.oid = o.objid
    LEFT JOIN pg_catalog.pg_namespace n
      ON n.oid = COALESCE(c.relnamespace, t.typnamespace, p.pronamespace, op.oprnamespace, opc.opcnamespace, opf.opfnamespace)
   ORDER BY 1
  SQL

sub visible_schemas ($names, $visible) {
    return [grep { $visible->({'schema' => $_}) } @{$names}];
}

# Rows ({schema, object, ...}) whose place is visible
sub visible_rows ($rows, $visible) {
    return [grep { $visible->({'schema' => $_->{'schema'}, 'object' => $_->{'object'}}) } @{$rows}];
}

# Labels of the visible rows (at most $max) as a list of the properties
sub keep_visible ($properties, $list, $rows, $visible, $max = undef) {
    my $kept = visible_rows($rows, $visible);
    $properties->{'hidden'}{$list} = @{$rows} - @{$kept};
    my @labels = map { $_->{'label'} } @{$kept};
    $properties->{$list} = [defined $max && @labels > $max ? @labels[0 .. $max - 1] : @labels];
    return;
}

# Whether an object something refers to ({schema, object}; without object:
# none) is hidden. Built-in ones are visible to everyone.
sub is_hidden ($place, $visible) {
    return 0 if !defined $place->{'object'} || $place->{'schema'} =~ m/\A(?:pg_catalog|information_schema)\z/x;
    return $visible->($place) ? 0 : 1;
}

# The definition of a constraint or trigger names other objects (@places as
# for is_hidden): it is left out if one of them is hidden. True if left out.
sub hide_definition ($row, $visible, @places) {
    my $hidden = grep { is_hidden($_, $visible) } @places;
    $row->{'hidden'}{'definition'} = $hidden ? 1 : 0;
    $row->{'definition'} = undef if $hidden;
    return $hidden;
}

# Rows (label, schema, object) for the objects $source selects (classid,
# objid, objsubid)
sub dependents_p ($database, $source, @bind) {
    return query_checked_p($database, sprintf($SQL_DEPENDENTS, $source), @bind)
        ->then(sub ($results) { return $results->hashes->to_array; });
}

sub dependent_views_p ($database, $oid) {
    return query_checked_p($database, $SQL_DEPENDENT_VIEWS, $oid)->then(sub ($results) {
        return $results->hashes->to_array;
    });
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Visible - Catalog names limited to what the user may see

=head1 DESCRIPTION

Used by the object kinds of L<Gagnastjori::Service::DDL> for choices,
dependency lists and definitions, and by L<Gagnastjori::Controller::Tree>.

=cut

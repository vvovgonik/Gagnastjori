package Gagnastjori::Service::DDL::Visible;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK =
    qw(visible_schemas visible_rows keep_visible is_hidden hide_definition dependents_p dependent_views_p hide_names_p hide_message hidden_notices_p);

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

# Objects and schemas with the place that decides (as for the dependents; the
# table for its TOAST table). qualifier: schema the text may put before the
# name. Names of plain characters are looked up in the words of the text ($2),
# others in the text itself ($1).
my $SQL_NAMED = <<~'SQL';
  SELECT DISTINCT o.dbname, o.schema, o.object, o.qualifier, o.name
    FROM (
      SELECT datname AS dbname, NULL::name AS schema, NULL::name AS object, NULL::name AS qualifier, datname AS name
        FROM pg_catalog.pg_database
      UNION ALL
      SELECT NULL, nspname, NULL, NULL, nspname FROM pg_catalog.pg_namespace
      UNION ALL
      SELECT NULL, place.nspname, i.object, n.nspname, i.name
        FROM (
          SELECT c.relnamespace AS namespace, COALESCE(owner.relnamespace, c.relnamespace) AS place,
                 COALESCE(owner.relname, t.relname, c.relname) AS object, c.relname AS name
            FROM pg_catalog.pg_class c
            LEFT JOIN pg_catalog.pg_index ix ON ix.indexrelid = c.oid
            LEFT JOIN pg_catalog.pg_class t ON t.oid = ix.indrelid
            LEFT JOIN pg_catalog.pg_class owner ON owner.reltoastrelid = COALESCE(t.oid, c.oid)
          UNION ALL
          SELECT t.typnamespace, t.typnamespace, t.typname, t.typname FROM pg_catalog.pg_type t
           WHERE NOT EXISTS (SELECT FROM pg_catalog.pg_type element WHERE element.typarray = t.oid)
          UNION ALL
          SELECT t.typnamespace, t.typnamespace, t.typname, con.conname
            FROM pg_catalog.pg_constraint con
            JOIN pg_catalog.pg_type t ON t.oid = con.contypid
          UNION ALL
          SELECT st.stxnamespace, c.relnamespace, c.relname, st.stxname
            FROM pg_catalog.pg_statistic_ext st
            JOIN pg_catalog.pg_class c ON c.oid = st.stxrelid
          UNION ALL
          SELECT pronamespace, pronamespace, proname, proname FROM pg_catalog.pg_proc
          UNION ALL
          SELECT oprnamespace, oprnamespace, oprname, oprname FROM pg_catalog.pg_operator
          UNION ALL
          SELECT opcnamespace, opcnamespace, opcname, opcname FROM pg_catalog.pg_opclass
          UNION ALL
          SELECT opfnamespace, opfnamespace, opfname, opfname FROM pg_catalog.pg_opfamily
        ) i
        JOIN pg_catalog.pg_namespace n ON n.oid = i.namespace
        JOIN pg_catalog.pg_namespace place ON place.oid = i.place
    ) o
   WHERE o.schema IS DISTINCT FROM 'information_schema' AND o.schema IS DISTINCT FROM 'pg_catalog'
     AND CASE WHEN o.name::text COLLATE "C" ~ '^[A-Za-z0-9_$]+$' THEN o.name::text = ANY ($2::text[])
              ELSE pg_catalog.strpos($1, o.name::text) > 0 OR pg_catalog.strpos($1, pg_catalog.replace(o.name::text, '"', '""')) > 0 END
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

# Promise; removes what names a hidden object from the message fields of a
# PostgreSQL error ({error, detail, hint}, #33). The texts come in the server's
# language, so the names are looked for, not the wording. A detail has a line
# per object: those lines are counted in "hidden". If the message itself names
# one, a general one replaces the whole text (the detail can tell its values).
# $known: text of the request, statements and values; what it names is no news.
sub hide_names_p ($database, $info, $known, $visible) {
    my $text = join "\n", grep { defined } @{$info}{qw(error detail hint)};
    return _names_hidden_p($database, $text, $known, $visible)->then(sub ($names) {
        if ($names->($info->{'error'})) {
            hide_message($info);
            return $info;
        }
        if (defined $info->{'detail'}) {
            my @lines = split m/\n/x, $info->{'detail'};
            my @kept  = grep { !$names->($_) } @lines;
            $info->{'hidden'}{'detail'} = @lines - @kept if @kept < @lines;
            $info->{'detail'} = @kept ? join("\n", @kept) : undef;
        }
        $info->{'hint'} = undef if defined $info->{'hint'} && $names->($info->{'hint'});
        return $info;
    });
}

sub hide_message ($info) {
    delete @{$info}{qw(detail hint)};
    $info->{'hidden'}{'error'} = 1;
    $info->{'error'} = 'An object that is not visible to you prevents this';
    return;
}

# Promise of a list with a true value for each notice that names a hidden
# object (VERBOSE names the table, its indexes or its TOAST table, #41)
sub hidden_notices_p ($database, $notices, $known, $visible) {
    return _names_hidden_p($database, join("\n", @{$notices}), $known, $visible)->then(sub ($names) {
        return [map { $names->($_) } @{$notices}];
    });
}

# Promise of a function that tells whether a part of $text names an object the
# user may not see
sub _names_hidden_p ($database, $text, $known, $visible) {
    return query_checked_p($database, $SQL_NAMED, $text, _words($text))->then(sub ($results) {
        return _name_finder([grep { !$visible->(_place_of($_)) } @{$results->hashes->to_array}], $known);
    });
}

sub _place_of ($row) {
    return {'dbname' => $row->{'dbname'}} if defined $row->{'dbname'};
    return {'schema' => $row->{'schema'}, defined $row->{'object'} ? ('object' => $row->{'object'}) : ()};
}

sub _words ($text) {
    my %words = map { $_ => 1 } $text =~ m/[\w\$]+/gx;
    return [keys %words];
}

# Function that tells whether a text names one of the objects. There can be
# thousands of both (notices of a whole database): plain names are looked up
# by word, the others searched for one by one only if the text has any of them.
sub _name_finder ($rows, $known) {
    my %is_known = map { $_ => 1 } @{_words($known)};
    my (%plain, @other, @literals);
    for my $row (@{$rows}) {
        for my $part (grep { length } split m/\n/x, $row->{'name'}) {
            if ($part =~ m/\A[A-Za-z0-9_\$]+\z/x) {
                push @{$plain{$part}}, {'row' => $row, 'known' => $is_known{$part}};
                next;
            }
            my $quoted  = $part =~ s/"/""/grx;
            my $pattern = join q{|}, map { _whole_word($_) } $part, $quoted;
            push @literals, map { quotemeta } $part, $quoted;
            push @other, {'row' => $row, 'known' => scalar($known =~ m/$pattern/x), 'pattern' => qr/$pattern/x};
        }
    }
    my $any_other = join q{|}, @literals;
    $any_other = qr/$any_other/x;
    return sub ($text) {
        for my $word (grep { $plain{$_} } @{_words($text)}) {
            my $pattern = _whole_word($word);
            while ($text =~ m/$pattern/gx) {
                my ($start, $end) = ($-[0], $+[0]);
                return 1 if grep { _is_named($text, $start, $end, $_, $known) } @{$plain{$word}};
            }
        }
        return 0 if !@other || $text !~ $any_other;
        for my $entry (@other) {
            while ($text =~ m/$entry->{'pattern'}/gx) {
                return 1 if _is_named($text, $-[0], $+[0], $entry, $known);
            }
        }
        return 0;
    };
}

# Whether the name found at $start .. $end means the object. Behind another
# qualifier (schema or table) it is something else. What $known has the same
# way does not count.
sub _is_named ($text, $start, $end, $entry, $known) {
    my ($qualifier) = substr($text, 0, $start) =~ m/("(?:[^"]|"")+"|[\w\$]+)[.]"?\z/x;
    return !$entry->{'known'} if !defined $qualifier;
    my $schema = $qualifier =~ s/\A"|"\z//grx =~ s/""/"/grx;
    return 0 if !defined $entry->{'row'}{'qualifier'} || $schema ne $entry->{'row'}{'qualifier'};
    my $from = rindex $text, $qualifier, $start - length($qualifier) - 1;
    return index($known, substr $text, $from, $end - $from) < 0;
}

sub _whole_word ($name) {
    my $start = $name =~ m/\A[\w\$]/x ? '(?<![\w$])' : q{};
    my $end   = $name =~ m/[\w\$]\z/x ? '(?![\w$])'  : q{};
    return $start . quotemeta($name) . $end;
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

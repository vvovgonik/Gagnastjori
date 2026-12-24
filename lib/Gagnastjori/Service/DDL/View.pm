package Gagnastjori::Service::DDL::View;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util
    qw(check_name check_optional_name check_comment check_bool check_choice check_query qualified literal invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);

# Views: CREATE [OR REPLACE] VIEW, ALTER VIEW, DROP VIEW, COMMENT ON VIEW.
# Target: { "schema": "...", "name": "..." }
#
# The definition is a query written by the user (one SELECT/WITH/VALUES/TABLE
# statement, see check_query). View options: security_barrier,
# security_invoker (PostgreSQL 15+), check_option (local/cascaded).

my @CHECK_OPTIONS = qw(local cascaded);

my $SQL_RELATION = <<~'SQL';
  SELECT c.oid, c.relkind, c.reloptions,
         pg_catalog.pg_get_userbyid(c.relowner) AS owner,
         pg_catalog.obj_description(c.oid, 'pg_class') AS comment
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = $1 AND c.relname = $2
  SQL

my $SQL_DETAILS = <<~'SQL';
  SELECT pg_catalog.pg_get_viewdef($1::oid, true) AS definition,
         ARRAY(SELECT DISTINCT v.oid::pg_catalog.regclass::text
                 FROM pg_catalog.pg_depend d
                 JOIN pg_catalog.pg_rewrite r ON r.oid = d.objid
                 JOIN pg_catalog.pg_class v ON v.oid = r.ev_class
                WHERE d.classid = 'pg_catalog.pg_rewrite'::pg_catalog.regclass
                  AND d.refclassid = 'pg_catalog.pg_class'::pg_catalog.regclass
                  AND d.refobjid = $1::oid AND v.oid <> $1::oid
                ORDER BY 1) AS dependent_views
  SQL

# Functions that run SQL given as text or read a table named by it, by their C
# symbol: name, schema and other attributes can be changed with ddl.alter.
# PostgreSQL records no dependency on what they read, and none on built-in
# functions at all, so they are looked up in the stored query (ev_action).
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

# Relations the query of a view or materialized view reads directly (the
# dependencies of its _RETURN rule on pg_class: tables, views, materialized
# views, sequences, ... except the view itself) and the functions it calls
# (on pg_proc, without those of pg_catalog and information_schema); as 'code'
# the functions it calls whose C symbol is in $3. No row: no such view.
my $SQL_SOURCES = <<~'SQL';
  SELECT COALESCE(
           (SELECT jsonb_agg(jsonb_build_object('schema', s.schema, 'name', s.name, 'kind', s.kind)
                             ORDER BY s.kind DESC, s.schema, s.name)
              FROM (SELECT DISTINCT n.nspname AS schema, c.relname AS name, 'relation' AS kind
                      FROM pg_catalog.pg_rewrite r
                      JOIN pg_catalog.pg_depend d
                        ON d.classid = 'pg_catalog.pg_rewrite'::pg_catalog.regclass AND d.objid = r.oid
                      JOIN pg_catalog.pg_class c ON c.oid = d.refobjid
                      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                     WHERE r.ev_class = v.oid
                       AND d.refclassid = 'pg_catalog.pg_class'::pg_catalog.regclass
                       AND d.refobjid <> v.oid
                    UNION
                    SELECT DISTINCT n.nspname, p.proname, 'function'
                      FROM pg_catalog.pg_rewrite r
                      JOIN pg_catalog.pg_depend d
                        ON d.classid = 'pg_catalog.pg_rewrite'::pg_catalog.regclass AND d.objid = r.oid
                      JOIN pg_catalog.pg_proc p ON p.oid = d.refobjid
                      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                     WHERE r.ev_class = v.oid
                       AND d.refclassid = 'pg_catalog.pg_proc'::pg_catalog.regclass
                       AND n.nspname NOT IN ('pg_catalog', 'information_schema')
                    UNION
                    SELECT DISTINCT n.nspname, p.proname, 'code'
                      FROM pg_catalog.pg_rewrite r
                     CROSS JOIN LATERAL pg_catalog.regexp_matches(r.ev_action::text, ':(?:funcid|opfuncid) ([0-9]+)', 'g') AS f(ids)
                      JOIN pg_catalog.pg_proc p ON p.oid = f.ids[1]::pg_catalog.oid
                      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                      JOIN pg_catalog.pg_language l ON l.oid = p.prolang
                     WHERE r.ev_class = v.oid AND l.lanname IN ('internal', 'c') AND p.prosrc = ANY ($3)) s),
           '[]'::jsonb) AS sources
    FROM pg_catalog.pg_class v
    JOIN pg_catalog.pg_namespace vn ON vn.oid = v.relnamespace
   WHERE vn.nspname = $1 AND v.relname = $2 AND v.relkind IN ('v', 'm')
  SQL

my $SQL_OPTIONS = <<~'SQL';
  SELECT ARRAY(SELECT nspname FROM pg_catalog.pg_namespace
                WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
                  AND pg_catalog.has_schema_privilege(oid, 'CREATE')
                ORDER BY 1) AS schemas,
         ARRAY(SELECT spcname FROM pg_catalog.pg_tablespace ORDER BY 1) AS tablespaces,
         pg_catalog.current_setting('server_version_num')::int AS server_version_num
  SQL

sub transactional ($class, $request = undef) { return 1; }

sub label ($class, $target) {
    return join q{.}, grep { defined } @{$target}{qw(schema name)};
}

# A changed definition is written with CREATE OR REPLACE VIEW, which resets
# options not given: remember the current ones.
sub validate_p ($class, $database, $action, $input, $target = undef) {
    delete $input->{'_current_options'}; # never trust a client value
    return Mojo::Promise->resolve if $action ne 'alter' || !exists $input->{'definition'};
    my ($schema, $name) = _target($target);
    return query_checked_p($database, $SQL_RELATION, $schema, $name)->then(sub ($results) {
        my $row = $results->hash or Gagnastjori::Exception->throw(404, 'View not found');
        $input->{'_current_options'} = parse_options($row->{'reloptions'});
    });
}

# { schema, name, definition, owner?, comment?, security_barrier?, security_invoker?, check_option? }
sub create ($class, $dbh, $values) {
    my $view  = qualified($dbh, check_name('schema', $values->{'schema'}), check_name('name', $values->{'name'}));
    my $query = check_query('definition', $values->{'definition'});
    my $with  = _with(_options($values));
    my @sql   = ("CREATE VIEW $view$with AS\n$query");
    if (defined(my $owner = check_optional_name('owner', $values->{'owner'}))) {
        push @sql, "ALTER VIEW $view OWNER TO " . $dbh->quote_identifier($owner);
    }
    my $comment = check_comment('comment', $values->{'comment'});
    push @sql, "COMMENT ON VIEW $view IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { definition?, security_barrier?, security_invoker?, check_option?,
#            owner?, comment?, name?, schema? }
sub alter ($class, $dbh, $target, $changes) {
    my ($schema, $name) = _target($target);
    my $view    = qualified($dbh, $schema, $name);
    my %changed = _options($changes);
    my @sql;
    if (exists $changes->{'definition'}) {
        my $query   = check_query('definition', $changes->{'definition'});
        my %options = (%{$changes->{'_current_options'} // {}}, %changed);
        push @sql, "CREATE OR REPLACE VIEW $view" . _with(%options) . " AS\n$query";
    } elsif (%changed) {
        my @assignments = map  { "$_ = $changed{$_}" } grep { defined $changed{$_} } sort keys %changed;
        my @reset       = grep { !defined $changed{$_} } sort keys %changed;
        push @sql, "ALTER VIEW $view SET (" . join(', ', @assignments) . ')' if @assignments;
        push @sql, "ALTER VIEW $view RESET (" . join(', ', @reset) . ')'     if @reset;
    }
    if (exists $changes->{'owner'}) {
        push @sql, "ALTER VIEW $view OWNER TO " . $dbh->quote_identifier(check_name('owner', $changes->{'owner'}));
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON VIEW $view IS " . literal($dbh, $comment);
    }
    push @sql, _rename_and_move($dbh, 'VIEW', $schema, $name, $changes);
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

sub drop ($class, $dbh, $target, $options) {
    my ($schema, $name) = _target($target);
    return ('DROP VIEW ' . qualified($dbh, $schema, $name) . ($options->{'cascade'} ? ' CASCADE' : ''));
}

# Views whose query a request writes, as {schema, name} where they are once
# the statements ran (a rename or move in the same change included).
# Controller::DDL checks the relations they read (view_sources_p) before
# the transaction commits: a view must not show what the user may not see.
# $object: values (create) or target (alter); $changes: changes (alter)
sub defined_views ($class, $action, $object, $changes = undef) {
    return                                               if ref $object ne 'HASH';
    return {map { $_ => $object->{$_} } qw(schema name)} if $action eq 'create';
    return if $action ne 'alter' || ref $changes ne 'HASH' || !exists $changes->{'definition'};
    return {map { $_ => exists $changes->{$_} ? $changes->{$_} : $object->{$_} } qw(schema name)};
}

# Relations the query of a view or materialized view reads directly and
# functions it calls: promise of [{schema, name, kind => 'relation',
# 'function' or 'code' (runs SQL given as text)}, ...]; rejects if there is no
# such view (the check must not pass because it looked at the wrong place)
sub view_sources_p ($class, $database, $view) {
    my ($schema, $name) = @{$view}{qw(schema name)};
    return query_checked_p($database, $SQL_SOURCES, $schema, $name, \@RUNS_TEXT)->then(sub ($results) {
        my $row = $results->expand->hash or
            Gagnastjori::Exception->throw(
            500, 'View definition could not be checked',
            'detail' => qq{"$schema"."$name" was not found after the change},
            );
        return $row->{'sources'};
    });
}

sub properties_p ($class, $database, $target) {
    return $class->relation_properties_p($database, $target, 'v');
}

sub options_p ($class, $database, $query = {}) {
    return query_checked_p($database, $SQL_OPTIONS)->then(sub ($results) {
        my $row = $results->hash;
        $row->{'server_version_num'} += 0;
        $row->{'check_options'} = [@CHECK_OPTIONS];
        return $row;
    });
}

# Shared with materialized views: owner, comment, options, definition and
# the views depending on it; 404 unless the relation has the given kind.
sub relation_properties_p ($class, $database, $target, $relkind, $extra_sql = undef) {
    my ($schema, $name) = _target($target);
    my %properties;
    return query_checked_p($database, $SQL_RELATION, $schema, $name)->then(sub ($results) {
        my $row = $results->hash;
        Gagnastjori::Exception->throw(404, 'View not found', 'detail' => qq{"$schema"."$name" does not exist})
            if !$row || $row->{'relkind'} ne $relkind;
        %properties = (
            'schema'  => $schema,
            'name'    => $name,
            'owner'   => $row->{'owner'},
            'comment' => $row->{'comment'},
            'oid'     => $row->{'oid'},
            %{_option_json(parse_options($row->{'reloptions'}))},
        );
        return query_checked_p($database, $SQL_DETAILS, $row->{'oid'});
    })->then(sub ($results) {
        my $row = $results->hash;
        $properties{'definition'}      = $row->{'definition'} =~ s/;\s*\z//xr;
        $properties{'dependent_views'} = $row->{'dependent_views'};
        return $extra_sql ? query_checked_p($database, $extra_sql, delete $properties{'oid'}) : undef;
    })->then(
        sub ($results = undef) {
            delete $properties{'oid'};
            %properties = (%properties, %{$results->hash}) if $results;
            return \%properties;
        },
    );
}

# reloptions ["security_barrier=true", "check_option=local"] → {name => value}
sub parse_options ($reloptions) {
    my %options;
    for my $option (@{$reloptions // []}) {
        my ($key, $value) = split m/=/x, $option, 2;
        $options{$key} = $value if $key =~ m/\A(?:security_barrier|security_invoker|check_option)\z/x;
    }
    return \%options;
}

sub _option_json ($options) {
    return {
        'security_barrier' => ($options->{'security_barrier'} // '') eq 'true' ? \1 : \0,
        'security_invoker' => ($options->{'security_invoker'} // '') eq 'true' ? \1 : \0,
        'check_option'     => $options->{'check_option'},
    };
}

# Options given in a request; undef means "reset to the default"
sub _options ($input) {
    my %options;
    for my $flag (qw(security_barrier security_invoker)) {
        next if !exists $input->{$flag};
        $options{$flag} = check_bool($flag, $input->{$flag} // 0) ? 'true' : undef;
    }
    if (exists $input->{'check_option'}) {
        my $value = $input->{'check_option'};
        $options{'check_option'} = defined $value && $value ne '' ? check_choice('check_option', $value, @CHECK_OPTIONS) : undef;
    }
    return %options;
}

sub _with (%options) {
    my @assignments = map { "$_ = $options{$_}" } grep { defined $options{$_} } sort keys %options;
    return @assignments ? ' WITH (' . join(', ', @assignments) . ')' : '';
}

# ALTER [MATERIALIZED] VIEW ... RENAME TO, then SET SCHEMA
sub _rename_and_move ($dbh, $what, $schema, $name, $changes) {
    my @sql;
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        if ($new_name ne $name) {
            push @sql, "ALTER $what " . qualified($dbh, $schema, $name) . ' RENAME TO ' . $dbh->quote_identifier($new_name);
            $name = $new_name;
        }
    }
    if (exists $changes->{'schema'}) {
        my $new_schema = check_name('schema', $changes->{'schema'});
        push @sql, "ALTER $what " . qualified($dbh, $schema, $name) . ' SET SCHEMA ' . $dbh->quote_identifier($new_schema)
            if $new_schema ne $schema;
    }
    return @sql;
}

sub rename_and_move ($class, @args) { return _rename_and_move(@args); }

sub _target ($target) {
    invalid('target', 'must be an object') if ref $target ne 'HASH';
    return (check_name('schema', $target->{'schema'}), check_name('name', $target->{'name'}));
}

sub target ($class, $target) { return _target($target); }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::View - Create, replace, change and drop views

=cut

package Gagnastjori::Service::DDL::MaterializedView;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util qw(check_name check_optional_name check_comment check_bool check_query qualified literal invalid);
use Gagnastjori::Service::DDL::View;
use Gagnastjori::Service::PgResults qw(query_checked_p);

# Materialized views: CREATE / ALTER / REFRESH / DROP MATERIALIZED VIEW and
# COMMENT ON MATERIALIZED VIEW. Target: { "schema": "...", "name": "..." }
#
# PostgreSQL cannot change the query of a materialized view: a new
# definition drops and recreates it in one transaction, keeping owner,
# comment, tablespace and indexes (privileges are not kept; dependent views
# make the DROP fail).
#
# A materialized view is always created WITH NO DATA and filled with REFRESH:
# its query must not run before Controller::DDL has checked what it reads, as
# an error message can already show values (#21).

my $VIEW = 'Gagnastjori::Service::DDL::View';

my $SQL_EXTRA = <<~'SQL';
  SELECT c.relispopulated AS populated,
         t.spcname AS tablespace,
         pg_catalog.pg_total_relation_size(c.oid) AS total_bytes,
         EXISTS (SELECT 1 FROM pg_catalog.pg_index i
                  WHERE i.indrelid = c.oid AND i.indisunique AND i.indpred IS NULL AND i.indexprs IS NULL) AS has_unique_index
    FROM pg_catalog.pg_class c
    LEFT JOIN pg_catalog.pg_tablespace t ON t.oid = c.reltablespace
   WHERE c.oid = $1
  SQL

my $SQL_KEEP = <<~'SQL';
  SELECT pg_catalog.pg_get_userbyid(c.relowner) AS owner,
         pg_catalog.obj_description(c.oid, 'pg_class') AS comment,
         t.spcname AS tablespace,
         c.relispopulated AS populated,
         ARRAY(SELECT pg_catalog.pg_get_indexdef(i.indexrelid) FROM pg_catalog.pg_index i
                WHERE i.indrelid = c.oid ORDER BY i.indexrelid) AS indexes,
         ARRAY(SELECT pg_catalog.obj_description(i.indexrelid, 'pg_class') FROM pg_catalog.pg_index i
                WHERE i.indrelid = c.oid ORDER BY i.indexrelid) AS index_comments,
         ARRAY(SELECT x.relname FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class x ON x.oid = i.indexrelid
                WHERE i.indrelid = c.oid ORDER BY i.indexrelid) AS index_names
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_catalog.pg_tablespace t ON t.oid = c.reltablespace
   WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind = 'm'
  SQL

sub transactional ($class, $request = undef) {
    my ($action, $json) = @{$request // {}}{qw(action request)};
    return !(($action // '') eq 'refresh' && (($json // {})->{'options'} // {})->{'concurrently'});
}

sub label ($class, $target) {
    return join q{.}, grep { defined } @{$target}{qw(schema name)};
}

sub actions ($class) { return ('refresh'); }

# A new definition recreates the view: remember what has to be restored
sub validate_p ($class, $database, $action, $input, $target = undef) {
    delete $input->{'_keep'}; # never trust a client value
    return Mojo::Promise->resolve if $action ne 'alter' || !exists $input->{'definition'};
    my ($schema, $name) = $VIEW->target($target);
    return query_checked_p($database, $SQL_KEEP, $schema, $name)->then(sub ($results) {
        $input->{'_keep'} = $results->hash or Gagnastjori::Exception->throw(404, 'Materialized view not found');
    });
}

# { schema, name, definition, owner?, comment?, tablespace?, with_data? (default true) }
sub create ($class, $dbh, $values) {
    my $view  = qualified($dbh, check_name('schema', $values->{'schema'}), check_name('name', $values->{'name'}));
    my $query = check_query('definition', $values->{'definition'});
    my $sql   = "CREATE MATERIALIZED VIEW $view";
    if (defined(my $tablespace = check_optional_name('tablespace', $values->{'tablespace'}))) {
        $sql .= ' TABLESPACE ' . $dbh->quote_identifier($tablespace);
    }
    my @sql = ("$sql AS\n$query\nWITH NO DATA");

    # Before the owner changes: the query runs with the rights of the owner
    push @sql, "REFRESH MATERIALIZED VIEW $view" if !defined $values->{'with_data'} || check_bool('with_data', $values->{'with_data'});
    if (defined(my $owner = check_optional_name('owner', $values->{'owner'}))) {
        push @sql, "ALTER MATERIALIZED VIEW $view OWNER TO " . $dbh->quote_identifier($owner);
    }
    my $comment = check_comment('comment', $values->{'comment'});
    push @sql, "COMMENT ON MATERIALIZED VIEW $view IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { definition?, owner?, comment?, tablespace?, name?, schema? }
sub alter ($class, $dbh, $target, $changes) {
    my ($schema, $name) = $VIEW->target($target);
    my $view = qualified($dbh, $schema, $name);
    my @sql;
    if (exists $changes->{'definition'}) {
        my $keep   = $changes->{'_keep'} // invalid('definition', 'could not read the current view');
        my %values = (
            'schema'     => $schema,
            'name'       => $name,
            'definition' => $changes->{'definition'},
            'owner'      => exists $changes->{'owner'}      ? $changes->{'owner'}      : $keep->{'owner'},
            'comment'    => exists $changes->{'comment'}    ? $changes->{'comment'}    : $keep->{'comment'},
            'tablespace' => exists $changes->{'tablespace'} ? $changes->{'tablespace'} : $keep->{'tablespace'},
            'with_data'  => $keep->{'populated'}            ? 1                        : 0,
        );
        push @sql, "DROP MATERIALIZED VIEW $view", $class->create($dbh, \%values);

        # Indexes as they were (definitions from pg_get_indexdef), with their comments
        my @indexes = @{$keep->{'indexes'} // []};
        for my $index (0 .. $#indexes) {
            push @sql, $indexes[$index];
            my $comment = $keep->{'index_comments'}[$index];
            push @sql, 'COMMENT ON INDEX ' . qualified($dbh, $schema, $keep->{'index_names'}[$index]) . ' IS ' . $dbh->quote($comment)
                if defined $comment;
        }
    } else {
        if (exists $changes->{'tablespace'}) {
            push @sql, "ALTER MATERIALIZED VIEW $view SET TABLESPACE " .
                $dbh->quote_identifier(check_name('tablespace', $changes->{'tablespace'}));
        }
        if (exists $changes->{'owner'}) {
            push @sql, "ALTER MATERIALIZED VIEW $view OWNER TO " . $dbh->quote_identifier(check_name('owner', $changes->{'owner'}));
        }
        if (exists $changes->{'comment'}) {
            my $comment = check_comment('comment', $changes->{'comment'});
            $comment = undef if defined $comment && $comment eq '';
            push @sql, "COMMENT ON MATERIALIZED VIEW $view IS " . literal($dbh, $comment);
        }
    }
    push @sql, $VIEW->rename_and_move($dbh, 'MATERIALIZED VIEW', $schema, $name, $changes);
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

# The query is checked like that of a view (Gagnastjori::Service::DDL::View);
# a new definition recreates the view where it is
sub defined_views ($class, @args) { return $VIEW->defined_views(@args); }

sub defines_view ($class, $sql) { return $VIEW->defines_view($sql); }

sub view_sources_p ($class, @args) { return $VIEW->view_sources_p(@args); }

sub drop ($class, $dbh, $target, $options) {
    my ($schema, $name) = $VIEW->target($target);
    return ('DROP MATERIALIZED VIEW ' . qualified($dbh, $schema, $name) . ($options->{'cascade'} ? ' CASCADE' : ''));
}

# refresh { concurrently?, with_data? (default true) }
sub action ($class, $dbh, $action, $target, $options) {
    my ($schema, $name) = $VIEW->target($target);
    invalid('action', 'must be refresh') if $action ne 'refresh';
    my $concurrently = defined $options->{'concurrently'} && check_bool('concurrently', $options->{'concurrently'});
    my $no_data      = defined $options->{'with_data'}    && !check_bool('with_data',   $options->{'with_data'});
    invalid('concurrently', 'cannot be combined with WITH NO DATA') if $concurrently && $no_data;
    return ('REFRESH MATERIALIZED VIEW ' .
            ($concurrently ? 'CONCURRENTLY ' : '') .
            qualified($dbh, $schema, $name) .
            ($no_data ? ' WITH NO DATA' : ''));
}

sub properties_p ($class, $database, $target, $visible) {
    return $VIEW->relation_properties_p($database, $target, $visible, 'm', $SQL_EXTRA)->then(sub ($properties) {
        delete @{$properties}{qw(security_barrier security_invoker check_option)};
        $properties->{$_} = $properties->{$_} ? \1 : \0 for qw(populated has_unique_index);
        $properties->{'total_bytes'} += 0;
        return $properties;
    });
}

sub options_p ($class, $database, $query, $visible) {
    return $VIEW->options_p($database, $query, $visible);
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::MaterializedView - Create, change, refresh and drop materialized views

=cut

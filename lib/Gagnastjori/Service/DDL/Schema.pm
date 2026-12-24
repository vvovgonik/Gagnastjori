package Gagnastjori::Service::DDL::Schema;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util qw(check_name check_optional_name check_comment literal invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);

# Schemas: CREATE / ALTER / DROP SCHEMA and COMMENT ON SCHEMA.
# Target: { "name": "..." }

my $SQL_PROPERTIES = <<~'SQL';
  SELECT n.nspname AS name,
         pg_catalog.pg_get_userbyid(n.nspowner) AS owner,
         pg_catalog.obj_description(n.oid, 'pg_namespace') AS comment,
         (SELECT count(*) FROM pg_catalog.pg_class c
           WHERE c.relnamespace = n.oid AND c.relkind IN ('r', 'p') AND NOT c.relispartition) AS tables,
         (SELECT count(*) FROM pg_catalog.pg_class c WHERE c.relnamespace = n.oid AND c.relkind = 'v') AS views,
         (SELECT count(*) FROM pg_catalog.pg_class c WHERE c.relnamespace = n.oid AND c.relkind = 'm') AS materialized_views,
         (SELECT count(*) FROM pg_catalog.pg_class c WHERE c.relnamespace = n.oid AND c.relkind = 'S') AS sequences,
         (SELECT count(*) FROM pg_catalog.pg_proc p WHERE p.pronamespace = n.oid) AS functions,
         (SELECT count(*) FROM pg_catalog.pg_type t
           WHERE t.typnamespace = n.oid AND t.typtype IN ('c', 'd', 'e', 'r', 'm')
             AND (t.typrelid = 0 OR (SELECT c.relkind FROM pg_catalog.pg_class c WHERE c.oid = t.typrelid) = 'c')
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_type e WHERE e.typarray = t.oid)) AS types
    FROM pg_catalog.pg_namespace n
   WHERE n.nspname = $1
  SQL

sub transactional ($class, $request = undef) { return 1; }

sub label ($class, $target) { return $target->{'name'} // ''; }

# Schemas of the system (and the reserved pg_ prefix) are never changed
sub is_system ($class, $name) {
    return $name =~ m/\A(?:pg_|information_schema\z)/x;
}

# { name, owner?, comment? }
sub create ($class, $dbh, $values) {
    my $name    = check_name('name', $values->{'name'});
    my $owner   = check_optional_name('owner', $values->{'owner'});
    my $comment = check_comment('comment', $values->{'comment'});
    invalid('name', 'the prefix pg_ is reserved for system schemas') if $class->is_system($name);

    my $quoted = $dbh->quote_identifier($name);
    my @sql    = ("CREATE SCHEMA $quoted" . (defined $owner ? ' AUTHORIZATION ' . $dbh->quote_identifier($owner) : ''));
    push @sql, "COMMENT ON SCHEMA $quoted IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { name?, owner?, comment? } - comment null or "" removes it
sub alter ($class, $dbh, $target, $changes) {
    my $name   = $class->_existing($target);
    my $quoted = $dbh->quote_identifier($name);
    my @sql;

    if (exists $changes->{'owner'}) {
        my $owner = check_name('owner', $changes->{'owner'});
        push @sql, "ALTER SCHEMA $quoted OWNER TO " . $dbh->quote_identifier($owner);
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON SCHEMA $quoted IS " . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        invalid('name', 'the prefix pg_ is reserved for system schemas') if $class->is_system($new_name);
        push @sql, "ALTER SCHEMA $quoted RENAME TO " . $dbh->quote_identifier($new_name) if $new_name ne $name;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

# options: { cascade: bool }
sub drop ($class, $dbh, $target, $options) {
    my $name = $class->_existing($target);
    return ('DROP SCHEMA ' . $dbh->quote_identifier($name) . ($options->{'cascade'} ? ' CASCADE' : ''));
}

sub properties_p ($class, $database, $target, $visible) {
    my $name = check_name('name', $target->{'name'});
    return query_checked_p($database, $SQL_PROPERTIES, $name)->then(sub ($results) {
        my $row = $results->hash or
            Gagnastjori::Exception->throw(404, 'Schema not found', 'detail' => qq{"$name" does not exist});
        my %objects = map { $_ => $row->{$_} + 0 } qw(tables views materialized_views sequences functions types);
        return {
            'name'      => $row->{'name'},
            'owner'     => $row->{'owner'},
            'comment'   => $row->{'comment'},
            'is_system' => $class->is_system($row->{'name'}) ? \1 : \0,
            'objects'   => \%objects,
        };
    });
}

sub _existing ($class, $target) {
    my $name = check_name('name', ref $target eq 'HASH' ? $target->{'name'} : undef);
    Gagnastjori::Exception->throw(422, 'System schemas cannot be changed', 'detail' => $name) if $class->is_system($name);
    return $name;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Schema - Create, change and drop schemas

=cut

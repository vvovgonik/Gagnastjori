package Gagnastjori::Service::DDL::Extension;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util    qw(check_name check_optional_name check_comment check_bool literal invalid);
use Gagnastjori::Service::DDL::Visible qw(visible_schemas keep_visible dependents_p);
use Gagnastjori::Service::PgResults    qw(query_checked_p);

# Extensions: CREATE EXTENSION, ALTER EXTENSION ... UPDATE / SET SCHEMA,
# COMMENT ON EXTENSION, DROP EXTENSION. Target: { "name": "..." }
#
# Extensions cannot be renamed and have no owner of their own. Whether the
# user may install one depends on the package: untrusted ones need a
# superuser, trusted ones the CREATE privilege on the database (options_p
# tells the dialog, PostgreSQL decides).

my $MAX_LIST = 50;

my $SQL_SCHEMA = <<~'SQL';
  SELECT n.nspname AS schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
   WHERE e.extname = $1
  SQL

my $SQL_PROPERTIES = <<~'SQL';
  SELECT e.oid,
         e.extname AS name,
         e.extversion AS version,
         n.nspname AS schema,
         e.extrelocatable AS relocatable,
         pg_catalog.obj_description(e.oid, 'pg_extension') AS comment,
         a.default_version,
         a.comment AS description,
         ARRAY(SELECT p.target FROM pg_catalog.pg_extension_update_paths(e.extname) p
                WHERE p.source = e.extversion AND p.path IS NOT NULL
                ORDER BY p.target) AS update_versions,
         ARRAY(SELECT r.extname FROM pg_catalog.pg_depend d
                 JOIN pg_catalog.pg_extension r ON r.oid = d.refobjid
                WHERE d.classid = 'pg_catalog.pg_extension'::pg_catalog.regclass AND d.objid = e.oid
                  AND d.refclassid = 'pg_catalog.pg_extension'::pg_catalog.regclass
                ORDER BY 1) AS requires,
         ARRAY(SELECT r.extname FROM pg_catalog.pg_depend d
                 JOIN pg_catalog.pg_extension r ON r.oid = d.objid
                WHERE d.classid = 'pg_catalog.pg_extension'::pg_catalog.regclass
                  AND d.refclassid = 'pg_catalog.pg_extension'::pg_catalog.regclass AND d.refobjid = e.oid
                ORDER BY 1) AS required_by,
         (SELECT count(*) FROM pg_catalog.pg_depend d
           WHERE d.refclassid = 'pg_catalog.pg_extension'::pg_catalog.regclass AND d.refobjid = e.oid
             AND d.deptype = 'e') AS members
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    LEFT JOIN pg_catalog.pg_available_extensions a ON a.name = e.extname
   WHERE e.extname = $1
  SQL

# Objects outside the extension that depend on its members (e.g. a column
# of an extension type): DROP without CASCADE fails because of them. Not
# counted: extension members and objects that belong to one (auto or
# internal dependency, such as the support functions of an operator class
# or the constraints of an extension's domain) - dependent extensions are
# listed in required_by.
my $SQL_DEPENDENTS = <<~'SQL';
  WITH member AS (
    SELECT classid, objid FROM pg_catalog.pg_depend
     WHERE refclassid = 'pg_catalog.pg_extension'::pg_catalog.regclass AND refobjid = $1 AND deptype = 'e'
  )
  SELECT d.classid, d.objid, d.objsubid
    FROM member m
    JOIN pg_catalog.pg_depend d ON d.refclassid = m.classid AND d.refobjid = m.objid AND d.deptype = 'n'
   WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend x
                      WHERE x.classid = d.classid AND x.objid = d.objid AND x.deptype = 'e')
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend y
                       JOIN pg_catalog.pg_depend o ON o.classid = y.refclassid AND o.objid = y.refobjid AND o.deptype = 'e'
                      WHERE y.classid = d.classid AND y.objid = d.objid AND y.deptype IN ('a', 'i'))
  SQL

my $SQL_OPTIONS = <<~'SQL';
  SELECT ARRAY(SELECT nspname FROM pg_catalog.pg_namespace
                WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
                ORDER BY 1) AS schemas,
         (SELECT rolsuper FROM pg_catalog.pg_roles WHERE rolname = current_user) AS is_superuser,
         pg_catalog.has_database_privilege(pg_catalog.current_database(), 'CREATE') AS can_create
  SQL

my $SQL_AVAILABLE = <<~'SQL';
  SELECT a.name, a.default_version, a.installed_version, a.comment,
         v.trusted, v.superuser, v.relocatable, v.schema, v.requires,
         ARRAY(SELECT x.version FROM pg_catalog.pg_available_extension_versions x
                WHERE x.name = a.name ORDER BY x.version) AS versions
    FROM pg_catalog.pg_available_extensions a
    LEFT JOIN pg_catalog.pg_available_extension_versions v ON v.name = a.name AND v.version = a.default_version
   ORDER BY a.name
  SQL

sub transactional ($class, $request = undef) { return 1; }

sub label ($class, $target) { return $target->{'name'} // ''; }

# { name, schema?, version?, cascade?, comment? }
sub create ($class, $dbh, $values) {
    my $name = $dbh->quote_identifier(check_name('name', $values->{'name'}));
    my $sql  = "CREATE EXTENSION $name";
    if (defined(my $schema = check_optional_name('schema', $values->{'schema'}))) {
        $sql .= ' SCHEMA ' . $dbh->quote_identifier($schema);
    }
    if (defined $values->{'version'} && $values->{'version'} ne '') {
        $sql .= ' VERSION ' . $dbh->quote(_version($values->{'version'}));
    }
    $sql .= ' CASCADE' if defined $values->{'cascade'} && check_bool('cascade', $values->{'cascade'});
    my @sql     = ($sql);
    my $comment = check_comment('comment', $values->{'comment'});
    push @sql, "COMMENT ON EXTENSION $name IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { version? (null: the default version), schema?, comment? }
sub alter ($class, $dbh, $target, $changes) {
    my $name = $dbh->quote_identifier(_target($target));
    my @sql;
    if (exists $changes->{'version'}) {
        my $version = $changes->{'version'};
        push @sql, "ALTER EXTENSION $name UPDATE" . (defined $version && $version ne '' ? ' TO ' . $dbh->quote(_version($version)) : '');
    }
    if (exists $changes->{'schema'}) {
        push @sql, "ALTER EXTENSION $name SET SCHEMA " . $dbh->quote_identifier(check_name('schema', $changes->{'schema'}));
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON EXTENSION $name IS " . literal($dbh, $comment);
    }
    invalid('name', 'extensions cannot be renamed')         if exists $changes->{'name'} && ($changes->{'name'} // '') ne $target->{'name'};
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

sub drop ($class, $dbh, $target, $options) {
    return ('DROP EXTENSION ' . $dbh->quote_identifier(_target($target)) . ($options->{'cascade'} ? ' CASCADE' : ''));
}

# Promise of the present schema of an extension that the request moves to
# another one, otherwise undef (also if it is missing: PostgreSQL reports that)
sub moved_from_p ($class, $database, $action, $target, $input) {
    return Mojo::Promise->resolve(undef) if $action ne 'alter' || !defined $input->{'schema'};
    return query_checked_p($database, $SQL_SCHEMA, _target($target))->then(sub ($results) {
        my $row = $results->hash;
        return $row ? $row->{'schema'} : undef;
    });
}

sub properties_p ($class, $database, $target, $visible) {
    my $name = _target($target);
    my $properties;
    return query_checked_p($database, $SQL_PROPERTIES, $name)->then(sub ($results) {
        $properties = $results->hash or
            Gagnastjori::Exception->throw(404, 'Extension not found', 'detail' => qq{"$name" is not installed});
        return dependents_p($database, $SQL_DEPENDENTS, delete $properties->{'oid'});
    })->then(sub ($dependents) {
        keep_visible($properties, 'dependents', $dependents, $visible, $MAX_LIST);
        $properties->{'schema'}      = undef if !$visible->({'schema' => $properties->{'schema'}});
        $properties->{'relocatable'} = $properties->{'relocatable'} ? \1 : \0;
        $properties->{'members'} += 0;
        return $properties;
    });
}

# Available extensions with what installing them needs, the schemas and
# the rights of the current user
sub options_p ($class, $database, $query, $visible) {
    my %options;
    return query_checked_p($database, $SQL_OPTIONS)->then(sub ($results) {
        my $row = $results->hash;
        %options = (
            'schemas'      => visible_schemas($row->{'schemas'}, $visible),
            'is_superuser' => $row->{'is_superuser'} ? \1 : \0,
            'can_create'   => $row->{'can_create'}   ? \1 : \0,
        );
        return query_checked_p($database, $SQL_AVAILABLE);
    })->then(sub ($results) {
        $options{'available'} = [map { _available($_) } @{$results->hashes->to_array}];
        return \%options;
    });
}

sub _available ($row) {
    return {
        %{$row},
        'trusted'     => $row->{'trusted'}     ? \1 : \0,
        'superuser'   => $row->{'superuser'}   ? \1 : \0,
        'relocatable' => $row->{'relocatable'} ? \1 : \0,
        'requires'    => $row->{'requires'} // [],
    };
}

# Version names such as 1.4, 2.0.1, 1.0-beta (written as a literal)
sub _version ($value) {
    invalid('version', 'is not a valid version name') if ref $value || $value !~ m/\A[A-Za-z0-9_.+-]{1,64}\z/x;
    return $value;
}

sub _target ($target) {
    invalid('target', 'must be an object') if ref $target ne 'HASH';
    return check_name('name', $target->{'name'});
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Extension - Install, update, move and remove extensions

=cut

package Gagnastjori::Service::DDL::Type;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Table;
use Gagnastjori::Service::DDL::Util qw(check_name check_optional_name check_comment check_bool check_choice qualified literal invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);

# User defined types: enum, composite and range types (CREATE TYPE ... AS
# ENUM / AS (...) / AS RANGE), ALTER TYPE (rename, schema, owner), COMMENT
# ON TYPE, DROP TYPE and the actions
#   add_value, rename_value                          (enum)
#   add_attribute, drop_attribute, rename_attribute  (composite)
# Gagnastjori::Service::DDL::Domain shares the common parts.
#
# Target: { "schema": "...", "name": "..." }. validate_p looks the type up
# in pg_type with bind parameters and refuses other kinds (array types, row
# types of tables, domains); attribute and range subtypes are resolved with
# to_regtype like column types.

my @KINDS     = qw(enum composite range);
my %KIND_OF   = ('e' => 'enum', 'c' => 'composite', 'r' => 'range', 'd' => 'domain');
my $MAX_LIST  = 50;
my $MAX_ITEMS = 1600;                                                                # PostgreSQL's limit for attributes

my $SQL_RESOLVE = <<~'SQL';
  SELECT t.oid, t.typtype, t.typarray
    FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    LEFT JOIN pg_catalog.pg_class c ON c.oid = t.typrelid
   WHERE n.nspname = $1 AND t.typname = $2 AND (t.typtype <> 'c' OR c.relkind = 'c')
  SQL

my $SQL_PROPERTIES = <<~'SQL';
  SELECT n.nspname AS schema,
         t.typname AS name,
         t.typtype,
         pg_catalog.pg_get_userbyid(t.typowner) AS owner,
         pg_catalog.obj_description(t.oid, 'pg_type') AS comment,
         CASE WHEN t.typarray <> 0 THEN pg_catalog.format_type(t.typarray, NULL) END AS array_type,
         (SELECT e.extname FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid
           WHERE d.classid = 'pg_catalog.pg_type'::pg_catalog.regclass AND d.objid = t.oid AND d.deptype = 'e') AS extension
    FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
   WHERE t.oid = $1
  SQL

my $SQL_ENUM = <<~'SQL';
  SELECT ARRAY(SELECT e.enumlabel::text FROM pg_catalog.pg_enum e WHERE e.enumtypid = $1 ORDER BY e.enumsortorder) AS "values"
  SQL

my $SQL_ATTRIBUTES = <<~'SQL';
  SELECT a.attname AS name,
         pg_catalog.format_type(a.atttypid, a.atttypmod) AS type,
         CASE WHEN a.attcollation <> 0 AND a.attcollation <> ty.typcollation THEN co.collname END AS collation
    FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_attribute a ON a.attrelid = t.typrelid
    JOIN pg_catalog.pg_type ty ON ty.oid = a.atttypid
    LEFT JOIN pg_catalog.pg_collation co ON co.oid = a.attcollation
   WHERE t.oid = $1 AND a.attnum > 0 AND NOT a.attisdropped
   ORDER BY a.attnum
  SQL

my $SQL_RANGE = <<~'SQL';
  SELECT pg_catalog.format_type(r.rngsubtype, NULL) AS subtype,
         pg_catalog.format_type(r.rngmultitypid, NULL) AS multirange_type,
         co.collname AS collation,
         oc.opcname AS subtype_opclass,
         NULLIF(r.rngcanonical, 0)::pg_catalog.regproc::text AS canonical,
         NULLIF(r.rngsubdiff, 0)::pg_catalog.regproc::text AS subtype_diff
    FROM pg_catalog.pg_range r
    LEFT JOIN pg_catalog.pg_collation co ON co.oid = r.rngcollation
    LEFT JOIN pg_catalog.pg_opclass oc ON oc.oid = r.rngsubopc
   WHERE r.rngtypid = $1
  SQL

# Columns of tables, views and other composite types using the type or its
# array type (dropped with CASCADE); partitions repeat their parent's columns
my $SQL_COLUMNS = <<~"SQL";
  SELECT pg_catalog.format('%I.%I.%I', n.nspname, c.relname, a.attname) AS column
    FROM pg_catalog.pg_attribute a
    JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE a.atttypid IN (\$1, \$2) AND a.attnum > 0 AND NOT a.attisdropped
     AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'c') AND NOT c.relispartition
   ORDER BY 1
   LIMIT $MAX_LIST
  SQL

# Other objects using the type (domains, functions, views, ...; columns are
# listed above); descriptions in the server's language
my $SQL_DEPENDENTS = <<~"SQL";
  SELECT DISTINCT
         CASE WHEN d.classid = 'pg_catalog.pg_rewrite'::pg_catalog.regclass
              THEN pg_catalog.pg_describe_object('pg_catalog.pg_class'::pg_catalog.regclass, r.ev_class, 0)
              ELSE pg_catalog.pg_describe_object(d.classid, d.objid, d.objsubid) END AS object
    FROM pg_catalog.pg_depend d
    LEFT JOIN pg_catalog.pg_rewrite r ON d.classid = 'pg_catalog.pg_rewrite'::pg_catalog.regclass AND r.oid = d.objid
   WHERE d.refclassid = 'pg_catalog.pg_type'::pg_catalog.regclass AND d.refobjid IN (\$1, \$2) AND d.deptype = 'n'
     AND NOT (d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass AND d.objsubid <> 0)
   ORDER BY 1
   LIMIT $MAX_LIST
  SQL

# Overridden by Gagnastjori::Service::DDL::Domain
sub keyword   ($class) { return 'TYPE'; }
sub typtypes  ($class) { return qw(e c r); }
sub not_found ($class) { return 'Type not found'; }

sub transactional ($class, $request = undef) { return 1; }

sub label ($class, $target) {
    return join q{.}, grep { defined } @{$target}{qw(schema name)};
}

sub actions ($class) { return qw(add_value rename_value add_attribute drop_attribute rename_attribute); }

# create: resolve attribute types (composite) and the subtype (range);
# otherwise look up the target type (and resolve the type of add_attribute)
sub validate_p ($class, $database, $action, $input, $target = undef) {
    delete $target->{'_type'}                            if ref $target eq 'HASH'; # never trust a client value
    return $class->_validate_create_p($database, $input) if $action eq 'create';
    my @resolve = $action eq 'add_attribute' ? (Gagnastjori::Service::DDL::Table->resolve_type_p($database, 'type', $input)) : ();
    return $class->resolve_target_p($database, $target)->then(sub { return $resolve[0] ? $resolve[0]->() : undef; });
}

sub _validate_create_p ($class, $database, $input) {
    delete $input->{'_subtype'};
    my $kind = $input->{'kind'} // '';
    if ($kind eq 'range') {
        $input->{'_subtype'} = {'type' => $input->{'subtype'}};
        return Gagnastjori::Service::DDL::Table->resolve_type_p($database, 'subtype', $input->{'_subtype'})->();
    }
    return Mojo::Promise->resolve if $kind ne 'composite';
    my $attributes = _list('attributes', $input->{'attributes'} // []);
    my $chain      = Mojo::Promise->resolve;                           # one query at a time on the connection
    for my $index (0 .. $#{$attributes}) {
        invalid("attributes.$index", 'must be an object') if ref $attributes->[$index] ne 'HASH';
        my $resolve = Gagnastjori::Service::DDL::Table->resolve_type_p($database, "attributes.$index.type", $attributes->[$index]);
        $chain = $chain->then(sub { $resolve->(); });
    }
    return $chain;
}

# Look the target up in pg_type: $target->{_type} = {oid, typtype, typarray}
sub resolve_target_p ($class, $database, $target) {
    my ($schema, $name) = $class->names($target);
    return query_checked_p($database, $SQL_RESOLVE, $schema, $name)->then(sub ($results) {
        my $row = $results->hash;
        Gagnastjori::Exception->throw(404, $class->not_found, 'detail' => qq{"$schema"."$name" does not exist})
            if !$row || !grep { $_ eq $row->{'typtype'} } $class->typtypes;
        $target->{'_type'} = $row;
    });
}

# { kind: enum|composite|range, schema, name, owner?, comment?,
#   values?: [labels] (enum), attributes?: [{name, type, length?}] (composite),
#   subtype? (range) }
sub create ($class, $dbh, $values) {
    my $kind = check_choice('kind', $values->{'kind'}, @KINDS);
    my $type = qualified($dbh, check_name('schema', $values->{'schema'}), check_name('name', $values->{'name'}));
    my $sql;
    if ($kind eq 'enum') {
        my $labels = _list('values', $values->{'values'} // []);
        my (@labels, %seen);
        for my $index (0 .. $#{$labels}) {
            my $label = check_name("values.$index", $labels->[$index]);
            invalid("values.$index", 'already exists') if $seen{$label}++;
            push @labels, $dbh->quote($label);
        }
        $sql = "CREATE TYPE $type AS ENUM (" . join(', ', @labels) . ')';
    } elsif ($kind eq 'composite') {
        my $attributes = _list('attributes', $values->{'attributes'} // []);
        my (@attributes, %seen);
        for my $index (0 .. $#{$attributes}) {
            my $attribute = $attributes->[$index];
            invalid("attributes.$index", 'must be an object') if ref $attribute ne 'HASH';
            my $name = check_name("attributes.$index.name", $attribute->{'name'});
            invalid("attributes.$index.name", 'already exists') if $seen{$name}++;
            my $attribute_type = $attribute->{'_sql_type'} // invalid("attributes.$index.type", 'is not a known type');
            push @attributes, $dbh->quote_identifier($name) . " $attribute_type";
        }
        $sql = "CREATE TYPE $type AS (" . (@attributes ? "\n    " . join(",\n    ", @attributes) . "\n" : '') . ')';
    } else {
        my $subtype = $values->{'_subtype'}{'_sql_type'} // invalid('subtype', 'is not a known type');
        $sql = "CREATE TYPE $type AS RANGE (SUBTYPE = $subtype)";
    }
    return ($sql, $class->owner_and_comment($dbh, $type, $values));
}

# ALTER ... OWNER TO and COMMENT ON for a new object
sub owner_and_comment ($class, $dbh, $object, $values) {
    my $keyword = $class->keyword;
    my @sql;
    if (defined(my $owner = check_optional_name('owner', $values->{'owner'}))) {
        push @sql, "ALTER $keyword $object OWNER TO " . $dbh->quote_identifier($owner);
    }
    my $comment = check_comment('comment', $values->{'comment'});
    push @sql, "COMMENT ON $keyword $object IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { name?, schema?, owner?, comment? } (domains: see Domain)
sub alter ($class, $dbh, $target, $changes) {
    my ($schema, $name) = $class->names($target);
    my $keyword = $class->keyword;
    my $object  = qualified($dbh, $schema, $name);
    my @sql     = $class->alter_details($dbh, $object, $changes);
    if (exists $changes->{'owner'}) {
        push @sql, "ALTER $keyword $object OWNER TO " . $dbh->quote_identifier(check_name('owner', $changes->{'owner'}));
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON $keyword $object IS " . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        if ($new_name ne $name) {
            push @sql, "ALTER $keyword $object RENAME TO " . $dbh->quote_identifier($new_name);
            $object = qualified($dbh, $schema, $new_name);
        }
    }
    if (exists $changes->{'schema'}) {
        my $new_schema = check_name('schema', $changes->{'schema'});
        push @sql, "ALTER $keyword $object SET SCHEMA " . $dbh->quote_identifier($new_schema) if $new_schema ne $schema;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

# Changes of the kind itself, before the common ones (none for types)
sub alter_details ($class, $dbh, $object, $changes) { return (); }

sub drop ($class, $dbh, $target, $options) {
    my ($schema, $name) = $class->names($target);
    return ('DROP ' . $class->keyword . q{ } . qualified($dbh, $schema, $name) . ($options->{'cascade'} ? ' CASCADE' : ''));
}

# add_value { value, before? | after? }, rename_value { value, new_value },
# add_attribute { name, type, length?, cascade? }, drop_attribute { name, cascade? },
# rename_attribute { name, new_name, cascade? } - cascade propagates the
# change to typed tables (CREATE TABLE ... OF type)
sub action ($class, $dbh, $action, $target, $options) {
    my ($schema, $name) = $class->names($target);
    check_choice('action', $action, $class->actions);
    my $type  = $target->{'_type'} // invalid('target', 'unknown type');
    my $needs = $action =~ m/_value\z/x ? 'e' : 'c';
    invalid('action', $needs eq 'e' ? 'only for enum types' : 'only for composite types') if $type->{'typtype'} ne $needs;
    my $sql = 'ALTER TYPE ' . qualified($dbh, $schema, $name);

    if ($action eq 'add_value') {
        $sql .= ' ADD VALUE ' . $dbh->quote(check_name('value', $options->{'value'}));
        my @position = grep { defined $options->{$_} && $options->{$_} ne '' } qw(before after);
        invalid('after', 'give either before or after')                                                          if @position > 1;
        $sql .= q{ } . uc($position[0]) . q{ } . $dbh->quote(check_name($position[0], $options->{$position[0]})) if @position;
        return ($sql);
    }
    if ($action eq 'rename_value') {
        return ("$sql RENAME VALUE " .
                $dbh->quote(check_name('value',     $options->{'value'})) . ' TO ' .
                $dbh->quote(check_name('new_value', $options->{'new_value'})));
    }
    my $attribute = $dbh->quote_identifier(check_name('name', $options->{'name'}));
    my $cascade   = _flag('cascade', $options->{'cascade'}) ? ' CASCADE' : '';
    if ($action eq 'add_attribute') {
        my $attribute_type = $options->{'_sql_type'} // invalid('type', 'is not a known type');
        return ("$sql ADD ATTRIBUTE $attribute $attribute_type$cascade");
    }
    return ("$sql DROP ATTRIBUTE $attribute$cascade") if $action eq 'drop_attribute';
    return ("$sql RENAME ATTRIBUTE $attribute TO " . $dbh->quote_identifier(check_name('new_name', $options->{'new_name'})) . $cascade);
}

sub properties_p ($class, $database, $target) {
    my %target = %{$target};
    my ($type, $properties);
    return $class->resolve_target_p($database, \%target)->then(sub {
        $type = $target{'_type'};
        return query_checked_p($database, $SQL_PROPERTIES, $type->{'oid'});
    })->then(sub ($results) {
        $properties = $results->hash;
        $properties->{'kind'} = $KIND_OF{delete $properties->{'typtype'}};
        return $class->details_p($database, $type, $properties);
    })->then(sub {
        return query_checked_p($database, $SQL_COLUMNS, $type->{'oid'}, $type->{'typarray'});
    })->then(sub ($results) {
        $properties->{'columns'} = [map { $_->[0] } @{$results->arrays->to_array}];
        return query_checked_p($database, $SQL_DEPENDENTS, $type->{'oid'}, $type->{'typarray'});
    })->then(sub ($results) {
        $properties->{'dependents'} = [map { $_->[0] } @{$results->arrays->to_array}];
        return $properties;
    });
}

# Properties of the kind: values, attributes or range details
sub details_p ($class, $database, $type, $properties) {
    my $oid = $type->{'oid'};
    return query_checked_p($database, $SQL_ENUM, $oid)->then(sub ($results) {
        $properties->{'values'} = $results->hash->{'values'};
    })
        if $type->{'typtype'} eq 'e';
    return query_checked_p($database, $SQL_ATTRIBUTES, $oid)->then(sub ($results) {
        $properties->{'attributes'} = $results->hashes->to_array;
    })
        if $type->{'typtype'} eq 'c';
    return query_checked_p($database, $SQL_RANGE, $oid)->then(sub ($results) {
        %{$properties} = (%{$properties}, %{$results->hash // {}});
    });
}

# Schemas (CREATE privilege) and type names for the type fields
sub options_p ($class, $database, $query = {}) {
    return Gagnastjori::Service::DDL::Table->options_p($database)->then(sub ($options) {
        return {'schemas' => $options->{'schemas'}, 'types' => $options->{'types'}, 'kinds' => [@KINDS]};
    });
}

sub _list ($field, $value) {
    invalid($field, 'must be a list')                             if ref $value ne 'ARRAY';
    invalid($field, "must not have more than $MAX_ITEMS entries") if @{$value} > $MAX_ITEMS;
    return $value;
}

sub _flag ($field, $value) { return defined $value && $value ne '' ? check_bool($field, $value) : 0; }

sub names ($class, $target) {
    invalid('target', 'must be an object') if ref $target ne 'HASH';
    return (check_name('schema', $target->{'schema'}), check_name('name', $target->{'name'}));
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Type - Create, change and drop enum, composite and range types

=cut

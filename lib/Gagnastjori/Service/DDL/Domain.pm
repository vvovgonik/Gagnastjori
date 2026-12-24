package Gagnastjori::Service::DDL::Domain;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use parent 'Gagnastjori::Service::DDL::Type';

use Gagnastjori::Service::DDL::Table;
use Gagnastjori::Service::DDL::Util qw(check_name check_optional_name check_bool check_expression qualified invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);

# Domains: CREATE DOMAIN with base type, DEFAULT, NOT NULL and CHECK
# constraints; ALTER DOMAIN (default, NOT NULL, rename, schema, owner),
# COMMENT ON DOMAIN, DROP DOMAIN and the actions add_constraint,
# drop_constraint, validate_constraint and rename_constraint.
# Target: { "schema": "...", "name": "..." } (see Gagnastjori::Service::DDL::Type)

my $MAX_CONSTRAINTS = 100;

# CHECK constraints only: NOT NULL is typnotnull (PostgreSQL 17+ also keeps
# it as constraint of type n)
my $SQL_DETAILS = <<~'SQL';
  SELECT pg_catalog.format_type(t.typbasetype, t.typtypmod) AS base_type,
         t.typdefault AS default,
         t.typnotnull AS not_null,
         CASE WHEN t.typcollation <> b.typcollation THEN co.collname END AS collation
    FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_type b ON b.oid = t.typbasetype
    LEFT JOIN pg_catalog.pg_collation co ON co.oid = t.typcollation
   WHERE t.oid = $1
  SQL

my $SQL_CONSTRAINTS = <<~'SQL';
  SELECT c.conname AS name,
         pg_catalog.pg_get_constraintdef(c.oid, true) AS definition,
         c.convalidated AS validated,
         pg_catalog.obj_description(c.oid, 'pg_constraint') AS comment
    FROM pg_catalog.pg_constraint c
   WHERE c.contypid = $1 AND c.contype = 'c'
   ORDER BY c.conname
  SQL

sub keyword   ($class) { return 'DOMAIN'; }
sub typtypes  ($class) { return qw(d); }
sub not_found ($class) { return 'Domain not found'; }

sub actions ($class) { return qw(add_constraint drop_constraint validate_constraint rename_constraint); }

# create and a new base type: resolve the type; otherwise look up the target
sub validate_p ($class, $database, $action, $input, $target = undef) {
    delete $target->{'_type'} if ref $target eq 'HASH'; # never trust a client value
    return Gagnastjori::Service::DDL::Table->resolve_type_p($database, 'type', $input)->() if $action eq 'create';
    return $class->resolve_target_p($database, $target);
}

# { schema, name, type, length?, default?, not_null?,
#   constraints?: [{name?, check}], owner?, comment? }
sub create ($class, $dbh, $values) {
    my $domain = qualified($dbh, check_name('schema', $values->{'schema'}), check_name('name', $values->{'name'}));
    my $sql    = "CREATE DOMAIN $domain AS " . ($values->{'_sql_type'} // invalid('type', 'is not a known type'));
    $sql .= ' DEFAULT (' . check_expression('default', $values->{'default'}) . ')'
        if _given($values->{'default'}); # see Service::DDL::Column
    $sql .= ' NOT NULL' if _given($values->{'not_null'}) && check_bool('not_null', $values->{'not_null'});

    my $constraints = $values->{'constraints'} // [];
    invalid('constraints', 'must be a list')                                   if ref $constraints ne 'ARRAY';
    invalid('constraints', "must not have more than $MAX_CONSTRAINTS entries") if @{$constraints} > $MAX_CONSTRAINTS;
    for my $index (0 .. $#{$constraints}) {
        my $constraint = $constraints->[$index];
        invalid("constraints.$index", 'must be an object') if ref $constraint ne 'HASH';
        $sql .= q{ } . _check($dbh, "constraints.$index.", $constraint);
    }
    return ($sql, $class->owner_and_comment($dbh, $domain, $values));
}

# changes: { default? (null/"" drops it), not_null? } + name, schema, owner, comment
sub alter_details ($class, $dbh, $domain, $changes) {
    my @sql;
    if (exists $changes->{'default'}) {
        push @sql, "ALTER DOMAIN $domain " .
            (_given($changes->{'default'}) ? 'SET DEFAULT ' . check_expression('default', $changes->{'default'}) : 'DROP DEFAULT');
    }
    if (exists $changes->{'not_null'}) {
        push @sql, "ALTER DOMAIN $domain " . (check_bool('not_null', $changes->{'not_null'} // 0) ? 'SET' : 'DROP') . ' NOT NULL';
    }
    return @sql;
}

# add_constraint { name?, check, not_valid? }, drop_constraint { name, cascade? },
# validate_constraint { name }, rename_constraint { name, new_name }
sub action ($class, $dbh, $action, $target, $options) {
    my $domain = qualified($dbh, $class->names($target));
    invalid('action', 'must be one of: ' . join(', ', $class->actions)) if !grep { $_ eq $action } $class->actions;
    my $sql = "ALTER DOMAIN $domain";
    if ($action eq 'add_constraint') {
        $sql .= ' ADD ' . _check($dbh, '', $options);
        $sql .= ' NOT VALID' if _given($options->{'not_valid'}) && check_bool('not_valid', $options->{'not_valid'});
        return ($sql);
    }
    my $constraint = $dbh->quote_identifier(check_name('name', $options->{'name'}));
    return ("$sql VALIDATE CONSTRAINT $constraint") if $action eq 'validate_constraint';
    return ("$sql RENAME CONSTRAINT $constraint TO " . $dbh->quote_identifier(check_name('new_name', $options->{'new_name'})))
        if $action eq 'rename_constraint';
    return ("$sql DROP CONSTRAINT $constraint" .
            (_given($options->{'cascade'}) && check_bool('cascade', $options->{'cascade'}) ? ' CASCADE' : ''));
}

sub details_p ($class, $database, $type, $properties) {
    return query_checked_p($database, $SQL_DETAILS, $type->{'oid'})->then(sub ($results) {
        %{$properties} = (%{$properties}, %{$results->hash});
        $properties->{'not_null'} = $properties->{'not_null'} ? \1 : \0;
        return query_checked_p($database, $SQL_CONSTRAINTS, $type->{'oid'});
    })->then(sub ($results) {
        my $constraints = $results->hashes->to_array;
        $_->{'validated'}            = $_->{'validated'} ? \1 : \0 for @{$constraints};
        $properties->{'constraints'} = $constraints;
    });
}

# [CONSTRAINT name] CHECK (expression); fields prefixed for field errors
sub _check ($dbh, $prefix, $constraint) {
    my $name = check_optional_name("${prefix}name", $constraint->{'name'});
    return (defined $name ? 'CONSTRAINT ' . $dbh->quote_identifier($name) . q{ } : '') .
        'CHECK (' . check_expression("${prefix}check", $constraint->{'check'}) . ')';
}

sub _given ($value) { return defined $value && (ref $value || $value ne ''); }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Domain - Create, change and drop domains and their CHECK constraints

=cut

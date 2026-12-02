package Gagnastjori::Service::DDL::Function;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util qw(check_name check_comment check_bool check_choice qualified literal invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);
use Gagnastjori::Service::SQLScript qw(split_statements);

# Functions, procedures and aggregates (pg_proc): created and replaced from
# a CREATE [OR REPLACE] FUNCTION|PROCEDURE statement written by the user;
# ALTER (rename, schema, owner, attributes), COMMENT ON and DROP.
#
# Target: { "schema": "...", "name": "...", "arguments": "..." } where
# arguments is the identity argument list of pg_get_function_identity_arguments
# (overloads share a name). validate_p looks the routine up with these values
# as bind parameters; statements only use the signature read from the
# catalog, never the client's text.

my $MAX_DEFINITION = 1_000_000;
my $MAX_LIST       = 50;
my %KEYWORD        = ('f' => 'FUNCTION', 'w' => 'FUNCTION', 'p' => 'PROCEDURE', 'a' => 'AGGREGATE');
my %KIND           = ('f' => 'function', 'w' => 'window',   'p' => 'procedure', 'a' => 'aggregate');
my @VOLATILITY     = qw(immutable stable volatile);
my @PARALLEL       = qw(safe restricted unsafe);

my $SQL_RESOLVE = <<~'SQL';
  SELECT p.oid, p.prokind, pg_catalog.pg_get_function_identity_arguments(p.oid) AS arguments
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = $1 AND p.proname = $2 AND pg_catalog.pg_get_function_identity_arguments(p.oid) = $3
  SQL

my $SQL_PROPERTIES = <<~'SQL';
  SELECT n.nspname AS schema,
         p.proname AS name,
         p.prokind AS kind,
         pg_catalog.pg_get_function_identity_arguments(p.oid) AS arguments,
         pg_catalog.pg_get_function_arguments(p.oid) AS full_arguments,
         pg_catalog.pg_get_function_result(p.oid) AS returns,
         l.lanname AS language,
         pg_catalog.pg_get_userbyid(p.proowner) AS owner,
         pg_catalog.obj_description(p.oid, 'pg_proc') AS comment,
         CASE p.provolatile WHEN 'i' THEN 'immutable' WHEN 's' THEN 'stable' ELSE 'volatile' END AS volatility,
         CASE p.proparallel WHEN 's' THEN 'safe' WHEN 'r' THEN 'restricted' ELSE 'unsafe' END AS parallel,
         p.proisstrict AS strict,
         p.prosecdef AS security_definer,
         p.proleakproof AS leakproof,
         p.proretset AS returns_set,
         p.procost::text AS cost,
         CASE WHEN p.prokind <> 'a' THEN pg_catalog.pg_get_functiondef(p.oid) END AS definition,
         (SELECT count(*) - 1 FROM pg_catalog.pg_proc o
           WHERE o.pronamespace = p.pronamespace AND o.proname = p.proname) AS overloads,
         (SELECT e.extname FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid
           WHERE d.classid = 'pg_catalog.pg_proc'::pg_catalog.regclass AND d.objid = p.oid AND d.deptype = 'e') AS extension
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    JOIN pg_catalog.pg_language l ON l.oid = p.prolang
   WHERE p.oid = $1
  SQL

# Objects using the routine (views named by their relation, triggers,
# column defaults, ...); descriptions in the server's language
my $SQL_DEPENDENTS = <<~"SQL";
  SELECT DISTINCT
         CASE WHEN d.classid = 'pg_catalog.pg_rewrite'::pg_catalog.regclass
              THEN pg_catalog.pg_describe_object('pg_catalog.pg_class'::pg_catalog.regclass, r.ev_class, 0)
              ELSE pg_catalog.pg_describe_object(d.classid, d.objid, d.objsubid) END AS object
    FROM pg_catalog.pg_depend d
    LEFT JOIN pg_catalog.pg_rewrite r ON d.classid = 'pg_catalog.pg_rewrite'::pg_catalog.regclass AND r.oid = d.objid
   WHERE d.refclassid = 'pg_catalog.pg_proc'::pg_catalog.regclass AND d.refobjid = \$1 AND d.deptype = 'n'
   ORDER BY 1
   LIMIT $MAX_LIST
  SQL

my $SQL_OPTIONS = <<~'SQL';
  SELECT ARRAY(SELECT nspname FROM pg_catalog.pg_namespace
                WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
                  AND pg_catalog.has_schema_privilege(oid, 'CREATE')
                ORDER BY 1) AS schemas
  SQL

sub transactional ($class, $request = undef) { return 1; }

sub label ($class, $target) {
    return join(q{.}, grep { defined } @{$target}{qw(schema name)}) . '(' . ($target->{'arguments'} // '') . ')';
}

# Look up the routine of the target (not for create)
sub validate_p ($class, $database, $action, $input, $target = undef) {
    delete $target->{'_routine'}  if ref $target eq 'HASH'; # never trust a client value
    return Mojo::Promise->resolve if $action eq 'create';
    my ($schema, $name, $arguments) = _target($target);
    return query_checked_p($database, $SQL_RESOLVE, $schema, $name, $arguments)->then(sub ($results) {
        my $row = $results->hash or
            Gagnastjori::Exception->throw(404, 'Function not found', 'detail' => qq{"$schema"."$name"($arguments) does not exist});
        $target->{'_routine'} = {'oid' => $row->{'oid'}, 'kind' => $row->{'prokind'}, 'arguments' => $row->{'arguments'}};
    });
}

# { definition }: one CREATE [OR REPLACE] FUNCTION|PROCEDURE statement
sub create ($class, $dbh, $values) {
    return (check_definition('definition', $values->{'definition'}));
}

# changes: { definition?, name?, schema?, owner?, comment?,
#            volatility?, strict?, security_definer?, leakproof?, parallel?, cost? }
# (attributes of functions; procedures only security_definer; aggregates none)
sub alter ($class, $dbh, $target, $changes) {
    my ($schema, $name, $routine) = _routine($target);
    my $keyword   = $KEYWORD{$routine->{'kind'}};
    my $signature = sub ($in_schema, $as_name) { qualified($dbh, $in_schema, $as_name) . "($routine->{'arguments'})"; };
    my @sql;
    push @sql, check_definition('definition', $changes->{'definition'}) if exists $changes->{'definition'};

    my @attributes = _attributes($routine->{'kind'}, $changes);
    push @sql, join ' ', "ALTER $keyword " . $signature->($schema, $name), @attributes if @attributes;
    if (exists $changes->{'owner'}) {
        push @sql,
            "ALTER $keyword " .
            $signature->($schema, $name) .
            ' OWNER TO ' .
            $dbh->quote_identifier(check_name('owner', $changes->{'owner'}));
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON $keyword " . $signature->($schema, $name) . ' IS ' . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        if ($new_name ne $name) {
            push @sql, "ALTER $keyword " . $signature->($schema, $name) . ' RENAME TO ' . $dbh->quote_identifier($new_name);
            $name = $new_name;
        }
    }
    if (exists $changes->{'schema'}) {
        my $new_schema = check_name('schema', $changes->{'schema'});
        push @sql, "ALTER $keyword " . $signature->($schema, $name) . ' SET SCHEMA ' . $dbh->quote_identifier($new_schema)
            if $new_schema ne $schema;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

sub drop ($class, $dbh, $target, $options) {
    my ($schema, $name, $routine) = _routine($target);
    return ("DROP $KEYWORD{$routine->{'kind'}} " .
            qualified($dbh, $schema, $name) .
            "($routine->{'arguments'})" .
            ($options->{'cascade'} ? ' CASCADE' : ''));
}

sub properties_p ($class, $database, $target) {
    my $properties;
    my %routine = %{$target};
    return $class->validate_p($database, 'properties', {}, \%routine)->then(sub {
        return query_checked_p($database, $SQL_PROPERTIES, $routine{'_routine'}{'oid'});
    })->then(sub ($results) {
        $properties = $results->hash;
        return query_checked_p($database, $SQL_DEPENDENTS, $routine{'_routine'}{'oid'});
    })->then(sub ($results) {
        $properties->{'kind'}       = $KIND{$properties->{'kind'}};
        $properties->{'dependents'} = [map { $_->[0] } @{$results->arrays->to_array}];
        $properties->{'overloads'} += 0;
        $properties->{$_} = $properties->{$_} ? \1 : \0 for qw(strict security_definer leakproof returns_set);
        return $properties;
    });
}

sub options_p ($class, $database, $query = {}) {
    return query_checked_p($database, $SQL_OPTIONS)->then(sub ($results) {
        return {%{$results->hash}, 'volatility' => [@VOLATILITY], 'parallel' => [@PARALLEL]};
    });
}

# A routine definition written by the user: exactly one
# CREATE [OR REPLACE] FUNCTION|PROCEDURE statement (dollar quoting and
# BEGIN ATOMIC bodies are understood by the script splitter)
sub check_definition ($field, $value) {
    invalid($field, 'is required')                                        if !defined $value || ref $value || $value !~ m/\S/x;
    invalid($field, "must not be longer than $MAX_DEFINITION characters") if length $value > $MAX_DEFINITION;
    my @statements = split_statements($value);
    invalid($field, 'must be a single statement') if @statements != 1;
    my @words = @{$statements[0]{'words'}};
    splice @words, 1, 2 if ($words[1] // '') eq 'OR' && ($words[2] // '') eq 'REPLACE';
    invalid($field, 'must be CREATE [OR REPLACE] FUNCTION or PROCEDURE')
        if ($words[0] // '') ne 'CREATE' || ($words[1] // '') !~ m/\A(?:FUNCTION|PROCEDURE)\z/x;
    return $statements[0]{'sql'} =~ s/\A\s+|\s+\z//gxr;
}

# ALTER FUNCTION/PROCEDURE attributes of a change request
sub _attributes ($kind, $changes) {
    my %allowed = (
        'f' => [qw(volatility strict security_definer leakproof parallel cost)],
        'w' => [qw(volatility strict security_definer leakproof parallel cost)],
        'p' => [qw(security_definer)],
        'a' => [],
    );
    my %permitted = map { $_ => 1 } @{$allowed{$kind}};
    for my $field (qw(volatility strict security_definer leakproof parallel cost)) {
        invalid($field, "cannot be changed for $KIND{$kind}s") if exists $changes->{$field} && !$permitted{$field};
    }
    my @attributes;
    push @attributes, uc check_choice('volatility', $changes->{'volatility'}, @VOLATILITY) if exists $changes->{'volatility'};
    push @attributes, check_bool('strict', $changes->{'strict'} // 0) ? 'STRICT' : 'CALLED ON NULL INPUT' if exists $changes->{'strict'};
    push @attributes, check_bool('security_definer', $changes->{'security_definer'} // 0) ? 'SECURITY DEFINER' : 'SECURITY INVOKER'
        if exists $changes->{'security_definer'};
    push @attributes, check_bool('leakproof', $changes->{'leakproof'} // 0) ? 'LEAKPROOF' : 'NOT LEAKPROOF'
        if exists $changes->{'leakproof'};
    push @attributes, 'PARALLEL ' . uc check_choice('parallel', $changes->{'parallel'}, @PARALLEL) if exists $changes->{'parallel'};
    if (exists $changes->{'cost'}) {
        my $cost = $changes->{'cost'};
        invalid('cost', 'must be a positive number') if !defined $cost || ref $cost || $cost !~ m/\A\d{1,9}(?:\.\d{1,6})?\z/x || $cost <= 0;
        push @attributes, "COST $cost";
    }
    return @attributes;
}

sub _target ($target) {
    invalid('target', 'must be an object') if ref $target ne 'HASH';
    my $arguments = $target->{'arguments'} // '';
    invalid('arguments', 'must be text') if ref $arguments;
    return (check_name('schema', $target->{'schema'}), check_name('name', $target->{'name'}), $arguments);
}

# Target with the routine validate_p found
sub _routine ($target) {
    my ($schema, $name) = _target($target);
    my $routine = $target->{'_routine'} // invalid('target', 'unknown routine');
    return ($schema, $name, $routine);
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Function - Create, replace, change and drop functions, procedures and aggregates

=cut

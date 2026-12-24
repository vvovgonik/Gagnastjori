package Gagnastjori::Service::DDL::Constraint;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util
    qw(check_name check_optional_name check_comment check_bool check_choice check_expression qualified literal invalid);
use Gagnastjori::Service::DDL::Visible qw(hide_definition);
use Gagnastjori::Service::PgResults    qw(query_checked_p);

# Table constraints: ALTER TABLE ... ADD / RENAME / VALIDATE / DROP
# CONSTRAINT and COMMENT ON CONSTRAINT.
# Target: { "schema": "...", "table": "...", "name": "..." }

my @TYPES   = qw(primary_key unique foreign_key check);
my %ACTIONS = (
    'no_action'   => 'NO ACTION',
    'restrict'    => 'RESTRICT',
    'cascade'     => 'CASCADE',
    'set_null'    => 'SET NULL',
    'set_default' => 'SET DEFAULT',
);

my $SQL_PROPERTIES = <<~'SQL';
  SELECT con.conname AS name,
         CASE con.contype WHEN 'p' THEN 'primary_key' WHEN 'u' THEN 'unique' WHEN 'f' THEN 'foreign_key'
                          WHEN 'c' THEN 'check' WHEN 'x' THEN 'exclusion' WHEN 'n' THEN 'not_null'
                          ELSE con.contype::text END AS type,
         pg_catalog.pg_get_constraintdef(con.oid, true) AS definition,
         CASE WHEN con.contype = 'f' THEN con.confrelid::pg_catalog.regclass::text END AS references_table,
         rn.nspname AS ref_schema,
         r.relname AS ref_name,
         con.condeferrable AS deferrable,
         con.condeferred AS initially_deferred,
         con.convalidated AS validated,
         pg_catalog.obj_description(con.oid, 'pg_constraint') AS comment
    FROM pg_catalog.pg_constraint con
    JOIN pg_catalog.pg_class c ON c.oid = con.conrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_catalog.pg_class r ON r.oid = con.confrelid
    LEFT JOIN pg_catalog.pg_namespace rn ON rn.oid = r.relnamespace
   WHERE n.nspname = $1 AND c.relname = $2 AND con.conname = $3
  SQL

sub transactional ($class, $request = undef) { return 1; }

sub label ($class, $target) {
    return join q{.}, grep { defined } @{$target}{qw(schema table name)};
}

sub actions ($class) { return ('validate'); }

# The table a new foreign key refers to, unless it is its own
sub references ($class, $action, $input, $target) {
    return if $action ne 'create' || ($input->{'type'} // q{}) ne 'foreign_key';
    my %table = ('schema' => $input->{'ref_schema'} // $input->{'schema'}, 'name' => $input->{'ref_table'});
    return if ($table{'schema'} // q{}) eq ($input->{'schema'} // q{}) && ($table{'name'} // q{}) eq ($input->{'table'} // q{});
    return {%table, 'type' => 'table'};
}

# { schema, table, name?, type, columns?, expression?, ref_schema?, ref_table?,
#   ref_columns?, on_delete?, on_update?, deferrable?, initially_deferred?,
#   not_valid?, comment? }
sub create ($class, $dbh, $values) {
    my $table = qualified($dbh, check_name('schema', $values->{'schema'}), check_name('table', $values->{'table'}));
    my $type  = check_choice('type', $values->{'type'}, @TYPES);
    my $name  = check_optional_name('name', $values->{'name'});

    my $definition;
    if ($type eq 'check') {
        $definition = 'CHECK (' . check_expression('expression', $values->{'expression'}) . ')';
    } else {
        my $columns = _columns($dbh, 'columns', $values->{'columns'});
        $definition = {'primary_key' => 'PRIMARY KEY', 'unique' => 'UNIQUE', 'foreign_key' => 'FOREIGN KEY'}->{$type} . " ($columns)";
    }
    if ($type eq 'foreign_key') {
        my $ref_schema = check_name('ref_schema', $values->{'ref_schema'} // $values->{'schema'});
        $definition .= ' REFERENCES ' . qualified($dbh, $ref_schema, check_name('ref_table', $values->{'ref_table'}));
        $definition .= ' (' . _columns($dbh, 'ref_columns', $values->{'ref_columns'}) . ')' if _given($values->{'ref_columns'});
        for my $event (qw(delete update)) {
            my $action = $values->{"on_$event"};
            next if !_given($action);
            $definition .= ' ON ' . uc($event) . q{ } . $ACTIONS{check_choice("on_$event", $action, sort keys %ACTIONS)};
        }
    } elsif (_given($values->{'ref_table'})) {
        invalid('ref_table', 'only for foreign keys');
    }
    if (_flag('deferrable', $values->{'deferrable'})) {
        invalid('deferrable', 'not possible for check constraints') if $type eq 'check';
        $definition .= ' DEFERRABLE';
        $definition .= ' INITIALLY DEFERRED' if _flag('initially_deferred', $values->{'initially_deferred'});
    }
    if (_flag('not_valid', $values->{'not_valid'})) {
        invalid('not_valid', 'only for foreign keys and check constraints') if $type ne 'foreign_key' && $type ne 'check';
        $definition .= ' NOT VALID';
    }

    my @sql     = ("ALTER TABLE $table ADD " . (defined $name ? 'CONSTRAINT ' . $dbh->quote_identifier($name) . q{ } : '') . $definition);
    my $comment = check_comment('comment', $values->{'comment'});
    if (defined $comment && $comment ne '') {
        invalid('name', 'is required for a comment') if !defined $name;
        push @sql, 'COMMENT ON CONSTRAINT ' . $dbh->quote_identifier($name) . " ON $table IS " . $dbh->quote($comment);
    }
    return @sql;
}

# changes: { name?, comment? }
sub alter ($class, $dbh, $target, $changes) {
    my ($table, $quoted, $name) = _target($dbh, $target);
    my @sql;
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON CONSTRAINT $quoted ON $table IS " . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        push @sql, "ALTER TABLE $table RENAME CONSTRAINT $quoted TO " . $dbh->quote_identifier($new_name) if $new_name ne $name;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

sub drop ($class, $dbh, $target, $options) {
    my ($table, $quoted) = _target($dbh, $target);
    return ("ALTER TABLE $table DROP CONSTRAINT $quoted" . ($options->{'cascade'} ? ' CASCADE' : ''));
}

# validate: check existing rows against a NOT VALID constraint
sub action ($class, $dbh, $action, $target, $options) {
    check_choice('action', $action, $class->actions);
    my ($table, $quoted) = _target($dbh, $target);
    return ("ALTER TABLE $table VALIDATE CONSTRAINT $quoted");
}

sub properties_p ($class, $database, $target, $visible) {
    my @names = map { check_name($_, ref $target eq 'HASH' ? $target->{$_} : undef) } qw(schema table name);
    return query_checked_p($database, $SQL_PROPERTIES, @names)->then(sub ($results) {
        my $row = $results->hash or
            Gagnastjori::Exception->throw(
            404, 'Constraint not found',
            'detail' => qq{"$names[2]" does not exist on "$names[0]"."$names[1]"},
            );
        my %referenced = ('schema' => delete $row->{'ref_schema'}, 'object' => delete $row->{'ref_name'});
        $row->{'references_table'} = undef if hide_definition($row, $visible, \%referenced);
        $row->{$_} = $row->{$_} ? \1 : \0 for qw(deferrable initially_deferred validated);
        return $row;
    });
}

sub options_p ($class, $database, $query, $visible) {
    return Mojo::Promise->resolve({'types' => [@TYPES], 'referential_actions' => [sort keys %ACTIONS]});
}

sub _columns ($dbh, $field, $columns) {
    invalid($field, 'is required') if ref $columns ne 'ARRAY' || !@{$columns};
    my $index = 0;
    return join ', ', map { $dbh->quote_identifier(check_name($field . q{.} . $index++, $_)) } @{$columns};
}

sub _target ($dbh, $target) {
    invalid('target', 'must be an object') if ref $target ne 'HASH';
    my $name = check_name('name', $target->{'name'});
    return (
        qualified($dbh, check_name('schema', $target->{'schema'}), check_name('table', $target->{'table'})),
        $dbh->quote_identifier($name), $name,
    );
}

sub _given ($value) { return defined $value && (ref $value || $value ne ''); }

sub _flag ($field, $value) { return _given($value) ? check_bool($field, $value) : 0; }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Constraint - Add, rename, validate and drop table constraints

=cut

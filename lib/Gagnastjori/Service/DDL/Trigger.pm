package Gagnastjori::Service::DDL::Trigger;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Promise;
use List::MoreUtils qw/any/;

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util    qw(check_name check_comment check_choice check_expression qualified literal invalid);
use Gagnastjori::Service::DDL::Visible qw(visible_rows is_hidden hide_definition);
use Gagnastjori::Service::PgResults    qw(query_checked_p);

# Triggers: CREATE TRIGGER, ALTER TRIGGER ... RENAME, COMMENT ON TRIGGER,
# DROP TRIGGER and the actions enable/disable (ALTER TABLE ... ENABLE
# [REPLICA|ALWAYS] / DISABLE TRIGGER).
# Target: { "schema": "...", "table": "...", "name": "..." }

my @TIMINGS  = qw(before after instead_of);
my @EVENTS   = qw(insert update delete truncate);
my @LEVELS   = qw(row statement);
my @MODES    = qw(origin replica always);
my %ENABLED  = ('O' => 'origin', 'D' => 'disabled', 'R' => 'replica', 'A' => 'always');
my %MODE_SQL = ('origin' => 'ENABLE', 'replica' => 'ENABLE REPLICA', 'always' => 'ENABLE ALWAYS');

# tgtype bits (see pg_trigger.h)
my %BIT = ('row' => 1, 'before' => 2, 'insert' => 4, 'delete' => 8, 'update' => 16, 'truncate' => 32, 'instead' => 64);

my $SQL_PROPERTIES = <<~'SQL';
  SELECT t.tgname AS name,
         n.nspname AS schema,
         c.relname AS table,
         c.relkind,
         t.tgtype::int AS type_bits,
         t.tgenabled::text AS enabled,
         pg_catalog.pg_get_triggerdef(t.oid, true) AS definition,
         fn.nspname AS function_schema,
         p.proname AS function_name,
         rn.nspname AS from_schema,
         r.relname AS from_name,
         ARRAY(SELECT a.attname FROM pg_catalog.unnest(t.tgattr) WITH ORDINALITY k(attnum, ord)
                 JOIN pg_catalog.pg_attribute a ON a.attrelid = t.tgrelid AND a.attnum = k.attnum
                ORDER BY k.ord) AS update_columns,
         t.tgconstraint <> 0 AS is_constraint,
         t.tgparentid <> 0 AS inherited,
         pg_catalog.obj_description(t.oid, 'pg_trigger') AS comment
    FROM pg_catalog.pg_trigger t
    JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_catalog.pg_proc p ON p.oid = t.tgfoid
    JOIN pg_catalog.pg_namespace fn ON fn.oid = p.pronamespace
    LEFT JOIN pg_catalog.pg_class r ON r.oid = t.tgconstrrelid
    LEFT JOIN pg_catalog.pg_namespace rn ON rn.oid = r.relnamespace
   WHERE n.nspname = $1 AND c.relname = $2 AND t.tgname = $3 AND NOT t.tgisinternal
  SQL

# Functions usable for triggers: RETURNS trigger, no declared arguments
# (trigger arguments arrive through TG_ARGV)
my $SQL_FUNCTIONS = <<~'SQL';
  SELECT n.nspname AS schema, p.proname AS object
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
   WHERE p.prorettype = 'pg_catalog.trigger'::pg_catalog.regtype AND p.pronargs = 0
     AND n.nspname <> 'pg_catalog' AND n.nspname <> 'information_schema'
   ORDER BY 1, 2
  SQL

my $SQL_FUNCTION = <<~'SQL';
  SELECT 1
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = $1 AND p.proname = $2
     AND p.prorettype = 'pg_catalog.trigger'::pg_catalog.regtype AND p.pronargs = 0
  SQL

my $SQL_COLUMNS = <<~'SQL';
  SELECT a.attname
    FROM pg_catalog.pg_attribute a
    JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = $1 AND c.relname = $2 AND a.attnum > 0 AND NOT a.attisdropped
   ORDER BY a.attnum
  SQL

sub transactional ($class, $request = undef) { return 1; }

sub label ($class, $target) {
    return ($target->{'name'} // '') . ' ON ' . join q{.}, grep { defined } @{$target}{qw(schema table)};
}

sub actions ($class) { return qw(enable disable); }

# The function of a new trigger; built-in ones are visible to everyone
sub references ($class, $action, $input, $target) {
    my $function = $input->{'function'};
    return if $action ne 'create' || ref $function ne 'HASH' || ($function->{'schema'} // q{}) =~ m/\A(?:pg_catalog|information_schema)\z/x;
    return {'schema' => $function->{'schema'}, 'name' => $function->{'name'}, 'type' => 'function'};
}

# The trigger function has to exist and return trigger
sub validate_p ($class, $database, $action, $input, $target = undef) {
    return Mojo::Promise->resolve if $action ne 'create';
    my ($schema, $name) = _function($input->{'function'});
    return query_checked_p($database, $SQL_FUNCTION, $schema, $name)->then(sub ($results) {
        invalid('function', 'is not a trigger function (RETURNS trigger, no arguments)') if !$results->rows;
    });
}

# { schema, table, name, timing, events: [...], update_columns?: [...], level?,
#   when?, function: {schema, name}, arguments?: [...], comment? }
sub create ($class, $dbh, $values) {
    my $table  = qualified($dbh, check_name('schema', $values->{'schema'}), check_name('table', $values->{'table'}));
    my $name   = $dbh->quote_identifier(check_name('name', $values->{'name'}));
    my $timing = check_choice('timing', $values->{'timing'},         @TIMINGS);
    my $level  = check_choice('level',  $values->{'level'} // 'row', @LEVELS);
    my @events = _events($dbh, $values);
    my $when   = defined $values->{'when'} && $values->{'when'} ne '' ? check_expression('when', $values->{'when'}) : undef;
    invalid('level', 'INSTEAD OF triggers are row level')     if $timing eq 'instead_of' && $level ne 'row';
    invalid('when',  'not possible for INSTEAD OF triggers')  if $timing eq 'instead_of' && defined $when;
    invalid('level', 'TRUNCATE triggers are statement level') if $level eq 'row'         && grep { $_ eq 'TRUNCATE' } @events;

    my ($function_schema, $function_name) = _function($values->{'function'});
    my $arguments = $values->{'arguments'} // [];
    invalid('arguments', 'must be a list of strings') if ref $arguments ne 'ARRAY' || grep { !defined || ref } @{$arguments};

    my $sql = "CREATE TRIGGER $name " . uc($timing =~ s/_/ /r) . q{ } . join(' OR ', @events) . " ON $table" . ' FOR EACH ' . uc $level;
    $sql .= " WHEN ($when)" if defined $when;
    $sql .=
        ' EXECUTE FUNCTION ' .
        qualified($dbh, $function_schema, $function_name) . '(' .
        join(', ', map { $dbh->quote($_) } @{$arguments}) . ')';
    my @sql     = ($sql);
    my $comment = check_comment('comment', $values->{'comment'});
    push @sql, "COMMENT ON TRIGGER $name ON $table IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { name?, comment? }
sub alter ($class, $dbh, $target, $changes) {
    my ($schema, $table, $name) = _target($target);
    my $relation = qualified($dbh, $schema, $table);
    my @sql;
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, 'COMMENT ON TRIGGER ' . $dbh->quote_identifier($name) . " ON $relation IS " . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        push @sql, 'ALTER TRIGGER ' . $dbh->quote_identifier($name) . " ON $relation RENAME TO " . $dbh->quote_identifier($new_name)
            if $new_name ne $name;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

sub drop ($class, $dbh, $target, $options) {
    my ($schema, $table, $name) = _target($target);
    return ('DROP TRIGGER ' .
            $dbh->quote_identifier($name) . ' ON ' .
            qualified($dbh, $schema, $table) .
            ($options->{'cascade'} ? ' CASCADE' : ''));
}

# enable { mode?: origin (default) | replica | always }, disable
sub action ($class, $dbh, $action, $target, $options) {
    my ($schema, $table, $name) = _target($target);
    my @actions = $class->actions;
    my $actions = join(' or ', @actions);
    invalid('action', "must be $actions") unless any { $action eq $_ } @actions;
    my $verb =
        $action eq 'disable' ? 'DISABLE' :
        $MODE_SQL{check_choice('mode', $options->{'mode'} // 'origin', @MODES)};
    return ('ALTER TABLE ' . qualified($dbh, $schema, $table) . " $verb TRIGGER " . $dbh->quote_identifier($name));
}

sub properties_p ($class, $database, $target, $visible) {
    my ($schema, $table, $name) = _target($target);
    return query_checked_p($database, $SQL_PROPERTIES, $schema, $table, $name)->then(sub ($results) {
        my $row = $results->hash or
            Gagnastjori::Exception->throw(404, 'Trigger not found', 'detail' => qq{"$name" on "$schema"."$table" does not exist});
        my $bits = delete $row->{'type_bits'};
        $row->{'timing'}  = $bits & $BIT{'instead'} ? 'instead_of' : $bits & $BIT{'before'} ? 'before' : 'after';
        $row->{'level'}   = $bits & $BIT{'row'}     ? 'row' : 'statement';
        $row->{'events'}  = [grep { $bits & $BIT{$_} } @EVENTS];
        $row->{'enabled'} = $ENABLED{$row->{'enabled'}} // $row->{'enabled'};
        $row->{$_}        = $row->{$_} ? \1 : \0 for qw(is_constraint inherited);
        my %function = ('schema' => delete $row->{'function_schema'}, 'object' => delete $row->{'function_name'});
        my %from     = ('schema' => delete $row->{'from_schema'},     'object' => delete $row->{'from_name'});
        $row->{'function'} = is_hidden(\%function, $visible) ? undef : {'schema' => $function{'schema'}, 'name' => $function{'object'}};
        hide_definition($row, $visible, \%function, \%from);
        return $row;
    });
}

# Trigger functions; with ?schema=...&table=... also the columns (UPDATE OF)
sub options_p ($class, $database, $query, $visible) {
    my %options = ('timings' => [@TIMINGS], 'events' => [@EVENTS], 'levels' => [@LEVELS], 'modes' => [@MODES]);
    return query_checked_p($database, $SQL_FUNCTIONS)->then(sub ($results) {
        $options{'functions'} =
            [map { +{'schema' => $_->{'schema'}, 'name' => $_->{'object'}} } @{visible_rows($results->hashes->to_array, $visible)}];
        return if !defined $query->{'schema'} || !defined $query->{'table'};

        # As for a table that does not exist
        $options{'columns'} = [];
        return if !$visible->({'schema' => $query->{'schema'}, 'object' => $query->{'table'}});
        return query_checked_p($database, $SQL_COLUMNS, $query->{'schema'}, $query->{'table'})->then(sub ($columns) {
            $options{'columns'} = [map { $_->[0] } @{$columns->arrays->to_array}];
        });
    })->then(sub { return \%options; });
}

# Events with UPDATE OF columns: INSERT OR UPDATE OF "a", "b"
sub _events ($dbh, $values) {
    my $events = $values->{'events'};
    invalid('events', 'choose at least one event') if ref $events ne 'ARRAY' || !@{$events};
    my %chosen  = map { check_choice('events', $_, @EVENTS) => 1 } @{$events};
    my $columns = $values->{'update_columns'} // [];
    invalid('update_columns', 'must be a list of column names') if ref $columns ne 'ARRAY';
    invalid('update_columns', 'only with the event UPDATE')     if @{$columns} && !$chosen{'update'};
    my $update_of = join ', ', map { $dbh->quote_identifier(check_name('update_columns', $_)) } @{$columns};
    return map { $_ eq 'update' && @{$columns} ? "UPDATE OF $update_of" : uc } grep { $chosen{$_} } @EVENTS;
}

sub _function ($function) {
    invalid('function', 'is required') if ref $function ne 'HASH';
    return (check_name('function', $function->{'schema'}), check_name('function', $function->{'name'}));
}

sub _target ($target) {
    invalid('target', 'must be an object') if ref $target ne 'HASH';
    return (check_name('schema', $target->{'schema'}), check_name('table', $target->{'table'}), check_name('name', $target->{'name'}));
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Trigger - Create, rename, enable/disable and drop triggers

=cut

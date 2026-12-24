package Gagnastjori::Service::DDL::Sequence;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util
    qw(check_name check_optional_name check_comment check_bigint check_bool check_choice qualified literal invalid);
use Gagnastjori::Service::DDL::View;
use Gagnastjori::Service::DDL::Visible qw(visible_schemas);
use Gagnastjori::Service::PgResults    qw(query_checked_p);

# Sequences: CREATE / ALTER / DROP SEQUENCE, COMMENT ON SEQUENCE and the
# actions restart (ALTER SEQUENCE ... RESTART) and setval.
# Target: { "schema": "...", "name": "..." }
#
# Numbers are bigint and travel as strings (see check_bigint). OWNED BY
# takes { "table": "...", "column": "..." } in the schema of the sequence,
# null removes the link (OWNED BY NONE).

my $VIEW       = 'Gagnastjori::Service::DDL::View';
my @DATA_TYPES = qw(smallint integer bigint);

my $SQL_PROPERTIES = <<~'SQL';
  SELECT n.nspname AS schema,
         c.relname AS name,
         pg_catalog.pg_get_userbyid(c.relowner) AS owner,
         pg_catalog.obj_description(c.oid, 'pg_class') AS comment,
         pg_catalog.format_type(s.seqtypid, NULL) AS data_type,
         s.seqstart::text AS start,
         s.seqincrement::text AS increment,
         s.seqmin::text AS minvalue,
         s.seqmax::text AS maxvalue,
         s.seqcache::text AS cache,
         s.seqcycle AS cycle,
         ps.last_value::text AS last_value,
         d.deptype AS dependency,
         t.relname AS owned_by_table,
         a.attname AS owned_by_column
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_catalog.pg_sequence s ON s.seqrelid = c.oid
    LEFT JOIN pg_catalog.pg_sequences ps ON ps.schemaname = n.nspname AND ps.sequencename = c.relname
    LEFT JOIN pg_catalog.pg_depend d
      ON d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass AND d.objid = c.oid
     AND d.refclassid = 'pg_catalog.pg_class'::pg_catalog.regclass AND d.refobjsubid > 0 AND d.deptype IN ('a', 'i')
    LEFT JOIN pg_catalog.pg_class t ON t.oid = d.refobjid
    LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
   WHERE n.nspname = $1 AND c.relname = $2 AND c.relkind = 'S'
  SQL

my $SQL_SCHEMAS = <<~'SQL';
  SELECT ARRAY(SELECT nspname FROM pg_catalog.pg_namespace
                WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
                  AND pg_catalog.has_schema_privilege(oid, 'CREATE')
                ORDER BY 1) AS schemas
  SQL

# Columns a sequence of the schema can belong to (OWNED BY)
my $SQL_COLUMNS = <<~'SQL';
  SELECT c.relname AS table, a.attname AS column
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
   WHERE n.nspname = $1 AND c.relkind IN ('r', 'p', 'f') AND NOT c.relispartition
   ORDER BY c.relname, a.attnum
  SQL

sub transactional ($class, $request = undef) { return 1; }

sub label ($class, $target) {
    return join q{.}, grep { defined } @{$target}{qw(schema name)};
}

sub actions ($class) { return qw(restart setval); }

# The table the sequence belongs to: visible is enough, its rows are not read
# (a malformed one is refused by _owned_by)
sub references ($class, $action, $input, $target) {
    my $owner = $input->{'owned_by'};
    return if ($action ne 'create' && $action ne 'alter') || ref $owner ne 'HASH';
    return {'schema' => $target->{'schema'}, 'name' => $owner->{'table'}, 'type' => 'owning_table'};
}

# { schema, name, data_type?, increment?, minvalue?, maxvalue?, start?, cache?,
#   cycle?, owned_by?, owner?, comment? }
sub create ($class, $dbh, $values) {
    my $schema   = check_name('schema', $values->{'schema'});
    my $sequence = qualified($dbh, $schema, check_name('name', $values->{'name'}));
    my %given    = map { $_ => $values->{$_} } grep { defined $values->{$_} && $values->{$_} ne '' } keys %{$values};
    my @options  = _options($dbh, $schema, \%given);
    my @sql      = ('CREATE SEQUENCE ' . join ' ', $sequence, @options);
    if (defined(my $owner = check_optional_name('owner', $values->{'owner'}))) {
        push @sql, "ALTER SEQUENCE $sequence OWNER TO " . $dbh->quote_identifier($owner);
    }
    my $comment = check_comment('comment', $values->{'comment'});
    push @sql, "COMMENT ON SEQUENCE $sequence IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { data_type?, increment?, minvalue?, maxvalue? (null: type limit),
#            start?, cache?, cycle?, owned_by? (null: none), owner?, comment?,
#            name?, schema? }
sub alter ($class, $dbh, $target, $changes) {
    my ($schema, $name) = $VIEW->target($target);
    my $sequence = qualified($dbh, $schema, $name);
    my @sql;
    my @options = _options($dbh, $schema, $changes);
    push @sql, join ' ', "ALTER SEQUENCE $sequence", @options if @options;
    if (exists $changes->{'owner'}) {
        push @sql, "ALTER SEQUENCE $sequence OWNER TO " . $dbh->quote_identifier(check_name('owner', $changes->{'owner'}));
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON SEQUENCE $sequence IS " . literal($dbh, $comment);
    }
    push @sql, $VIEW->rename_and_move($dbh, 'SEQUENCE', $schema, $name, $changes);
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

sub drop ($class, $dbh, $target, $options) {
    my ($schema, $name) = $VIEW->target($target);
    return ('DROP SEQUENCE ' . qualified($dbh, $schema, $name) . ($options->{'cascade'} ? ' CASCADE' : ''));
}

# restart { value? }: ALTER SEQUENCE ... RESTART [WITH value]
# setval { value, is_called? (default true) }: the next value is value + increment
# (is_called) or value itself
sub action ($class, $dbh, $action, $target, $options) {
    my ($schema, $name) = $VIEW->target($target);
    my $sequence = qualified($dbh, $schema, $name);
    if ($action eq 'restart') {
        my $value = $options->{'value'};
        return ("ALTER SEQUENCE $sequence RESTART" . (defined $value && $value ne '' ? ' WITH ' . check_bigint('value', $value) : ''));
    }
    invalid('action', 'must be restart or setval') if $action ne 'setval';
    my $value     = check_bigint('value', $options->{'value'});
    my $is_called = defined $options->{'is_called'} ? check_bool('is_called', $options->{'is_called'}) : 1;
    return (
        'SELECT pg_catalog.setval(' . $dbh->quote($sequence) . "::pg_catalog.regclass, $value, " . ($is_called ? 'true' : 'false') . ')');
}

sub properties_p ($class, $database, $target, $visible) {
    my ($schema, $name) = $VIEW->target($target);
    return query_checked_p($database, $SQL_PROPERTIES, $schema, $name)->then(sub ($results) {
        my $row = $results->hash;
        Gagnastjori::Exception->throw(404, 'Sequence not found', 'detail' => qq{"$schema"."$name" is not a sequence}) if !$row;
        my $dependency = delete $row->{'dependency'} // '';
        my ($table, $column) = (delete $row->{'owned_by_table'}, delete $row->{'owned_by_column'});
        my $hidden = defined $table && !$visible->({'schema' => $schema, 'object' => $table});
        $row->{'hidden'}   = {'owned_by' => $hidden ? 1 : 0};
        $row->{'owned_by'} = defined $table && !$hidden ? {'table' => $table, 'column' => $column} : undef;
        $row->{'identity'} = $dependency eq 'i'         ? \1                                       : \0;
        $row->{'cycle'}    = $row->{'cycle'}            ? \1                                       : \0;
        return $row;
    });
}

# Choices of the dialogs; with ?schema=... also the columns of its tables
# (candidates for OWNED BY)
sub options_p ($class, $database, $query, $visible) {
    my %options = ('data_types' => [@DATA_TYPES]);
    return query_checked_p($database, $SQL_SCHEMAS)->then(sub ($results) {
        $options{'schemas'} = visible_schemas($results->hash->{'schemas'}, $visible);
        my $schema = check_optional_name('schema', $query->{'schema'}) // return;
        return query_checked_p($database, $SQL_COLUMNS, $schema)->then(sub ($columns) {
            my @shown = grep { $visible->({'schema' => $schema, 'object' => $_->{'table'}}) } @{$columns->hashes->to_array};
            $options{'columns'} = [map { +{'table' => $_->{'table'}, 'column' => $_->{'column'}} } @shown];
        });
    })->then(sub { return \%options; });
}

# Sequence options of a request in the order of CREATE SEQUENCE; for ALTER
# null in minvalue/maxvalue means NO MINVALUE/NO MAXVALUE
sub _options ($dbh, $schema, $input) {
    my @options;
    push @options, 'AS ' . check_choice('data_type', $input->{'data_type'}, @DATA_TYPES) if exists $input->{'data_type'};
    push @options, 'INCREMENT BY ' . _nonzero('increment', $input->{'increment'})        if exists $input->{'increment'};
    for my $limit (qw(minvalue maxvalue)) {
        next if !exists $input->{$limit};
        my $value = $input->{$limit};
        push @options, defined $value && $value ne '' ? uc($limit) . ' ' . check_bigint($limit, $value) : 'NO ' . uc $limit;
    }
    push @options, 'START WITH ' . check_bigint('start', $input->{'start'}) if exists $input->{'start'};
    if (exists $input->{'cache'}) {
        my $cache = check_bigint('cache', $input->{'cache'});
        invalid('cache', 'must be at least 1') if $cache < 1;
        push @options, "CACHE $cache";
    }
    push @options, check_bool('cycle', $input->{'cycle'} // 0) ? 'CYCLE' : 'NO CYCLE' if exists $input->{'cycle'};
    push @options, 'OWNED BY ' . _owned_by($dbh, $schema, $input->{'owned_by'})       if exists $input->{'owned_by'};
    return @options;
}

sub _nonzero ($field, $value) {
    my $number = check_bigint($field, $value);
    invalid($field, 'must not be zero') if $number == 0;
    return $number;
}

# { table, column } → "schema"."table"."column" (same schema as the sequence), null → NONE
sub _owned_by ($dbh, $schema, $owned_by) {
    return 'NONE'                                                  if !defined $owned_by || (!ref $owned_by && $owned_by eq '');
    invalid('owned_by', 'must be an object with table and column') if ref $owned_by ne 'HASH';
    return qualified($dbh, $schema, check_name('owned_by', $owned_by->{'table'})) .
        q{.} . $dbh->quote_identifier(check_name('owned_by', $owned_by->{'column'}));
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Sequence - Create, change, restart and drop sequences

=cut

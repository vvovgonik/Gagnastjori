package Gagnastjori::Service::DDL::Column;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Promise;

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Table;
use Gagnastjori::Service::DDL::Util qw(check_name check_comment check_bool check_choice check_expression qualified literal invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);

# Columns of an existing table: ALTER TABLE ... ADD / ALTER / RENAME / DROP
# COLUMN and COMMENT ON COLUMN.
# Target: { "schema": "...", "table": "...", "name": "..." }
# Types are resolved like for new tables (see Service::DDL::Table).

my @IDENTITY = qw(always by_default);

# Statistics target: -1 = default_statistics_target, 0 = no statistics
my $MIN_STATISTICS = -1;
my $MAX_STATISTICS = 10_000;

# Planner estimates of distinct values (attribute options): -1..0 a share of
# the rows (negated), above 0 a count
my @DISTINCT_OPTIONS = qw(n_distinct n_distinct_inherited);
my $NUMBER           = qr/\A-?(?:\d{1,15}(?:\.\d{0,10})?|\.\d{1,10})\z/x;

my $SQL_PROPERTIES = <<~'SQL';
  SELECT a.attname AS name,
         pg_catalog.format_type(a.atttypid, a.atttypmod) AS type,
         a.attnotnull AS not_null,
         CASE WHEN a.attgenerated = '' THEN pg_catalog.pg_get_expr(d.adbin, d.adrelid) END AS default,
         CASE a.attidentity WHEN 'a' THEN 'always' WHEN 'd' THEN 'by_default' END AS identity,
         CASE WHEN a.attgenerated <> '' THEN pg_catalog.pg_get_expr(d.adbin, d.adrelid) END AS generated,
         pg_catalog.col_description(a.attrelid, a.attnum) AS comment,
         COALESCE(a.attstattarget::int, -1) AS statistics,
         a.attoptions AS options,
         EXISTS (SELECT 1 FROM pg_catalog.pg_index i
                  WHERE i.indrelid = a.attrelid AND i.indisprimary AND a.attnum = ANY (i.indkey)) AS is_primary_key
    FROM pg_catalog.pg_attribute a
    JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
   WHERE n.nspname = $1 AND c.relname = $2 AND a.attname = $3 AND a.attnum > 0 AND NOT a.attisdropped
  SQL

sub transactional ($class, $request = undef) { return 1; }

sub label ($class, $target) {
    return join q{.}, grep { defined } @{$target}{qw(schema table name)};
}

# Resolve the type of a new column or of a type change
sub validate_p ($class, $database, $action, $input, $target = undef) {
    my $needs_type = $action eq 'create' || ($action eq 'alter' && exists $input->{'type'});
    return Mojo::Promise->resolve if !$needs_type;
    return Gagnastjori::Service::DDL::Table->resolve_type_p($database, 'type', $input)->();
}

# { schema, table, name, type, length?, not_null?, default?, identity?, comment? }
sub create ($class, $dbh, $values) {
    my $table  = qualified($dbh, check_name('schema', $values->{'schema'}), check_name('table', $values->{'table'}));
    my $column = $dbh->quote_identifier(check_name('name', $values->{'name'}));
    my $type   = $values->{'_sql_type'} // invalid('type', 'is not a known type');

    my $sql = "ALTER TABLE $table ADD COLUMN $column $type";
    if (_given($values->{'identity'})) {
        my $identity = check_choice('identity', $values->{'identity'}, @IDENTITY);
        invalid('default', 'cannot be combined with identity') if _given($values->{'default'});
        $sql .= ' GENERATED ' . ($identity eq 'always' ? 'ALWAYS' : 'BY DEFAULT') . ' AS IDENTITY';
    }
    $sql .= ' NOT NULL' if _flag('not_null', $values->{'not_null'});

    # In parentheses: what follows a bare default is read as a column
    # constraint, e.g. a foreign key nobody checked (#18)
    $sql .= ' DEFAULT (' . check_expression('default', $values->{'default'}) . ')' if _given($values->{'default'});

    my @sql     = ($sql);
    my $comment = check_comment('comment', $values->{'comment'});
    push @sql, "COMMENT ON COLUMN $table.$column IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { type? (+ using?), not_null?, default? (null/"" drops it), comment?, name?,
#            statistics? (-1..10000), n_distinct?, n_distinct_inherited? (null/"" resets) }
sub alter ($class, $dbh, $target, $changes) {
    my ($table, $column, $name) = _target($dbh, $target);
    my @sql;
    if (exists $changes->{'statistics'}) {
        my $target_value = $changes->{'statistics'};
        invalid('statistics', "must be a whole number from $MIN_STATISTICS to $MAX_STATISTICS")
            if !defined $target_value          ||
            ref $target_value                  ||
            $target_value !~ m/\A-?\d{1,5}\z/x ||
            $target_value < $MIN_STATISTICS    ||
            $target_value > $MAX_STATISTICS;
        push @sql, "ALTER TABLE $table ALTER COLUMN $column SET STATISTICS " . ($target_value + 0);
    }
    my (@assignments, @reset);
    for my $option (grep { exists $changes->{$_} } @DISTINCT_OPTIONS) {
        my $value = $changes->{$option};
        if (!_given($value)) {
            push @reset, $option;
            next;
        }
        invalid($option, 'must be a number of at least -1 (-1..0: share of the rows, above 0: count)')
            if ref $value || "$value" !~ $NUMBER || $value < -1;
        push @assignments, "$option = " . (0 + $value);
    }
    push @sql, "ALTER TABLE $table ALTER COLUMN $column SET (" . join(', ', @assignments) . ')' if @assignments;
    push @sql, "ALTER TABLE $table ALTER COLUMN $column RESET (" . join(', ', @reset) . ')'     if @reset;
    if (exists $changes->{'type'}) {
        my $type = $changes->{'_sql_type'} // invalid('type', 'is not a known type');
        my $sql  = "ALTER TABLE $table ALTER COLUMN $column TYPE $type";
        $sql .= ' USING ' . check_expression('using', $changes->{'using'}) if _given($changes->{'using'});
        push @sql, $sql;
    }
    if (exists $changes->{'not_null'}) {
        push @sql,
            "ALTER TABLE $table ALTER COLUMN $column " . (check_bool('not_null', $changes->{'not_null'}) ? 'SET' : 'DROP') . ' NOT NULL';
    }
    if (exists $changes->{'default'}) {
        push @sql,
            _given($changes->{'default'}) ?
            "ALTER TABLE $table ALTER COLUMN $column SET DEFAULT " . check_expression('default', $changes->{'default'}) :
            "ALTER TABLE $table ALTER COLUMN $column DROP DEFAULT";
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON COLUMN $table.$column IS " . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        push @sql, "ALTER TABLE $table RENAME COLUMN $column TO " . $dbh->quote_identifier($new_name) if $new_name ne $name;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

sub drop ($class, $dbh, $target, $options) {
    my ($table, $column) = _target($dbh, $target);
    return ("ALTER TABLE $table DROP COLUMN $column" . ($options->{'cascade'} ? ' CASCADE' : ''));
}

sub properties_p ($class, $database, $target, $visible) {
    my @names = map { check_name($_, ref $target eq 'HASH' ? $target->{$_} : undef) } qw(schema table name);
    return query_checked_p($database, $SQL_PROPERTIES, @names)->then(sub ($results) {
        my $row = $results->hash or
            Gagnastjori::Exception->throw(404, 'Column not found', 'detail' => qq{"$names[0]"."$names[1]"."$names[2]" does not exist});
        $row->{$_} = $row->{$_} ? \1 : \0 for qw(not_null is_primary_key);
        my %options = map { split m/=/x, $_, 2 } @{delete $row->{'options'} // []};
        $row->{$_} = defined $options{$_} ? $options{$_} + 0 : undef for @DISTINCT_OPTIONS;
        $row->{'statistics'} += 0;
        return $row;
    });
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

Gagnastjori::Service::DDL::Column - Add, change, rename and drop table columns

=cut

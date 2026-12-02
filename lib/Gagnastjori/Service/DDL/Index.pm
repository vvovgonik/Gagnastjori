package Gagnastjori::Service::DDL::Index;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util
    qw(check_name check_optional_name check_comment check_bool check_choice check_expression qualified literal invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);

# Indexes: CREATE / ALTER / REINDEX / DROP INDEX and COMMENT ON INDEX.
# Target: { "schema": "...", "name": "..." } (indexes live in the schema of
# their table). CONCURRENTLY cannot run in a transaction.

my @METHODS = qw(btree hash gin gist spgist brin);

my $SQL_PROPERTIES = <<~'SQL';
  SELECT ic.relname AS name,
         n.nspname AS schema,
         tc.relname AS table,
         pg_catalog.pg_get_indexdef(ic.oid) AS definition,
         am.amname AS method,
         x.indisunique AS is_unique,
         x.indisprimary AS is_primary,
         x.indisvalid AS is_valid,
         (NOT x.indisvalid AND ic.relname ~ '_cc(new|old)[0-9]*$') AS is_leftover,
         x.indisclustered AS is_clustered,
         t.spcname AS tablespace,
         pg_catalog.pg_relation_size(ic.oid) AS size_bytes,
         pg_catalog.obj_description(ic.oid, 'pg_class') AS comment,
         (SELECT con.conname FROM pg_catalog.pg_constraint con WHERE con.conindid = ic.oid AND con.contype IN ('p', 'u', 'x')) AS constraint
    FROM pg_catalog.pg_class ic
    JOIN pg_catalog.pg_namespace n ON n.oid = ic.relnamespace
    JOIN pg_catalog.pg_index x ON x.indexrelid = ic.oid
    JOIN pg_catalog.pg_class tc ON tc.oid = x.indrelid
    JOIN pg_catalog.pg_am am ON am.oid = ic.relam
    LEFT JOIN pg_catalog.pg_tablespace t ON t.oid = ic.reltablespace
   WHERE n.nspname = $1 AND ic.relname = $2 AND ic.relkind IN ('i', 'I')
  SQL

my $SQL_OPTIONS = 'SELECT ARRAY(SELECT spcname FROM pg_catalog.pg_tablespace ORDER BY 1) AS tablespaces';

# CREATE/DROP/REINDEX ... CONCURRENTLY must not run inside a transaction
sub transactional ($class, $request = undef) {
    my ($action, $json) = @{$request // {}}{qw(action request)};
    $json //= {};
    my $concurrently =
        $action eq 'create'  ? ($json->{'values'} // {})->{'concurrently'} :
        $action eq 'drop'    ? $json->{'concurrently'} :
        $action eq 'reindex' ? ($json->{'options'} // {})->{'concurrently'} :
        0;
    return $concurrently ? 0 : 1;
}

sub label ($class, $target) {
    return join q{.}, grep { defined } @{$target}{qw(schema name)};
}

sub actions ($class) { return qw(reindex cluster_on without_cluster); }

# { schema, table, name?, unique?, method?, keys: [{column | expression, order?, nulls?}],
#   include?: [columns], where?, tablespace?, concurrently?, comment? }
sub create ($class, $dbh, $values) {
    my $schema = check_name('schema', $values->{'schema'});
    my $table  = qualified($dbh, $schema, check_name('table', $values->{'table'}));
    my $name   = check_optional_name('name', $values->{'name'});
    my $method = _given($values->{'method'}) ? check_choice('method', $values->{'method'}, @METHODS) : 'btree';

    my $keys = $values->{'keys'};
    invalid('keys', 'is required') if ref $keys ne 'ARRAY' || !@{$keys};
    my @keys;
    for my $index (0 .. $#{$keys}) {
        my $key = $keys->[$index];
        invalid("keys.$index", 'must be an object') if ref $key ne 'HASH';
        my $sql =
            _given($key->{'expression'}) ? '(' . check_expression("keys.$index.expression", $key->{'expression'}) . ')' :
            $dbh->quote_identifier(check_name("keys.$index.column", $key->{'column'}));
        $sql .= q{ } . uc check_choice("keys.$index.order", $key->{'order'}, qw(asc desc))        if _given($key->{'order'});
        $sql .= ' NULLS ' . uc check_choice("keys.$index.nulls", $key->{'nulls'}, qw(first last)) if _given($key->{'nulls'});
        push @keys, $sql;
    }

    my $sql = 'CREATE ' . (_flag('unique', $values->{'unique'}) ? 'UNIQUE ' : '') . 'INDEX ';
    $sql .= 'CONCURRENTLY '                      if _flag('concurrently', $values->{'concurrently'});
    $sql .= $dbh->quote_identifier($name) . q{ } if defined $name;
    $sql .= "ON $table USING $method (" . join(', ', @keys) . ')';
    if (_given($values->{'include'})) {
        my $include = $values->{'include'};
        invalid('include', 'must be a list') if ref $include ne 'ARRAY';
        my $index = 0;
        $sql .= ' INCLUDE (' . join(', ', map { $dbh->quote_identifier(check_name('include.' . $index++, $_)) } @{$include}) . ')'
            if @{$include};
    }
    if (defined(my $tablespace = check_optional_name('tablespace', $values->{'tablespace'}))) {
        $sql .= ' TABLESPACE ' . $dbh->quote_identifier($tablespace);
    }
    $sql .= ' WHERE ' . check_expression('where', $values->{'where'}) if _given($values->{'where'});

    my @sql     = ($sql);
    my $comment = check_comment('comment', $values->{'comment'});
    if (defined $comment && $comment ne '') {
        invalid('name', 'is required for a comment') if !defined $name;
        push @sql, 'COMMENT ON INDEX ' . qualified($dbh, $schema, $name) . ' IS ' . $dbh->quote($comment);
    }
    return @sql;
}

# changes: { name?, tablespace?, comment? }
sub alter ($class, $dbh, $target, $changes) {
    my ($index, $schema, $name) = _target($dbh, $target);
    my @sql;
    if (exists $changes->{'tablespace'}) {
        push @sql, "ALTER INDEX $index SET TABLESPACE " . $dbh->quote_identifier(check_name('tablespace', $changes->{'tablespace'}));
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON INDEX $index IS " . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        push @sql, "ALTER INDEX $index RENAME TO " . $dbh->quote_identifier($new_name) if $new_name ne $name;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

# options: { cascade?, concurrently? } - PostgreSQL allows only one of them
sub drop ($class, $dbh, $target, $options) {
    my ($index) = _target($dbh, $target);
    invalid('concurrently', 'cannot be combined with CASCADE') if $options->{'concurrently'} && $options->{'cascade'};
    return ('DROP INDEX ' . ($options->{'concurrently'} ? 'CONCURRENTLY ' : '') . $index . ($options->{'cascade'} ? ' CASCADE' : ''));
}

# reindex { concurrently? }
# cluster_on: the index becomes the table's clustering index (CLUSTER /
# REPACK USING INDEX without a name use it); without_cluster removes it.
# Both need the table: { schema, name, table }
sub action ($class, $dbh, $action, $target, $options) {
    check_choice('action', $action, $class->actions);
    my ($index, $schema, $name) = _target($dbh, $target);
    if ($action ne 'reindex') {
        my $table = qualified($dbh, $schema, check_name('table', $target->{'table'}));
        return ("ALTER TABLE $table CLUSTER ON " . $dbh->quote_identifier($name)) if $action eq 'cluster_on';
        return ("ALTER TABLE $table SET WITHOUT CLUSTER");
    }
    return ('REINDEX INDEX ' . (_flag('concurrently', $options->{'concurrently'}) ? 'CONCURRENTLY ' : '') . $index);
}

sub properties_p ($class, $database, $target) {
    my @names = map { check_name($_, ref $target eq 'HASH' ? $target->{$_} : undef) } qw(schema name);
    return query_checked_p($database, $SQL_PROPERTIES, @names)->then(sub ($results) {
        my $row = $results->hash or
            Gagnastjori::Exception->throw(404, 'Index not found', 'detail' => qq{"$names[0]"."$names[1]" does not exist});
        $row->{$_} = $row->{$_} ? \1 : \0 for qw(is_unique is_primary is_valid is_leftover is_clustered);
        $row->{'size_bytes'} += 0;
        return $row;
    });
}

sub options_p ($class, $database, $query = {}) {
    return query_checked_p($database, $SQL_OPTIONS)->then(sub ($results) {
        return {'methods' => [@METHODS], 'tablespaces' => $results->hash->{'tablespaces'}};
    });
}

sub _target ($dbh, $target) {
    invalid('target', 'must be an object') if ref $target ne 'HASH';
    my $schema = check_name('schema', $target->{'schema'});
    my $name   = check_name('name',   $target->{'name'});
    return (qualified($dbh, $schema, $name), $schema, $name);
}

sub _given ($value) { return defined $value && (ref $value || $value ne ''); }

sub _flag ($field, $value) { return _given($value) ? check_bool($field, $value) : 0; }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Index - Create, change, rebuild and drop indexes

=cut

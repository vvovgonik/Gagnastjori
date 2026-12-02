package Gagnastjori::Service::AI::Suggestion;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter   qw(import);
use Mojo::JSON qw(true false);

use Gagnastjori::Service::SQLScript qw(split_statements);

our @EXPORT_OK = qw(sql_blocks optimize_suggestions parse_create_index relation_suggestions parse_foreign_key);

# Answers of the task "optimize": the improved statement and the index
# suggestions (CREATE INDEX), each parsed into the fields of the index dialog
# (public/js/structure.js) where the dialog can express it.
#
# Answers of the task "relations": foreign key suggestions (ALTER TABLE ...
# ADD ... FOREIGN KEY), parsed into the fields of the constraint DDL
# (Service::DDL::Constraint); checked against the database by
# Service::AI::Relations.

# Fenced blocks marked sql (or unmarked), in order
sub sql_blocks ($text) {
    return () if !defined $text;
    my @blocks;
    for my $match ($text =~ m/```[ \t]*(?:sql)?[ \t]*\r?\n(.*?)```/igxs) {
        my $block = $match =~ s/\A\s+|\s+\z//gxr;
        push @blocks, $block if length $block;
    }
    return @blocks;
}

# { sql: improved statement or undef, indexes: [parse_create_index ...] }
sub optimize_suggestions ($text) {
    my @statements = map  { split_statements($_) } sql_blocks($text);
    my @indexes    = grep { _creates_index($_) } @statements;
    my ($improved) = grep { !_creates_index($_) } @statements;
    return {
        'sql'     => $improved ? _trim($improved->{'sql'}) : undef,
        'indexes' => [map { parse_create_index($_->{'sql'}) // _unparsed($_->{'sql'}) } @indexes],
    };
}

# A CREATE INDEX the parser does not understand: only to be copied
sub _unparsed ($sql) {
    my ($text, $reason) = _statement($sql);
    return {'sql' => $text, (defined $reason ? ('reason' => $reason) : ()), 'dialog' => false, 'unsupported' => ['syntax']};
}

# The statement without the comment lines in front and its final semicolon,
# and the text of those comments (the reason of a suggestion) or undef
sub _statement ($sql) {
    my $text   = _trim($sql =~ s/;\s*\z//xr);
    my ($lead) = $text =~ m/\A((?:\s*--[^\n]*\n)*)/x;
    my @reason = grep { length } map { _trim($_) } $lead =~ m/^\s*--[ \t]*(.*?)[ \t]*$/mgx;
    return (_trim(substr $text, length $lead), @reason ? join(q{ }, @reason) : undef);
}

sub _creates_index ($statement) {
    my @words = @{$statement->{'words'}};
    return ($words[0] // q{}) eq 'CREATE' &&
        (($words[1] // q{}) eq 'INDEX' || (($words[1] // q{}) eq 'UNIQUE' && ($words[2] // q{}) eq 'INDEX'));
}

# Tokens of SQL: [type, text, start, end]; comments are left out
my @TOKEN_TYPES = (
    ['comment', qr{--[^\n]*|/\*.*?\*/}xs],
    ['quoted',  qr{"(?:[^"]|"")*"}x],
    ['string',  qr{(?:[EeNnBbXx]|[Uu]&)?'(?:[^']|'')*'}x],
    ['dollar',  qr{\$(?:[[:alpha:]_][[:alnum:]_]*)?\$}x],
    ['param',   qr{\$\d+}x],
    ['word',    qr{[[:alpha:]_][[:alnum:]_\$]*}x],
    ['number',  qr{\d+(?:\.\d+)?(?:[eE][+-]?\d+)?}x],
    ['punct',   qr{[(),.;\[\]]}x],
    ['op',      qr{[^\s\w(),.;\[\]"'\$]+}x],
);

sub _tokens ($sql) {
    my @tokens;
    pos($sql) = 0;
TOKEN: while (pos($sql) < length $sql) {
        $sql =~ m/\G\s*/gcx;
        my $start = pos $sql;
        for my $token_type (@TOKEN_TYPES) {
            my ($type, $pattern) = @{$token_type};
            next       if $sql !~ m/\G$pattern/gcx;
            next TOKEN if $type eq 'comment';
            my $text = substr $sql, $start, pos($sql) - $start;
            if ($type eq 'dollar') { # dollar-quoted string up to the same tag
                my $after = index $sql, $text, pos $sql;
                pos($sql) = $after < 0 ? length $sql : $after + length $text;
                ($type, $text) = ('string', substr $sql, $start, pos($sql) - $start);
            }
            push @tokens, [$type, $text, $start, pos $sql];
            next TOKEN;
        }
        last;
    }
    return \@tokens;
}

# Index of the parenthesis closing the one at $open (or undef)
sub _closing ($tokens, $open) {
    my $depth = 0;
    for my $i ($open .. $#{$tokens}) {
        next      if $tokens->[$i][0] ne 'punct';
        $depth++  if $tokens->[$i][1] eq '(';
        $depth--  if $tokens->[$i][1] eq ')';
        return $i if $depth == 0;
    }
    return;
}

# Lists of tokens between $from and $to, split at top-level commas
sub _split_commas ($tokens, $from, $to) {
    my @parts = ([]);
    my $depth = 0;
    for my $token (@{$tokens}[$from .. $to]) {
        if ($token->[0] eq 'punct') {
            $depth++ if $token->[1] eq '(';
            $depth-- if $token->[1] eq ')';
            if ($token->[1] eq q{,} && $depth == 0) { push @parts, []; next; }
        }
        push @{$parts[-1]}, $token;
    }
    return grep { @{$_} } @parts;
}

sub _name ($token) {
    return                                          if !$token;
    return lc $token->[1]                           if $token->[0] eq 'word';
    return substr($token->[1], 1, -1) =~ s/""/"/grx if $token->[0] eq 'quoted';
    return;
}

sub _is ($token, @words) {
    return $token && $token->[0] eq 'word' && grep { uc $token->[1] eq $_ } @words;
}

sub _is_punct ($token, $char) {
    return $token && $token->[0] eq 'punct' && $token->[1] eq $char;
}

sub _trim ($text) {
    return $text =~ s/\A\s+|\s+\z//gxr;
}

# Column name as one line of the dialog's key list (quoted unless plain)
sub _key_name ($name) {
    return $name =~ m/\A[a-z_][a-z0-9_\$]*\z/x ? $name : q{"} . ($name =~ s/"/""/grx) . q{"};
}

# CREATE INDEX statement → { sql, reason?, name?, schema?, table, unique,
# concurrently, method?, keys: [{column}|{expression}, order?, nulls?],
# key_lines: [...], include: [...], where?, tablespace?, dialog, unsupported:
# [...] } - dialog is false when the index dialog cannot express it (operator
# classes, collations, storage parameters, ...); undef if it is not
# CREATE INDEX at all
sub parse_create_index ($sql) {
    my ($text, $reason) = _statement($sql);
    my $tokens   = _tokens($text);
    my $i        = 0;
    my $token_at = sub ($offset = 0) { $tokens->[$i + $offset]; };
    my %index    = ('sql' => $text, 'unique' => false, 'concurrently' => false, 'include' => [], 'unsupported' => []);
    $index{'reason'} = $reason if defined $reason;
    my $unsupported = sub ($what) { push @{$index{'unsupported'}}, $what; };

    return if !_is($token_at->(), 'CREATE');
    $i++;
    if (_is($token_at->(), 'UNIQUE')) { $index{'unique'} = true; $i++; }
    return if !_is($token_at->(), 'INDEX');
    $i++;
    if (_is($token_at->(), 'CONCURRENTLY')) { $index{'concurrently'} = true; $i++; }
    if (_is($token_at->(), 'IF') && _is($token_at->(1), 'NOT') && _is($token_at->(2), 'EXISTS')) {
        $index{'if_not_exists'} = true;
        $i += 3;
    }

    if (!_is($token_at->(), 'ON')) {
        $index{'name'} = _name($token_at->()) // return;
        $i++;
    }
    return if !_is($token_at->(), 'ON');
    $i++;
    if (_is($token_at->(), 'ONLY')) { $unsupported->('ONLY'); $i++; }
    my $first = _name($token_at->()) // return;
    $i++;
    if (_is_punct($token_at->(), q{.})) {
        $index{'schema'} = $first;
        $index{'table'}  = _name($token_at->(1)) // return;
        $i += 2;
    } else {
        $index{'table'} = $first;
    }
    if (_is($token_at->(), 'USING')) {
        $index{'method'} = _name($token_at->(1)) // return;
        $i += 2;
    }
    return if !_is_punct($token_at->(), '(');
    my $keys_end = _closing($tokens, $i) // return;
    my @keys     = map { scalar _key($text, $_, $unsupported) } _split_commas($tokens, $i + 1, $keys_end - 1);
    return if !@keys || grep { !defined } @keys;
    $index{'keys'} = \@keys;
    $i = $keys_end + 1;

    while ($token_at->()) {
        if (_is($token_at->(), 'INCLUDE') && _is_punct($token_at->(1), '(')) {
            my $end     = _closing($tokens, $i + 1) // return;
            my @columns = map { @{$_} == 1 ? scalar _name($_->[0]) : undef } _split_commas($tokens, $i + 2, $end - 1);
            return if grep { !defined } @columns;
            $index{'include'} = \@columns;
            $i = $end + 1;
            next;
        }
        if (_is($token_at->(), 'NULLS')) {
            my $not = _is($token_at->(1), 'NOT');
            $unsupported->('NULLS ' . ($not ? 'NOT ' : q{}) . 'DISTINCT');
            $i += $not ? 3 : 2;
            next;
        }
        if (_is($token_at->(), 'WITH') && _is_punct($token_at->(1), '(')) {
            $unsupported->('WITH (...)');
            $i = (_closing($tokens, $i + 1) // return) + 1;
            next;
        }
        if (_is($token_at->(), 'TABLESPACE')) {
            $index{'tablespace'} = _name($token_at->(1)) // return;
            $i += 2;
            next;
        }
        return if !_is($token_at->(), 'WHERE') || !$token_at->(1);
        $index{'where'} = _trim(substr $text, $token_at->(1)[2]);
        last;
    }

    $index{'key_lines'} = [map { _key_line($_) } @keys];
    $index{'dialog'}    = @{$index{'unsupported'}} ? false : true;
    return \%index;
}

# One key: column, (expression) or function call, then ASC/DESC and NULLS
# FIRST/LAST; collations and operator classes are noted as unsupported
sub _key ($text, $tokens, $unsupported) {
    my @tokens = @{$tokens};
    my %key;
    if (@tokens >= 2 && _is($tokens[-2], 'NULLS') && _is($tokens[-1], 'FIRST', 'LAST')) {
        $key{'nulls'} = lc $tokens[-1][1];
        splice @tokens, -2;
    }
    if (@tokens && _is($tokens[-1], 'ASC', 'DESC')) {
        $key{'order'} = lc $tokens[-1][1];
        splice @tokens, -1;
    }
    return if !@tokens;

    # Where the key itself ends: a column, a parenthesized expression or a function call
    my $end;
    if (_is_punct($tokens[0], '(')) {
        $end = _closing(\@tokens, 0) // return;
        $key{'expression'} = _trim(substr $text, $tokens[0][3], $tokens[$end][2] - $tokens[0][3]);
    } elsif (@tokens > 1 && _is_punct($tokens[1], '(') && defined _name($tokens[0])) {
        $end = _closing(\@tokens, 1) // return;
        $key{'expression'} = substr $text, $tokens[0][2], $tokens[$end][3] - $tokens[0][2];
    } else {
        $end = 0;
        $key{'column'} = _name($tokens[0]) // return;
    }
    if ($end < $#tokens) {
        $unsupported->(_is($tokens[$end + 1], 'COLLATE') ? 'COLLATE' : 'operator class');
        $key{'extra'} = substr $text, $tokens[$end + 1][2], $tokens[-1][3] - $tokens[$end + 1][2];
    }
    return \%key;
}

sub _key_line ($key) {
    my $line = defined $key->{'expression'} ? "($key->{'expression'})" : _key_name($key->{'column'});
    $line .= " $key->{'extra'}"             if defined $key->{'extra'};
    $line .= q{ } . uc $key->{'order'}      if $key->{'order'};
    $line .= ' NULLS ' . uc $key->{'nulls'} if $key->{'nulls'};
    return $line;
}

# [parse_foreign_key ...] of all ALTER TABLE statements in the SQL blocks;
# those the parser does not understand as { sql, reason?, problem: syntax },
# other ALTER TABLE statements with problem not_foreign_key
sub relation_suggestions ($text) {
    my @statements = grep { ($_->{'words'}[0] // q{}) eq 'ALTER' } map { split_statements($_) } sql_blocks($text);
    return [map { parse_foreign_key($_->{'sql'}) // _unparsed_key($_->{'sql'}) } @statements];
}

sub _unparsed_key ($sql) {
    my ($text, $reason) = _statement($sql);
    my $problem = $text =~ m/\bFOREIGN\s+KEY\b/ix ? 'syntax' : 'not_foreign_key';
    return {'sql' => $text, (defined $reason ? ('reason' => $reason) : ()), 'problem' => $problem};
}

my %REFERENTIAL_ACTION = ('NO' => 'no_action', 'RESTRICT' => 'restrict', 'CASCADE' => 'cascade', 'SET' => undef);

# ALTER TABLE [ONLY] [IF EXISTS] table ADD [CONSTRAINT name] FOREIGN KEY
# (columns) REFERENCES table [(columns)] [ON DELETE|UPDATE action]
# [NOT VALID] [DEFERRABLE ...] → { sql, reason?, name?, schema?, table,
# columns, target_schema?, target_table, target_columns (empty: the primary
# key), on_delete?, on_update?, not_valid, deferrable } or undef
sub parse_foreign_key ($sql) {
    my ($text, $reason) = _statement($sql);
    my $tokens   = _tokens($text);
    my $i        = 0;
    my $token_at = sub ($offset = 0) { $tokens->[$i + $offset]; };
    my %key      = ('sql' => $text, 'not_valid' => false, 'deferrable' => false);
    $key{'reason'} = $reason if defined $reason;

    return if !_is($token_at->(), 'ALTER') || !_is($token_at->(1), 'TABLE');
    $i += 2;
    $i++ if _is($token_at->(), 'ONLY');
    $i += 2 if _is($token_at->(), 'IF') && _is($token_at->(1), 'EXISTS');
    my ($schema, $table, $after_table) = _qualified($tokens, $i);
    return if !defined $table;
    @key{qw(schema table)} = ($schema, $table);
    $i = $after_table;
    return if !_is($token_at->(), 'ADD');
    $i++;

    if (_is($token_at->(), 'CONSTRAINT')) {
        $key{'name'} = _name($token_at->(1)) // return;
        $i += 2;
    }
    return if !_is($token_at->(), 'FOREIGN') || !_is($token_at->(1), 'KEY');
    $i += 2;
    my ($columns, $after_columns) = _column_list($tokens, $i);
    return if !$columns;
    $key{'columns'} = $columns;
    $i = $after_columns;
    return if !_is($token_at->(), 'REFERENCES');
    my ($target_schema, $target_table, $after_target) = _qualified($tokens, $i + 1);
    return if !defined $target_table;
    @key{qw(target_schema target_table)} = ($target_schema, $target_table);
    $i                                   = $after_target;
    $key{'target_columns'}               = [];

    if (_is_punct($token_at->(), '(')) {
        my ($target_columns, $after) = _column_list($tokens, $i);
        return if !$target_columns;
        $key{'target_columns'} = $target_columns;
        $i = $after;
    }
    while ($token_at->()) {
        if (_is($token_at->(), 'ON') && _is($token_at->(1), 'DELETE', 'UPDATE')) {
            my $event  = lc $token_at->(1)[1];
            my $action = _referential_action($tokens, $i + 2) // return;
            $key{"on_$event"} = $action->[0];
            $i = $action->[1];
            next;
        }
        if (_is($token_at->(), 'NOT') && _is($token_at->(1), 'VALID')) {
            $key{'not_valid'} = true;
            $i += 2;
            next;
        }
        if (_is($token_at->(), 'MATCH') && _is($token_at->(1), 'SIMPLE')) {
            $i += 2;
            next;
        }
        if (_is($token_at->(), 'NOT') && _is($token_at->(1), 'DEFERRABLE')) {
            $i += 2;
            next;
        }
        if (_is($token_at->(), 'DEFERRABLE')) {
            $key{'deferrable'} = true;
            $i++;
            next;
        }
        return if !_is($token_at->(), 'INITIALLY') || !_is($token_at->(1), 'DEFERRED', 'IMMEDIATE');
        $key{'initially_deferred'} = _is($token_at->(1), 'DEFERRED') ? true : false;
        $i += 2;
    }
    return \%key;
}

# [schema, name, index after the name] of a (qualified) table name at $i
sub _qualified ($tokens, $i) {
    my $first = _name($tokens->[$i]) // return;
    return (undef, $first, $i + 1) if !_is_punct($tokens->[$i + 1], q{.});
    my $table = _name($tokens->[$i + 2]) // return;
    return ($first, $table, $i + 3);
}

# [[names], index after the closing parenthesis] of a column list at $i
sub _column_list ($tokens, $i) {
    return if !_is_punct($tokens->[$i], '(');
    my $end   = _closing($tokens, $i) // return;
    my @parts = _split_commas($tokens, $i + 1, $end - 1);
    my @names = map { @{$_} == 1 ? scalar _name($_->[0]) : undef } @parts;
    return if !@names || grep { !defined } @names;
    return (\@names, $end + 1);
}

# [action of the constraint DDL, index after it] at $i
sub _referential_action ($tokens, $i) {
    my $word = $tokens->[$i] && $tokens->[$i][0] eq 'word' ? uc $tokens->[$i][1] : return;
    return ['no_action',   $i + 2] if $word eq 'NO'  && _is($tokens->[$i + 1], 'ACTION');
    return ['set_null',    $i + 2] if $word eq 'SET' && _is($tokens->[$i + 1], 'NULL');
    return ['set_default', $i + 2] if $word eq 'SET' && _is($tokens->[$i + 1], 'DEFAULT');
    return [$REFERENTIAL_ACTION{$word}, $i + 1] if defined $REFERENTIAL_ACTION{$word};
    return;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::AI::Suggestion - Improved statement and index suggestions of an "optimize" answer

=cut

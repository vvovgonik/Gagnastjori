package Gagnastjori::Service::SQLScript;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

our @EXPORT_OK = qw(sql_lexer split_statements statement_at statement_number redact_passwords);

# What a masked password literal looks like
my $MASK = q{'***'};

# Passwords inside string literals: libpq connection strings
# (password=..., also quoted '' inside the SQL literal) and URIs (user:pw@)
my $CONNINFO_PASSWORD = qr/(\b(?:pg)?password\s*=\s*)(?:''(?:[^']|'(?!'))*''|[^\s']+)/ix;
my $URI_PASSWORD      = qr{(://[^:/@\s']*:)[^@/\s']+@}x;

# Statements whose rows can be read through a cursor (and therefore limited).
my %QUERY_START = map { $_ => 1 } qw(SELECT WITH VALUES TABLE);

# Keywords that make a query unsuitable for DECLARE CURSOR: data-modifying
# CTEs and SELECT ... INTO.
my %NOT_CURSORABLE = map { $_ => 1 } qw(INSERT UPDATE DELETE MERGE INTO);

my $LEADING_WORDS = 4;

# Character classes of PostgreSQL's lexer (src/backend/parser/scan.l), which
# reads UTF-8 bytes: every byte of a non-ASCII character may be part of a
# name, also of a dollar quote's tag. White space is ASCII only.
my $NAME_START   = qr/[A-Za-z_\x80-\xff]/x;
my $WORD         = qr/$NAME_START[A-Za-z0-9_\$\x80-\xff]*/x;
my $DOLLAR_TAG   = qr/\$(?:$NAME_START[A-Za-z0-9_\x80-\xff]*)?\$/x;
my $SPACE        = qr/[\x20\t\n\r\f\x0b]+/x;
my $LINE_COMMENT = qr/--[^\n\r]*/x;

# Lexer following PostgreSQL's rules with standard_conforming_strings = on
# (ConnMgr sees to that). Checks that must hold on the server - one statement,
# one expression - depend on it: a semicolon that looks quoted here but is not
# for PostgreSQL starts another statement, and DBD::Pg sends them all.
#
# Returns an iterator; each call returns the next token as
#   (type, text, offset, closed)
# or nothing at the end. The texts of all tokens make up the SQL. Types:
#   space, comment
#   string    '...', E'...', U&'...' (prefix included), with the parts
#             continued on following lines
#   dollar    $tag$...$tag$
#   name      "..."
#   word      keyword or unquoted name
#   char      a run of digits, or any other single character
# closed is false for a comment or quote that does not end.
sub sql_lexer ($sql) {
    utf8::encode($sql);      # bytes: character positions of a long text are slow
    my $len    = length $sql;
    my $offset = 0;          # in characters
    pos($sql) = 0;
    return sub {
        my $start = pos $sql;
        return if $start >= $len;
        my ($type, $closed) = _scan_token(\$sql);
        pos($sql) = $len if !$closed;
        my $text = substr $sql, $start, pos($sql) - $start;
        utf8::decode($text);
        my @token = ($type, $text, $offset, $closed);
        $offset += length $text;
        return @token;
    };
}

# Split a SQL script into statements (at semicolons outside of comments,
# quotes and SQL-standard function bodies, BEGIN ATOMIC ... END).
#
# Returns a list of hashes:
#   sql       - statement text without the terminating semicolon
#   offset    - 0-based character offset of sql within the script
#   keyword   - first keyword, upper case (e.g. SELECT, INSERT, CREATE)
#   words     - the first four words outside literals, upper case
#               (e.g. CREATE OR REPLACE FUNCTION)
#   is_query  - true if the statement can be run through a cursor
# Statements consisting only of whitespace and comments are skipped.
sub split_statements ($script) {
    my @statements;
    my $start = 0;
    my $sql   = '';    # text since $start
    my @words;         # keywords of the current statement (upper case)
    my $atomic   = 0;  # nesting inside BEGIN ATOMIC ... END
    my $parens   = 0;
    my $previous = ''; # word or character before the current token

    my $finish = sub ($next_start) {
        push @statements, _describe($sql, $start, \@words) if @words;
        @words    = ();
        $atomic   = $parens = 0;
        $previous = $sql    = '';
        $start    = $next_start;
    };

    my $next_token = sql_lexer($script);
    while (my ($type, $text, $offset) = $next_token->()) {
        if ($text eq ';' && !$atomic) {
            $finish->($offset + 1);
            next;
        }
        $sql .= $text;
        next if $type eq 'space' || $type eq 'comment';
        if ($type eq 'word') {
            my $word = _upper($text);
            $atomic = _atomic_depth($atomic, $word, $previous, \@words) if $parens == 0;
            push @words, $word;
            $previous = $word;
            next;
        }
        push @words, 'DOLLAR_QUOTED' if !@words && $type eq 'dollar';
        push @words, $text           if !@words && $text eq '(';
        $parens++ if $text eq '(';
        $parens-- if $text eq ')';
        $previous = $type eq 'char' ? $text : '';
    }
    $finish->(length $script);
    return @statements;
}

# The statement of a script at a 0-based character offset (e.g. the cursor
# of an editor): the one whose text (from its first non-blank character up to
# and including its semicolon) contains the offset; between statements the
# one before, before the first statement the first. Returns the statement of
# split_statements with leading blanks removed (offset adjusted) plus
# number (1-based) and count, or undef for a script without statements.
sub statement_at ($script, $cursor) {
    my @statements = split_statements($script);
    return if !@statements;
    my $chosen = 0;
    for my $index (0 .. $#statements) {
        my ($blank) = $statements[$index]{'sql'} =~ m/\A(\s*)/x;
        last if $statements[$index]{'offset'} + length $blank > $cursor;
        $chosen = $index;
    }
    return _trimmed(\@statements, $chosen);
}

# The statement with the 1-based number (as in error answers of a run), in
# the shape of statement_at; undef if there is no such statement.
sub statement_number ($script, $number) {
    my @statements = split_statements($script);
    return if $number < 1 || $number > @statements;
    return _trimmed(\@statements, $number - 1);
}

sub _trimmed ($statements, $index) {
    my %statement = %{$statements->[$index]};
    my ($blank) = $statement{'sql'} =~ m/\A(\s*)/x;
    $statement{'sql'} = substr $statement{'sql'}, length $blank;
    $statement{'offset'} += length $blank;
    $statement{'number'} = $index + 1;
    $statement{'count'}  = scalar @{$statements};
    return \%statement;
}

# Mask passwords in SQL text (or in error messages quoting it) before it is
# stored or shown: every string literal ('...', E'...', U&'...', $$...$$)
# after the word PASSWORD (optionally followed by =) becomes '***', as do
# password=... in connection strings and user:password@ in URIs inside
# literals and comments. Rather too much than too little: an unterminated
# literal (e.g. a truncated quote in an error message) is masked as well.
#
# Returns the masked text and { masked => count of literals after PASSWORD,
# placeholders => how many of them already were '***' }.
sub redact_passwords ($text) {
    my %found = ('masked' => 0, 'placeholders' => 0);
    return ($text, \%found) if !defined $text;
    my $out            = '';
    my $after_password = 0; # the previous token was PASSWORD (or PASSWORD =)

    my $next_token = sql_lexer($text);
    while (my ($type, $token) = $next_token->()) {
        if ($type eq 'word' || $type eq 'char') {
            $out .= $token;
            $after_password = _upper($token) eq 'PASSWORD' || ($after_password && $token eq '=');
            next;
        }
        if ($after_password && ($type eq 'string' || $type eq 'dollar')) {
            my ($prefix) = $token =~ m/\A([Ee]|[Uu]&)'/x;
            my $masked = ($prefix // '') . $MASK;
            $found{'masked'}++;
            $found{'placeholders'}++ if $token eq $masked;
            $out .= $masked;
            $after_password = 0;
            next;
        }
        $out .= _redact_inside($token);

        # a quoted name spelled PASSWORD is the keyword too (SEC-005); white
        # space and comments keep the state
        $after_password = uc(substr($token, 1, -1)) eq 'PASSWORD' if $type eq 'name';
    }
    return ($out, \%found);
}

sub _redact_inside ($token) {
    return $token =~ s/$CONNINFO_PASSWORD/$1***/gxr =~ s/$URI_PASSWORD/$1***@/gxr;
}

# PostgreSQL's keywords are ASCII: no uc, which maps other letters to them
sub _upper ($word) {
    return $word =~ tr/a-z/A-Z/r;
}

# Nesting depth inside BEGIN ATOMIC ... END (CASE ... END nests as well) after
# a word outside of parentheses. Only a routine has such a body: elsewhere
# begin and atomic are names. CASE and END after AS or a dot are names too.
sub _atomic_depth ($depth, $word, $previous, $words) {
    if (!$depth) {
        return 0 if $word ne 'ATOMIC' || $previous ne 'BEGIN';
        my @start = @{$words}[0 .. $LEADING_WORDS - 1]; # a copy: grep on the slice would extend the list
        my $start = join q{ }, grep { defined } @start;
        return $start =~ m/\ACREATE\ (?:OR\ REPLACE\ )?(?:FUNCTION|PROCEDURE)\b/x ? 1 : 0;
    }
    return $depth     if $previous eq 'AS' || $previous eq '.';
    return $depth + 1 if $word eq 'CASE';
    return $depth - 1 if $word eq 'END';
    return $depth;
}

# Type of the token at pos($$source) and whether it is closed; moves pos
# behind it. Long constructs are scanned in steps: a quantified group
# would silently stop at Perl's repetition limit.
sub _scan_token ($source) {
    return ('space',   1)                                 if ${$source} =~ m/\G$SPACE/gcx;
    return ('comment', 1)                                 if ${$source} =~ m/\G$LINE_COMMENT/gcx;
    return ('comment', _scan_comment($source))            if ${$source} =~ m{\G/\*}gcx;
    return ('string',  _scan_string($source, qr/['\\]/x)) if ${$source} =~ m/\G[Ee]'/gcx;
    return ('string',  _scan_string($source, qr/'/x))     if ${$source} =~ m/\G(?:[Uu]&)?'/gcx;
    return ('name',    _scan_name($source))               if ${$source} =~ m/\G"/gcx;
    return ('word',    1)                                 if ${$source} =~ m/\G$WORD/gcx;
    my $start = pos ${$source};

    if (${$source} =~ m/\G$DOLLAR_TAG/gcx) {
        my $tag = substr ${$source}, $start, pos(${$source}) - $start;
        return ('dollar', ${$source} =~ m/\Q$tag\E/gcx ? 1 : 0);
    }
    ${$source} =~ m/\G(?:[0-9]+|.)/gcsx;
    return ('char', 1);
}

# The character before pos($$source)
sub _last_char ($source) {
    return substr ${$source}, pos(${$source}) - 1, 1;
}

# Rest of a block comment; they nest
sub _scan_comment ($source) {
    my $depth = 1;
    while (${$source} =~ m{/\*|\*/}gcx) {
        $depth += _last_char($source) eq '*' ? 1 : -1;
        return 1 if !$depth;
    }
    return 0;
}

# Rest of a string literal with '' as escaped quote; $stop matches the quote
# and, for E'...', the backslash
sub _scan_string ($source, $stop) {
    while (${$source} =~ m/$stop/gcx) {
        if (_last_char($source) eq '\\') {
            ${$source} =~ m/\G./gcsx or return 0;
            next;
        }
        next if ${$source} =~ m/\G'/gcx;
        next if _continued($source);
        return 1;
    }
    return 0;
}

# A string goes on (with the same escapes) if another quote follows after white
# space with a line break; line comments count as white space
sub _continued ($source) {
    my $end = pos ${$source};
    while (${$source} =~ m/\G(?:$SPACE|$LINE_COMMENT)/gcx) { }
    my $break = substr(${$source}, $end, pos(${$source}) - $end) =~ m/[\n\r]/x;
    return 1 if $break && ${$source} =~ m/\G'/gcx;
    pos(${$source}) = $end;
    return 0;
}

sub _scan_name ($source) {
    while (${$source} =~ m/"/gcx) {
        return 1 if ${$source} !~ m/\G"/gcx;
    }
    return 0;
}

sub _describe ($text, $offset, $words) {
    my $keyword = $words->[0];
    my $blocked = grep {
        my $word_upper = $words->[$_];
        $NOT_CURSORABLE{$word_upper} && !($word_upper eq 'UPDATE' && $_ > 0 && $words->[$_ - 1] =~ m/\A(?:FOR|KEY)\z/x)
    } 0 .. $#{$words};
    my $is_query = ($QUERY_START{$keyword} || $keyword eq '(') && !$blocked;

    # Trim trailing whitespace; keep leading text so error positions map 1:1
    $text =~ s/\s+\z//x;
    return {
        'sql'      => $text,
        'offset'   => $offset,
        'keyword'  => $keyword,
        'words'    => [grep { defined } @{$words}[0 .. $LEADING_WORDS - 1]],
        'is_query' => $is_query ? 1 : 0,
    };
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::SQLScript - Split SQL scripts into statements

=head1 SYNOPSIS

  use Gagnastjori::Service::SQLScript qw(split_statements);
  for my $stmt (split_statements($sql)) {
    say "$stmt->{keyword} at $stmt->{offset}: $stmt->{sql}";
  }

=cut

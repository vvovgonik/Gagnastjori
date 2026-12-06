package Gagnastjori::Service::SQLScript;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

our @EXPORT_OK = qw(split_statements statement_at statement_number redact_passwords);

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

# Split a SQL script into statements, respecting comments (-- and nested
# /* */), string literals ('...', E'...'), quoted identifiers and dollar
# quoting ($tag$...$tag$), and SQL-standard function bodies (BEGIN ATOMIC
# ... END).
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
    my $len   = length $script;
    my $start = 0;
    my $i     = 0;
    my @words;      # keywords of the current statement (upper case)
    my $atomic = 0; # nesting inside BEGIN ATOMIC ... END

    my $finish = sub ($end) {
        my $text = substr $script, $start, $end - $start;
        if (@words) {
            push @statements, _describe($text, $start, \@words);
        }
        @words  = ();
        $atomic = 0;
        $start  = $end + 1;
    };

    while ($i < $len) {
        if (defined(my $after = _skip_literal($script, $i))) { # comment, string, quoted name
            push @words, 'DOLLAR_QUOTED' if !@words && substr($script, $i, 1) eq '$';
            $i = $after;
            next;
        }

        my $char = substr $script, $i, 1;
        if ($char =~ m/[A-Za-z_]/x) {
            my ($word) = substr($script, $i) =~ m/\A([A-Za-z_][A-Za-z0-9_\$]*)/x;
            $atomic = _atomic_depth($atomic, uc $word, $words[-1]);
            push @words, uc $word;
            $i += length $word;
            next;
        }
        if ($char eq ';' && !$atomic) {
            $finish->($i);
        } elsif ($char eq '(' && !@words) {
            push @words, $char;
        }
        $i++;
    }
    $finish->($len) if $start < $len;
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
    my ($out, $i, $len) = ('', 0, length $text);
    my $after_password = 0; # the previous token was PASSWORD (or PASSWORD =)

    while ($i < $len) {
        my $char = substr $text, $i, 1;
        if ($char =~ m/\s/x) {
            $out .= $char;
            $i++;
            next;
        }
        if (defined(my $end = _skip_literal($text, $i))) {
            my $token = substr $text, $i, $end - $i;
            $i = $end;
            if ($token =~ m{\A(?:--|/\*)}x) { # comments keep the state
                $out .= _redact_inside($token);
                next;
            }
            if ($char eq '"') {
                # a quoted name spelled PASSWORD is the keyword too (SEC-005)
                $out .= _redact_inside($token);
                $after_password = uc(substr($token, 1, -1)) eq 'PASSWORD';
                next;
            }
            if ($after_password) {
                $found{'masked'}++;
                $found{'placeholders'}++ if $token eq $MASK;
                $out .= $MASK;
            } else {
                $out .= _redact_inside($token);
            }
            $after_password = 0;
            next;
        }
        if ($char =~ m/[A-Za-z_]/x) {
            my ($word) = substr($text, $i) =~ m/\A([A-Za-z_][A-Za-z0-9_\$]*)/x;
            $out .= $word;
            $i += length $word;
            my $next = substr $text, $i, 2;

            # E'...' and U&'...' belong to the literal that follows
            if (uc $word eq 'E' && substr($next, 0, 1) eq q{'}) { next; }
            if (uc $word eq 'U' && $next eq q{&'}) {
                $out .= '&';
                $i++;
                next;
            }
            $after_password = uc $word eq 'PASSWORD';
            next;
        }
        $out .= $char;
        $i++;
        $after_password = 0 if !($after_password && $char eq '=');
    }
    return ($out, \%found);
}

sub _redact_inside ($token) {
    return $token =~ s/$CONNINFO_PASSWORD/$1***/gxr =~ s/$URI_PASSWORD/$1***@/gxr;
}

# Nesting depth inside BEGIN ATOMIC ... END (CASE ... END nests as well)
sub _atomic_depth ($depth, $word, $previous) {
    return $depth + 1 if $word eq 'ATOMIC' && ($previous // '') eq 'BEGIN';
    return $depth unless $depth;
    return $depth + 1 if $word eq 'CASE';
    return $depth - 1 if $word eq 'END';
    return $depth;
}

# If a comment, string literal, quoted identifier or dollar-quoted string
# starts at $i, return the index after it.
sub _skip_literal ($source, $i) {
    my $two = substr $source, $i, 2;
    if ($two eq '--') {
        my $newline = index $source, "\n", $i;
        return $newline < 0 ? length $source : $newline + 1;
    }
    return _skip_block_comment($source, $i) if $two eq '/*';

    my $char = substr $source, $i, 1;
    if ($char eq q{'}) {
        my $escapes = $i > 0 && substr($source, $i - 1, 1) =~ m/[eE]/x && _word_boundary_before($source, $i - 1);
        return _skip_string($source, $i, $escapes);
    }
    return _skip_quoted_identifier($source, $i) if $char eq '"';
    if ($char eq '$' && (my $tag = _dollar_tag($source, $i))) {
        my $end = index $source, $tag, $i + length $tag;
        return $end < 0 ? length $source : $end + length $tag;
    }
    return;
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

sub _skip_block_comment ($source, $i) {
    my $depth = 0;
    my $len   = length $source;
    while ($i < $len) {
        my $two = substr $source, $i, 2;
        if ($two eq '/*') { $depth++; $i += 2; next; }
        if ($two eq '*/') {
            $depth--;
            $i += 2;
            return $i if $depth == 0;
            next;
        }
        $i++;
    }
    return $len;
}

# '...' with '' as escaped quote; with E'...' also backslash escapes
sub _skip_string ($source, $i, $backslash_escapes) {
    my $len = length $source;
    $i++;
    while ($i < $len) {
        my $char = substr $source, $i, 1;
        if ($backslash_escapes && $char eq '\\') { $i += 2; next; }
        if ($char eq q{'}) {
            return $i + 1 unless substr($source, $i + 1, 1) eq q{'};
            $i += 2;
            next;
        }
        $i++;
    }
    return $len;
}

sub _skip_quoted_identifier ($source, $i) {
    my $len = length $source;
    $i++;
    while ($i < $len) {
        if (substr($source, $i, 1) eq '"') {
            return $i + 1 unless substr($source, $i + 1, 1) eq '"';
            $i += 2;
            next;
        }
        $i++;
    }
    return $len;
}

# $$ or $tag$ - but not $1 (parameter) or part of an identifier (a$b)
sub _dollar_tag ($source, $i) {
    return if $i > 0 && substr($source, $i - 1, 1) =~ m/[A-Za-z0-9_]/x;
    my ($tag) = substr($source, $i) =~ m/\A(\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$)/x;
    return $tag;
}

sub _word_boundary_before ($source, $i) {
    return $i == 0 || substr($source, $i - 1, 1) !~ m/[A-Za-z0-9_\$]/x;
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

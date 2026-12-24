package Gagnastjori::Service::DDL::Util;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);
use Math::BigInt;
use Mojo::Util qw(encode);

use Gagnastjori::Exception;
use Gagnastjori::Service::SQLScript qw(sql_lexer split_statements);

our @EXPORT_OK =
    qw(check_name check_optional_name check_comment check_int check_bigint check_bool check_choice check_locale check_expression calls_in_expressions check_query qualified literal invalid);

# Validation and quoting shared by the object kinds of Gagnastjori::Service::DDL.
# Invalid input dies with a 422 Gagnastjori::Exception naming the field.

# PostgreSQL truncates identifiers to NAMEDATALEN - 1 bytes
my $MAX_NAME_BYTES    = 63;
my $MAX_COMMENT_CHARS = 10_000;

sub invalid ($field, $message) {
    return Gagnastjori::Exception->throw(422, 'Invalid input', 'detail' => "$field: $message", 'fields' => {$field => $message});
}

# A required name: non-empty string, at most 63 bytes, no NUL
sub check_name ($field, $value) {
    invalid($field, 'is required')                                   if !defined $value || ref $value || $value eq '';
    invalid($field, "must not be longer than $MAX_NAME_BYTES bytes") if length encode('UTF-8', $value) > $MAX_NAME_BYTES;
    invalid($field, 'contains control characters')                   if $value =~ m/[\x00-\x1f\x7f]/x;
    return $value;
}

# Optional name: undef or empty string means "not given"
sub check_optional_name ($field, $value) {
    return if !defined $value || (!ref $value && $value eq '');
    return check_name($field, $value);
}

# Comment text or undef (removes the comment)
sub check_comment ($field, $value) {
    return unless defined $value;
    invalid($field, 'must be text')                                          if ref $value;
    invalid($field, "must not be longer than $MAX_COMMENT_CHARS characters") if length $value > $MAX_COMMENT_CHARS;
    invalid($field, 'contains a NUL character')                              if $value =~ m/\x00/x;
    return $value;
}

# Integer (number or numeric string) within [min, max]
sub check_int ($field, $value, $min, $max) {
    invalid($field, 'must be an integer') if !defined $value || ref $value || $value !~ m/\A-?\d{1,10}\z/x;
    invalid($field, "must be between $min and $max") if $value < $min || $value > $max;
    return $value + 0;
}

# 64-bit integer (bigint) as a canonical string: JSON numbers above 2^53
# lose precision in the browser, so the values travel as strings.
my $BIGINT_MIN = Math::BigInt->new('-9223372036854775808');
my $BIGINT_MAX = Math::BigInt->new('9223372036854775807');

sub check_bigint ($field, $value) {
    invalid($field, 'must be an integer') if !defined $value || ref $value || $value !~ m/\A\s*[+-]?\d{1,20}\s*\z/x;
    my $number = Math::BigInt->new($value =~ s/\s+//gxr);
    invalid($field, 'must be a 64-bit integer') if $number < $BIGINT_MIN || $number > $BIGINT_MAX;
    return $number->bstr;
}

# JSON boolean (or 0/1, "true"/"false") as 1/0
sub check_bool ($field, $value) {
    return $value ? 1 : 0 if ref $value     && eval { $value->isa('JSON::PP::Boolean') };
    return 1              if defined $value && !ref $value && $value =~ m/\A(?:1|true)\z/x;
    return 0              if defined $value && !ref $value && $value =~ m/\A(?:0|false)\z/x;
    return invalid($field, 'must be true or false');
}

# One of a fixed list of values (keywords that are written into SQL as is)
sub check_choice ($field, $value, @allowed) {
    invalid($field, 'must be one of: ' . join(', ', @allowed)) if !defined $value || ref $value || !grep { $_ eq $value } @allowed;
    return $value;
}

# Locale names such as de_DE.UTF-8, C, POSIX, und-u-ks-level2 (passed as literal)
sub check_locale ($field, $value) {
    invalid($field, 'is not a valid locale name') if !defined $value || ref $value || $value !~ m/\A[A-Za-z0-9_.@=-]{1,100}\z/x;
    return $value;
}

# SQL expression written by the user (column default, ...). It is inserted
# as is, by users who may not run other SQL (query.run), so it must stay one
# expression: outside of quotes no statement separator, comment, comma (the
# next action of an ALTER TABLE) or bracket without its counterpart. This
# check is what keeps it to one statement: DBD::Pg sends DDL with PQexec,
# which runs every statement of the text.
my %OPENING = (')' => '(', ']' => '[');

# Functions called in the expressions checked since calls_in_expressions started
my @called;

# A word or quoted name (sql_lexer), not another token
my $NAME = qr/\A["\w[:^ascii:]]/x;

sub check_expression ($field, $value) {
    invalid($field, 'must be text')                            if !defined $value || ref $value;
    invalid($field, 'must not be longer than 1000 characters') if length $value > 1000;
    invalid($field, 'contains a NUL character')                if $value =~ m/\x00/x;
    invalid($field, 'is required')                             if $value !~ m/\S/x;
    my $not_single = 'must be a single expression (no ";" or comments)';
    my @open;
    my @recent     = (q{}) x 5;        # the last tokens without spaces, latest first
    my $next_token = sql_lexer($value);

    while (my ($type, $text, undef, $closed) = $next_token->()) {
        invalid($field, $not_single)                 if $type eq 'comment';
        invalid($field, 'has an unterminated quote') if !$closed;
        next if $type eq 'space';
        push @called, _called_function($field, $text, @recent);
        @recent = ($text, @recent[0 .. 3]);
        next if $type ne 'char';
        invalid($field, $not_single) if $text eq ';' || ($text eq ',' && !@open);
        push @open, $text if $text eq '(' || $text eq '[';
        invalid($field, $not_single) if $OPENING{$text} && (pop(@open) // '') ne $OPENING{$text};
    }
    invalid($field, $not_single) if @open;
    return $value;
}

# The function if the token is the parenthesis of a call: a word or quoted name
# before it, after a schema or not, as [schema or undef, name] in the spellings
# PostgreSQL may look up.
sub _called_function ($field, $text, @recent) {
    my $is_escaped = sub ($index) { $recent[$index] =~ m/\A"/x && $recent[$index + 1] eq q{&} && lc $recent[$index + 2] eq 'u'; };
    invalid($field, 'must not call a function by a name written as U&"..."')
        if ($text eq '(' && ($is_escaped->(0) || ($recent[1] eq q{.} && $is_escaped->(2)))) ||
        (lc $text eq 'uescape' && $is_escaped->(0));
    return if $text ne '(' || $recent[0] !~ $NAME;
    my @names = _spellings($recent[0]);
    return map { [undef, $_] } @names                                       if $recent[1] ne q{.};
    invalid($field, 'must call functions as name(...) or schema.name(...)') if $recent[2] !~ $NAME;
    my @functions;
    for my $schema (_spellings($recent[2])) {
        push @functions, map { [$schema, $_] } @names;
    }
    return @functions;
}

# Names PostgreSQL may read from a name in SQL. Unquoted ones are folded to
# lower case: ASCII letters always, others depending on the encoding.
# (U&"..." can spell any name with escapes and is not accepted.)
sub _spellings ($name) {
    return $name =~ s/\A"|"\z//gxr =~ s/""/"/gxr if $name =~ m/\A"/x;
    return ($name =~ tr/A-Z/a-z/r, lc $name);
}

# Runs a (synchronous) builder and returns the functions called in the
# expressions it passed to check_expression, as [schema or undef, name].
# Collected there, so no kind can leave one out.
sub calls_in_expressions ($build) {
    @called = ();
    $build->();
    my %seen;
    return [grep { !$seen{join "\0", $_->[0] // q{}, $_->[1]}++ } splice @called];
}

# Query of a view: exactly one SELECT / WITH / VALUES / TABLE statement
# (a trailing semicolon is fine); returns it without the semicolon.
sub check_query ($field, $value) {
    invalid($field, 'is required')                                if !defined $value || ref $value || $value !~ m/\S/x;
    invalid($field, 'must not be longer than 1000000 characters') if length $value > 1_000_000;
    invalid($field, 'contains a NUL character')                   if $value =~ m/\x00/x;
    my @statements = split_statements($value);
    invalid($field, 'must be a single statement')                      if @statements != 1;
    invalid($field, 'must be a query (SELECT, WITH, VALUES or TABLE)') if !$statements[0]{'is_query'};
    return $statements[0]{'sql'} =~ s/\A\s+|\s+\z//gxr;
}

# "schema"."name"
sub qualified ($dbh, $schema, $name) {
    return $dbh->quote_identifier($schema) . q{.} . $dbh->quote_identifier($name);
}

# String literal, or NULL for undef
sub literal ($dbh, $value) {
    return defined $value ? $dbh->quote($value) : 'NULL';
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Util - Validation and quoting for DDL builders

=cut

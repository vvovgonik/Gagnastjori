# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use Mojo::JSON;
use Gagnastjori::Service::DDL::Util qw(
    check_name check_optional_name check_comment check_int check_bigint check_bool
    check_choice check_locale check_expression calls_in_expressions check_query literal
);

# Field error message of a failing check, undef when it passes
sub error_of ($code) {
    my $ok = eval { $code->(); 1 };
    return if $ok;
    my ($message) = values %{$@->fields};
    return $message;
}

package FakeQuoting { ## no critic (RequireFilenameMatchesPackage) - test double for DBD::Pg
    sub new   ($class)        { return bless {}, $class; }
    sub quote ($self, $value) { return q{'} . ($value =~ s/'/''/gxr) . q{'}; }
}

subtest 'check_optional_name' => sub {
    is check_optional_name('n', undef), undef, 'undef';
    is check_optional_name('n', ''),    undef, 'empty string';
    is check_optional_name('n', 'x'),   'x',   'name';
    is error_of(sub { check_optional_name('n', ['x']); }), 'is required', 'reference is not a name';
};

subtest 'check_comment' => sub {
    is check_comment('c', undef),                           undef,                                      'undef removes the comment';
    is check_comment('c', 'ä' x 10_000),                    'ä' x 10_000,                               'limit counted in characters';
    is error_of(sub { check_comment('c', 'x' x 10_001); }), 'must not be longer than 10000 characters', 'too long';
    is error_of(sub { check_comment('c', "a\x00b"); }),     'contains a NUL character',                 'NUL';
    is error_of(sub { check_comment('c', []); }),           'must be text',                             'reference';
};

subtest 'check_int' => sub {
    is check_int('i', '42', 0, 100), 42, 'numeric string';
    is check_int('i', -5, -10, 0),   -5, 'negative';
    is error_of(sub { check_int('i', undef,    0, 1); }),  'must be an integer',       'undef';
    is error_of(sub { check_int('i', [1],      0, 1); }),  'must be an integer',       'reference';
    is error_of(sub { check_int('i', '1.5',    0, 9); }),  'must be an integer',       'fraction';
    is error_of(sub { check_int('i', '1' x 11, 0, 9); }),  'must be an integer',       'more than 10 digits';
    is error_of(sub { check_int('i', 11,       0, 10); }), 'must be between 0 and 10', 'above max';
    is error_of(sub { check_int('i', -1,       0, 10); }), 'must be between 0 and 10', 'below min';
};

subtest 'check_bigint' => sub {
    is check_bigint('b', ' +9223372036854775807 '),                  '9223372036854775807',      'max, sign and blanks';
    is check_bigint('b', '-9223372036854775808'),                    '-9223372036854775808',     'min';
    is error_of(sub { check_bigint('b', '9223372036854775808'); }),  'must be a 64-bit integer', 'above max';
    is error_of(sub { check_bigint('b', '-9223372036854775809'); }), 'must be a 64-bit integer', 'below min';
    is error_of(sub { check_bigint('b', undef); }),                  'must be an integer',       'undef';
    is error_of(sub { check_bigint('b', {}); }),                     'must be an integer',       'reference';
    is error_of(sub { check_bigint('b', '1e3'); }),                  'must be an integer',       'exponent';
};

subtest 'check_bool' => sub {
    is check_bool('f', Mojo::JSON->true),  1, 'JSON true';
    is check_bool('f', Mojo::JSON->false), 0, 'JSON false';
    is check_bool('f', 'true'),            1, '"true"';
    is check_bool('f', 1),                 1, 'number 1';
    is check_bool('f', 'false'),           0, '"false"';
    is check_bool('f', 0),                 0, 'number 0';
    is error_of(sub { check_bool('f', 'yes'); }), 'must be true or false', 'other string';
    is error_of(sub { check_bool('f', undef); }), 'must be true or false', 'undef';
    is error_of(sub { check_bool('f', [1]); }),   'must be true or false', 'other reference';
};

subtest 'check_choice and check_locale' => sub {
    is check_choice('c', 'b', qw(a b)), 'b', 'allowed';
    is error_of(sub { check_choice('c', 'z',   qw(a b)); }), 'must be one of: a, b', 'not allowed';
    is error_of(sub { check_choice('c', undef, qw(a b)); }), 'must be one of: a, b', 'undef';
    is error_of(sub { check_choice('c', ['a'], qw(a b)); }), 'must be one of: a, b', 'reference';

    is check_locale('l', 'de_DE.UTF-8'),                   'de_DE.UTF-8',                'locale';
    is check_locale('l', 'und-u-ks-level2'),               'und-u-ks-level2',            'ICU locale';
    is error_of(sub { check_locale('l', q{de'; DROP}); }), 'is not a valid locale name', 'quote';
    is error_of(sub { check_locale('l', 'x' x 101); }),    'is not a valid locale name', 'too long';
    is error_of(sub { check_locale('l', undef); }),        'is not a valid locale name', 'undef';
    is error_of(sub { check_locale('l', {}); }),           'is not a valid locale name', 'reference';
};

subtest 'check_expression' => sub {
    is check_expression('e', q{'a;b' || "x--y"}), q{'a;b' || "x--y"}, 'separators inside quotes are fine';
    is error_of(sub { check_expression('e', undef); }),       'must be text',                                     'undef';
    is error_of(sub { check_expression('e', []); }),          'must be text',                                     'reference';
    is error_of(sub { check_expression('e', 'x' x 1001); }),  'must not be longer than 1000 characters',          'too long';
    is error_of(sub { check_expression('e', q{'open}); }),    'has an unterminated quote',                        'unterminated';
    is error_of(sub { check_expression('e', '1 /* c */'); }), 'must be a single expression (no ";" or comments)', 'block comment';
    is error_of(sub { check_expression('e', '   '); }),       'is required',                                      'blank';
};

# Text that PostgreSQL reads differently than it looks: each has a semicolon,
# comment or comma outside of quotes
subtest 'check_expression follows the lexer of PostgreSQL' => sub {
    my $single = 'must be a single expression (no ";" or comments)';
    my %hidden = (
        'E-string'                  => q{E'\''; DROP TABLE t; --'},
        'E-string, lower case'      => q{e'\''; DROP TABLE t; --'},
        'continued E-string'        => qq{E'a'\n'\\''; DROP TABLE t; --'},
        'quote in dollar quotes'    => q{$$'$$; DROP TABLE t; --'},
        'quote in tagged quotes'    => q{$ä$'$ä$; DROP TABLE t; --'},
        'name with dollar signs'    => q{ä$$; DROP TABLE t; --$$},
        'line comment'              => q{1 -- c},
        'comment after an operator' => q{1 */* c */ 2},
        'second action'             => q{1, DROP COLUMN name},
        'end of the parentheses'    => q{true), DROP COLUMN name, ADD CHECK (true},
        'open parenthesis'          => q{(1},
        'mixed brackets'            => q{(1]},
    );
    is error_of(sub { check_expression('e', $hidden{$_}); }), $single,                 $_ for sort keys %hidden;
    is error_of(sub { check_expression('e', $_); }),      'has an unterminated quote', $_ for q{E'a\'}, q{$a$ x $b$}, q{"a""}, q{'a' || $$};
    is error_of(sub { check_expression('e', "1\x00"); }), 'contains a NUL character',  'NUL';

    for my $valid (
        q{'\' || E'\'' || 'a;b'},
        q{$$a;b -- c$$ || $x$ $$ ; $x$},
        q{name ~ '^\d+;$' AND U&"\0061;" <> 'it''s, --'},
        q{coalesce(a, (ARRAY[1, 2])[1], 0)},
        q{CASE WHEN a > 1 THEN 'x' ELSE 'y' END},
        q{doc ? 'key' AND a::int >= -1},
        )
    {
        is check_expression('e', $valid), $valid, $valid;
    }
};

subtest 'functions called in expressions' => sub {
    my $called = sub (@expressions) {
        my $calls = calls_in_expressions(sub { check_expression('e', $_) for @expressions; });
        return [map { defined $_->[0] ? "$_->[0]|$_->[1]" : $_->[1] } @{$calls}];
    };
    is_deeply $called->('1 + a'),                              [],                           'none';
    is_deeply $called->("Lower (a) || s.b(\n1)", 'lower(c)'),  [qw(lower s|b)],              'folded, each once, from every expression';
    is_deeply $called->('b(1) + s.b(1) + "S" . b(1)'),         [qw(b s|b S|b)],              'with and without schema';
    is_deeply $called->('db.s.b(1)'),                          ['s|b'],                      'with the database';
    is_deeply $called->(q{"Odd ""x"(1) || "a.b"."a b" ( 2 )}), ['Odd "x', 'a.b|a b'],        'quoted';
    is_deeply $called->('ÄB(1)'),                              ['Äb', 'äb'],                 'both foldings of other letters';
    is_deeply $called->('Ä.Ö(1)'),                             ['Ä|Ö', 'Ä|ö', 'ä|Ö', 'ä|ö'], 'also in the schema';
    is_deeply $called->('€x(1)'),                              ['€x'],                       'any other character starts a name';
    is_deeply $called->(q{'f(1)' || $$g(1)$$ || h || "i(1)"}), [],                           'text and names are no calls';
    is_deeply $called->(q{U&"\0061" = 1 AND (b) > 0}),         ['and'],                      'escaped name of a column';
    is_deeply $called->(q{U&"\0061".b = 1 AND f(1)}),          ['f'],                        'escaped name of a table';
    is error_of(sub { check_expression('e', $_); }), 'must not call a function by a name written as U&"..."', $_
        for q{U&"\0061"(1)}, q{u&"\0061" (1)}, q{U&"!0061" UESCAPE '!' (1)}, q{U&"\0061".b(1)}, q{U&"!0061" UESCAPE '!' .b(1)};
    is error_of(sub { check_expression('e', q{(s).b(1)}); }), 'must call functions as name(...) or schema.name(...)', 'no name before';
    is error_of(sub { $called->('f(1)', ';'); }), 'must be a single expression (no ";" or comments)', 'error of the builder passed on';
    is_deeply $called->('g(1)'), ['g'], 'nothing left from the failed one';
};

subtest 'check_query' => sub {
    is check_query('q', "  SELECT 1;\n"), 'SELECT 1', 'trimmed, semicolon removed';
    is error_of(sub { check_query('q', undef); }),                            'is required',                                'undef';
    is error_of(sub { check_query('q', ['SELECT 1']); }),                     'is required',                                'reference';
    is error_of(sub { check_query('q', ' '); }),                              'is required',                                'blank';
    is error_of(sub { check_query('q', 'SELECT 1 -- ' . 'x' x 1_000_000); }), 'must not be longer than 1000000 characters', 'too long';
    is error_of(sub { check_query('q', 'SELECT 1; SELECT 2'); }),             'must be a single statement', 'two statements';
    is error_of(sub { check_query('q', $_); }), 'must be a single statement', $_ =~ s/\r/\\r/gxr
        for q{SELECT begin atomic FROM t; DROP TABLE t}, "SELECT 1 --\r; DROP TABLE t", q{SELECT 1 AS ä$$; DROP TABLE t; --$$};
    is error_of(sub { check_query('q', "SELECT 1\x00"); }),  'contains a NUL character',                        'NUL';
    is error_of(sub { check_query('q', 'DELETE FROM t'); }), 'must be a query (SELECT, WITH, VALUES or TABLE)', 'not a query';
};

subtest 'check_name' => sub {
    is error_of(sub { check_name('n', "a\x7fb"); }), 'contains control characters', 'DEL';
    is error_of(sub { check_name('n', ''); }),       'is required',                 'empty';
};

subtest 'literal' => sub {
    my $dbh = FakeQuoting->new;
    is literal($dbh, undef),   'NULL',     'undef';
    is literal($dbh, q{it's}), q{'it''s'}, 'quoted';
};

done_testing;

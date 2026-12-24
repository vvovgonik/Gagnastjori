# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Gagnastjori::Service::SQLScript qw(split_statements statement_at statement_number redact_passwords);

sub parts ($sql) {
    return [map { $_->{'sql'} } split_statements($sql)];
}

sub kinds ($sql) {
    return [map { "$_->{'keyword'}:$_->{'is_query'}" } split_statements($sql)];
}

is_deeply parts('SELECT 1'),                        ['SELECT 1'],               'single statement';
is_deeply parts("SELECT 1;\nSELECT 2;  \n"),        ['SELECT 1', "\nSELECT 2"], 'two statements, trailing semicolon';
is_deeply parts(";;  ; -- only comment\n/* x */;"), [],                         'empty statements skipped';

is_deeply parts(q{SELECT 'a;b', "c;d" FROM t; SELECT 2}), [q{SELECT 'a;b', "c;d" FROM t}, ' SELECT 2'], 'quotes';
is_deeply parts(q{SELECT 'it''s; ok'; SELECT 2}),         [q{SELECT 'it''s; ok'},         ' SELECT 2'], 'doubled quote';
is_deeply parts(q{SELECT E'a\';b'; SELECT 2}),            [q{SELECT E'a\';b'},            ' SELECT 2'], 'E-string backslash escape';
is_deeply parts(q{SELECT 'a\'; SELECT 2}),                [q{SELECT 'a\'},      ' SELECT 2'], 'standard string: backslash is literal';
is_deeply parts(qq{SELECT 1 -- x; y\n; SELECT 2}),        [q{SELECT 1 -- x; y}, ' SELECT 2'], 'line comment';
is_deeply parts(q{SELECT /* a /* nested; */ b; */ 1; SELECT 2}), [q{SELECT /* a /* nested; */ b; */ 1}, ' SELECT 2'],
    'nested block comment';
is_deeply parts(q{DO $$ BEGIN PERFORM 1; END $$; SELECT 2}), [q{DO $$ BEGIN PERFORM 1; END $$}, ' SELECT 2'], 'dollar quote';
is_deeply parts(q{CREATE FUNCTION f() RETURNS int AS $body$ SELECT 1; $x$ $body$ LANGUAGE sql; SELECT 2}),
    [q{CREATE FUNCTION f() RETURNS int AS $body$ SELECT 1; $x$ $body$ LANGUAGE sql}, ' SELECT 2'], 'tagged dollar quote';
is_deeply parts(q{SELECT $1; SELECT a$b$c FROM t}), [q{SELECT $1}, ' SELECT a$b$c FROM t'], 'not dollar quotes';
is_deeply parts(<<~'SQL'), [<<~'A' =~ s/\n\z//rx, "\nSELECT 2"], 'BEGIN ATOMIC body';
  CREATE FUNCTION f(x int) RETURNS int LANGUAGE sql
  BEGIN ATOMIC
    SELECT CASE WHEN x > 0 THEN 1 ELSE 0 END;
    SELECT 2;
  END;
  SELECT 2;
  SQL
  CREATE FUNCTION f(x int) RETURNS int LANGUAGE sql
  BEGIN ATOMIC
    SELECT CASE WHEN x > 0 THEN 1 ELSE 0 END;
    SELECT 2;
  END
  A
is_deeply parts(q{BEGIN; SELECT 1; COMMIT;}), ['BEGIN', ' SELECT 1', ' COMMIT'], 'plain BEGIN is not atomic';

# Rules of PostgreSQL's lexer (src/backend/parser/scan.l). Where a rule is
# missed, a semicolon looks quoted that PostgreSQL sees as a separator.
subtest 'E-strings' => sub {
    is_deeply parts(q{SELECT E'\''; SELECT 2 --'}),        [q{SELECT E'\''},    q{ SELECT 2 --'}], 'escaped quote';
    is_deeply parts(q{SELECT e'\\\\'; SELECT 2}),          [q{SELECT e'\\\\'},  ' SELECT 2'],      'escaped backslash, lower case e';
    is_deeply parts(q{SELECT namE'a\'; SELECT 2}),         [q{SELECT namE'a\'}, ' SELECT 2'],      'e at the end of a name is no prefix';
    is_deeply parts(q{SELECT U&'a\'; SELECT 2}),           [q{SELECT U&'a\'},   ' SELECT 2'],      'no backslash escapes in U& strings';
    is_deeply parts(qq{SELECT E'a'\n'\\''; SELECT 2 --'}), [qq{SELECT E'a'\n'\\''}, q{ SELECT 2 --'}], 'continued on the next line';
    is_deeply parts(qq{SELECT E'a' -- x'\r\t-- y\n '\\''; SELECT 2 --'}), [qq{SELECT E'a' -- x'\r\t-- y\n '\\''}, q{ SELECT 2 --'}],
        'continued after line comments';
    is_deeply parts(q{SELECT E'a' '\'; SELECT 2}),        [q{SELECT E'a' '\'},        ' SELECT 2'], 'not continued on the same line';
    is_deeply parts(qq{SELECT E'a'/*\n*/'\\'; SELECT 2}), [qq{SELECT E'a'/*\n*/'\\'}, ' SELECT 2'], 'not continued after a block comment';
};

subtest 'dollar quoting' => sub {
    is_deeply parts(q{SELECT $ä$'$ä$; SELECT 2 --'}),      [q{SELECT $ä$'$ä$},          q{ SELECT 2 --'}], 'tag with non-ASCII letters';
    is_deeply parts(q{SELECT 1 AS ä$$; SELECT 2 --$$}),    [q{SELECT 1 AS ä$$},         ' SELECT 2 --$$'], '$$ at the end of a name';
    is_deeply parts(q{SELECT 1 AS a$$; SELECT 2 --$$}),    [q{SELECT 1 AS a$$},         ' SELECT 2 --$$'], '... of an ASCII name';
    is_deeply parts(q{SELECT $a$ $b$ ; $$ $a$; SELECT 2}), [q{SELECT $a$ $b$ ; $$ $a$}, ' SELECT 2'],      'other tags inside';
    is_deeply parts(q{SELECT $1a$; SELECT $2}),            [q{SELECT $1a$},             ' SELECT $2'], 'a tag does not start with a digit';
};

subtest 'names and comments' => sub {
    is_deeply parts(q{SELECT 1 AS "a""; b\"; SELECT 2}),  [q{SELECT 1 AS "a""; b\"}, ' SELECT 2'],  'quoted name: "" but no backslash';
    is_deeply parts(q{SELECT 1 AS U&"\0061;"; SELECT 2}), [q{SELECT 1 AS U&"\0061;"}, ' SELECT 2'], 'U& name';
    is_deeply parts("SELECT 1 --\r; SELECT 2"),           ['SELECT 1 --', ' SELECT 2'],             'a carriage return ends a line comment';
    is_deeply parts('SELECT 1 */* ; */ 2; SELECT 2'),     ['SELECT 1 */* ; */ 2', ' SELECT 2'],     'comment after an operator';
    is_deeply kinds("SELECT 1 AS a\x{a0}into"),           ['SELECT:1'],                             'a no-break space belongs to the name';
    is_deeply kinds("\x{17f}elect 1"),                    ["\x{17f}ELECT:0"],                       'keywords are ASCII (long s)';
};

subtest 'BEGIN ATOMIC' => sub {
    is_deeply parts('SELECT begin atomic FROM t; SELECT 2'), ['SELECT begin atomic FROM t', ' SELECT 2'], 'column and alias of a query';
    is_deeply parts('SELECT begin, atomic; SELECT 2'),       ['SELECT begin, atomic',       ' SELECT 2'], 'two columns';
    my $create = 'CREATE OR REPLACE FUNCTION f(begin atomic) RETURNS int';
    is_deeply parts("$create RETURN 1; SELECT 2"), ["$create RETURN 1", ' SELECT 2'], 'argument and its type';
    for my $body (
        'SELECT 1 AS end; SELECT 2;',
        'SELECT 1 AS case; SELECT t.end, t.case FROM t;',
        'SELECT CASE WHEN true THEN (CASE WHEN false THEN 1 END) END; SELECT 2;',
        'SELECT xmlelement(name end); SELECT xmlelement(name case);',
        q{SELECT 'END', "end" /* END */; -- END} . "\n",
        )
    {
        my $function = "$create BEGIN /* c */ ATOMIC $body END";
        is_deeply parts("$function; SELECT 2"), [$function, ' SELECT 2'], $body;
    }
    is_deeply parts('CREATE PROCEDURE p() BEGIN ATOMIC SELECT 1; END; SELECT 2'),
        ['CREATE PROCEDURE p() BEGIN ATOMIC SELECT 1; END', ' SELECT 2'], 'procedure';
};

subtest 'offsets' => sub {
    my $sql   = "SELECT 1;\n  -- c\n  SELECT x FROM y";
    my @stmts = split_statements($sql);
    is $stmts[1]{'offset'},                                        9,                     'offset after semicolon';
    is substr($sql, $stmts[1]{'offset'}, length $stmts[1]{'sql'}), $stmts[1]{'sql'},      'offset points to statement';
    is $stmts[1]{'offset'} + index($stmts[1]{'sql'}, 'x FROM'),    index($sql, 'x FROM'), 'positions map to script';
};

is_deeply kinds('select 1'),                                                       ['SELECT:1'],  'select';
is_deeply kinds('  /* c */ -- d' . "\n" . 'WITH a AS (SELECT 1) SELECT * FROM a'), ['WITH:1'],    'leading comments';
is_deeply kinds('VALUES (1), (2)'),                                                ['VALUES:1'],  'values';
is_deeply kinds('TABLE t'),                                                        ['TABLE:1'],   'table';
is_deeply kinds('(SELECT 1) UNION (SELECT 2)'),                                    ['(:1'],       'parenthesised';
is_deeply kinds('SELECT * INTO new_t FROM t'),                                     ['SELECT:0'],  'select into';
is_deeply kinds('WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d'),          ['WITH:0'],    'data-modifying CTE';
is_deeply kinds(q{SELECT 'insert into' AS "delete"}),                              ['SELECT:1'],  'keywords in literals ignored';
is_deeply kinds('INSERT INTO t VALUES (1) RETURNING *'),                           ['INSERT:0'],  'insert';
is_deeply kinds('EXPLAIN SELECT 1'),                                               ['EXPLAIN:0'], 'explain';
is_deeply kinds('SHOW work_mem'),                                                  ['SHOW:0'],    'show';
is_deeply kinds('SELECT 1 FOR UPDATE'),                                            ['SELECT:1'],  'for update is cursorable';
is_deeply kinds('SELECT 1 FOR NO KEY UPDATE'),                                     ['SELECT:1'],  'for no key update is cursorable';

is_deeply parts(q{SELECT 'unterminated}),    [q{SELECT 'unterminated}],       'unterminated string';
is_deeply parts('SELECT ä, "ö;"; SELECT 2'), ['SELECT ä, "ö;"', ' SELECT 2'], 'unicode';

is_deeply [map { $_->{'words'} }
        split_statements("/* c */ create or replace -- x\n function f() RETURNS int AS \$\$ SELECT 1; \$\$ LANGUAGE sql; SELECT")],
    [[qw(CREATE OR REPLACE FUNCTION)], ['SELECT']], 'leading words without comments and literals';

subtest 'redact passwords' => sub {
    my $masked = sub ($sql) { return (redact_passwords($sql))[0]; };
    is $masked->(q{ALTER ROLE x PASSWORD 'geheim'}), q{ALTER ROLE x PASSWORD '***'}, 'role password';
    is $masked->(q{create user x with encrypted password 'a''b'}), q{create user x with encrypted password '***'},
        'doubled quote, lower case';
    is $masked->(q{ALTER ROLE x PASSWORD E'a\'b'}),      q{ALTER ROLE x PASSWORD E'***'},  'E-string with backslash escape';
    is $masked->(q{ALTER ROLE x PASSWORD U&'d\0061t'}),  q{ALTER ROLE x PASSWORD U&'***'}, 'Unicode string';
    is $masked->(q{ALTER ROLE x PASSWORD $pw$it's$pw$}), q{ALTER ROLE x PASSWORD '***'},   'dollar quoting';
    is $masked->(qq{ALTER ROLE x PASSWORD -- set\n /* it */ 'geheim'}), qq{ALTER ROLE x PASSWORD -- set\n /* it */ '***'},
        'comments between';
    is $masked->(q{ALTER ROLE x PASSWORD NULL; ALTER ROLE y PASSWORD 's1'; ALTER ROLE z PASSWORD 's2'}),
        q{ALTER ROLE x PASSWORD NULL; ALTER ROLE y PASSWORD '***'; ALTER ROLE z PASSWORD '***'}, 'several statements, NULL stays';
    is $masked->(q{ALTER ROLE "PASSWORD 'x" PASSWORD 'geheim'}), q{ALTER ROLE "PASSWORD 'x" PASSWORD '***'}, 'name with PASSWORD';
    is $masked->(q{CREATE ROLE foo WITH "password" 'SecretP@ss123'}), q{CREATE ROLE foo WITH "password" '***'},
        'quoted PASSWORD keyword';
    is $masked->(q{ALTER USER foo WITH "PASSWORD" 'x' ; SELECT 'y'}), q{ALTER USER foo WITH "PASSWORD" '***' ; SELECT 'y'},
        'quoted PASSWORD keyword, upper case, flag ends with the literal';
    is $masked->(q{SELECT 'PASSWORD ''x''' AS "password"}), q{SELECT 'PASSWORD ''x''' AS "password"}, 'literals and names stay';
    is $masked->(q{-- PASSWORD 'x' in a comment}),          q{-- PASSWORD 'x' in a comment},          'comment text stays';
    is $masked->(q{UPDATE app_users SET password = 'hash'}), q{UPDATE app_users SET password = '***'},
        'password = literal (rather too much)';
    is $masked->(q{SELECT password, 'x' FROM t}), q{SELECT password, 'x' FROM t}, 'column named password';
    is $masked->(q{CREATE USER MAPPING FOR u SERVER s OPTIONS (user 'a', password 'geheim')}),
        q{CREATE USER MAPPING FOR u SERVER s OPTIONS (user 'a', password '***')}, 'user mapping option';
    is $masked->(q{SELECT dblink_connect('host=h password=geheim user=u')}), q{SELECT dblink_connect('host=h password=*** user=u')},
        'connection string';
    is $masked->(q{SELECT dblink_connect('password=''a b'' dbname=x')}), q{SELECT dblink_connect('password=*** dbname=x')},
        'quoted value in a connection string';
    is $masked->(q{SELECT dblink('postgresql://u:geheim@h/db', 'SELECT 1')}), q{SELECT dblink('postgresql://u:***@h/db', 'SELECT 1')},
        'URI';
    is $masked->(q{LINE 1: ALTER ROLE x PASSWORD 'gehe}),   q{LINE 1: ALTER ROLE x PASSWORD '***'}, 'unterminated (error context)';
    is $masked->(qq{ALTER ROLE x PASSWORD 'ge'\n  'heim'}), q{ALTER ROLE x PASSWORD '***'},         'literal continued on the next line';
    is $masked->(undef),                                    undef,                                  'undef';

    my (undef, $found) = redact_passwords(q{ALTER ROLE x PASSWORD '***'; ALTER ROLE y PASSWORD 'z'});
    is_deeply $found, {'masked' => 2, 'placeholders' => 1}, 'counts masked literals and placeholders';
};

subtest 'statement at a position' => sub {
    my $script    = "SELECT 1;\n\n-- two\nSELECT 2;  \nSELECT 'a;b'";
    my $at_cursor = sub ($cursor) {
        my $found = statement_at($script, $cursor);
        return "$found->{'number'}/$found->{'count'}:$found->{'offset'}:$found->{'sql'}";
    };
    is $at_cursor->(0),                               '1/3:0:SELECT 1',          'start';
    is $at_cursor->(9),                               '1/3:0:SELECT 1',          'after the semicolon';
    is $at_cursor->(10),                              '1/3:0:SELECT 1',          'blank line belongs to the statement before';
    is $at_cursor->(11),                              "2/3:11:-- two\nSELECT 2", 'leading comment belongs to the statement';
    is $at_cursor->(29),                              "2/3:11:-- two\nSELECT 2", 'blanks after it';
    is $at_cursor->(30),                              q{3/3:30:SELECT 'a;b'},    'next line';
    is $at_cursor->(999),                             q{3/3:30:SELECT 'a;b'},    'beyond the end';
    is $at_cursor->(0) =~ s/:.*//rx,                  '1/3',                     'counts';
    is statement_at("  \n  SELECT 1", 0)->{'offset'}, 5,                         'before the first statement';
    is statement_at('-- nothing', 0),                 undef,                     'no statement';
};

subtest 'statement by number' => sub {
    my $script = "SELECT 1;\n\n-- two\nSELEC 2;";
    is_deeply statement_number($script, 2), {
        'sql'      => "-- two\nSELEC 2", 'offset' => 11, 'number' => 2, 'count' => 2, 'keyword' => 'SELEC', 'words' => ['SELEC'],
        'is_query' => 0,
        },
        'second statement, leading blanks removed';
    is statement_number($script, 1)->{'sql'}, 'SELECT 1', 'first';
    is statement_number($script, 0),          undef,      'no statement 0';
    is statement_number($script, 3),          undef,      'beyond the last';
};

done_testing;

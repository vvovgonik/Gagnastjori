# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use MIME::Base64 qw(decode_base64);
use Mojo::JSON;
use Gagnastjori::Service::DDL qw(ddl_kind);
use Gagnastjori::Service::DDL::Schema;
use Gagnastjori::Service::DDL::Table;

# quote_identifier / quote like DBD::Pg, without a database connection
package FakeQuoting { ## no critic (RequireFilenameMatchesPackage) - test double for DBD::Pg
    sub new              ($class)        { return bless {'pg_db' => 'postgres'}, $class; }
    sub quote_identifier ($self, $name)  { return q{"} . ($name  =~ s/"/""/gxr) . q{"}; }
    sub quote            ($self, $value) { return q{'} . ($value =~ s/'/''/gxr) . q{'}; }
}

package FakeConnMgr { ## no critic (RequireFilenameMatchesPackage, ProhibitMultiplePackages) - test double
    sub new ($class) { return bless {'released' => []}, $class; }
    sub release_database ($self, @args) { push @{$self->{'released'}}, [@args]; return 0; }
}

my $dbh    = FakeQuoting->new;
my $schema = ddl_kind('schema');

sub error_of ($code) {
    my $ok = eval { $code->(); 1 };
    return $ok ? undef : $@;
}

is $schema,          'Gagnastjori::Service::DDL::Schema', 'schema kind registered';
is ddl_kind('nope'), undef,                               'unknown kind';
is ddl_kind(undef),  undef,                               'no kind';

subtest 'create schema' => sub {
    is_deeply [$schema->create($dbh, {'name' => 'sales'})], ['CREATE SCHEMA "sales"'], 'minimal';
    is_deeply [$schema->create($dbh, {'name' => 'Odd "1"', 'owner' => 'bob', 'comment' => q{it's new}})],
        ['CREATE SCHEMA "Odd ""1""" AUTHORIZATION "bob"', q{COMMENT ON SCHEMA "Odd ""1""" IS 'it''s new'}],
        'quoting of identifiers and literals';
    is_deeply [$schema->create($dbh, {'name' => 'x', 'owner' => '', 'comment' => ''})], ['CREATE SCHEMA "x"'],
        'empty owner and comment are ignored';

    my $err = error_of(sub { $schema->create($dbh, {}); });
    is $err->status, 422, 'name required';
    is_deeply $err->fields, {'name' => 'is required'}, 'field error';
    is error_of(sub { $schema->create($dbh, {'name' => 'a' x 64}); })->fields->{'name'},
        'must not be longer than 63 bytes', 'too long';
    is error_of(sub { $schema->create($dbh, {'name' => 'ä' x 32}); })->fields->{'name'},
        'must not be longer than 63 bytes', 'length counted in bytes';
    ok !error_of(sub { $schema->create($dbh, {'name' => 'ä' x 31}); }),             '62 bytes are fine';
    ok error_of(sub { $schema->create($dbh,  {'name' => "a\nb"}); }),               'control characters';
    ok error_of(sub { $schema->create($dbh,  {'name' => ['x']}); }),                'not a string';
    ok error_of(sub { $schema->create($dbh,  {'name' => 'pg_mine'}); }),            'reserved prefix';
    ok error_of(sub { $schema->create($dbh,  {'name' => 'x', 'comment' => {}}); }), 'comment must be text';
};

subtest 'alter schema' => sub {
    is_deeply [$schema->alter($dbh, {'name' => 'a'}, {'name' => 'b', 'owner' => 'o', 'comment' => 'c'})],
        ['ALTER SCHEMA "a" OWNER TO "o"', q{COMMENT ON SCHEMA "a" IS 'c'}, 'ALTER SCHEMA "a" RENAME TO "b"'],
        'owner and comment before the rename';
    is_deeply [$schema->alter($dbh, {'name' => 'a'}, {'comment' => undef})], ['COMMENT ON SCHEMA "a" IS NULL'], 'remove comment';
    is_deeply [$schema->alter($dbh, {'name' => 'a'}, {'comment' => ''})],    ['COMMENT ON SCHEMA "a" IS NULL'], 'empty comment';
    is error_of(sub { $schema->alter($dbh, {'name' => 'a'}, {'name' => 'a'}); })->error, 'Nothing to change', 'same name';
    is error_of(sub { $schema->alter($dbh, {'name' => 'a'}, {}); })->status,             422,                 'no changes';
    is error_of(sub { $schema->alter($dbh, {'name' => 'pg_catalog'}, {'name' => 'x'}); })->error,
        'System schemas cannot be changed', 'system schema';
    is error_of(sub { $schema->alter($dbh, {'name' => 'information_schema'}, {'comment' => 'x'}); })->status, 422,
        'information_schema';
    ok error_of(sub { $schema->alter($dbh, {'name' => 'a'}, {'name'  => 'pg_x'}); }), 'rename to reserved prefix';
    ok error_of(sub { $schema->alter($dbh, {'name' => 'a'}, {'owner' => ''}); }),     'owner cannot be empty';
};

subtest 'drop schema' => sub {
    is_deeply [$schema->drop($dbh, {'name' => 'a"b'}, {})],               ['DROP SCHEMA "a""b"'],      'restrict';
    is_deeply [$schema->drop($dbh, {'name' => 'a'},   {'cascade' => 1})], ['DROP SCHEMA "a" CASCADE'], 'cascade';
    ok error_of(sub { $schema->drop($dbh, {'name' => 'pg_toast'}, {}); }), 'system schema';
    ok error_of(sub { $schema->drop($dbh, {},                     {}); }), 'name required';
};

subtest 'create database' => sub {
    my $database = ddl_kind('database');
    is $database->level, 'server', 'server level';
    ok !$database->transactional, 'not in a transaction';
    is_deeply [$database->create($dbh, {'name' => 'app'})], ['CREATE DATABASE "app"'], 'minimal';
    my %all = (
        'name'             => 'App "2"',
        'owner'            => 'bob',
        'template'         => 'template0',
        'encoding'         => 'UTF8',
        'lc_collate'       => 'de_DE.UTF-8',
        'lc_ctype'         => 'de_DE.UTF-8',
        'tablespace'       => 'fast',
        'connection_limit' => '10',
        'comment'          => q{Bob's},
    );
    is_deeply [$database->create($dbh, \%all)],
        [
        q{CREATE DATABASE "App ""2""" WITH OWNER = "bob" TEMPLATE = "template0" ENCODING = 'UTF8' } .
            q{LC_COLLATE = 'de_DE.UTF-8' LC_CTYPE = 'de_DE.UTF-8' TABLESPACE = "fast" CONNECTION LIMIT = 10},
        q{COMMENT ON DATABASE "App ""2""" IS 'Bob''s'},
        ],
        'all options';
    is_deeply [$database->create($dbh, {'name' => 'i', 'locale_provider' => 'icu', 'icu_locale' => 'de-DE', 'template' => 'template0'})],
        [q{CREATE DATABASE "i" WITH TEMPLATE = "template0" LOCALE_PROVIDER = icu ICU_LOCALE = 'de-DE'}], 'ICU';

    like error_of(sub { $database->create($dbh, {'name' => 'x', 'encoding' => q{UTF8' OWNER x}}); })->fields->{'encoding'},
        qr/\Amust\ be\ one\ of:\ UTF8,/x, 'encoding whitelist';
    ok error_of(sub { $database->create($dbh, {'name' => 'x', 'lc_collate'       => q{de' x}}); }),  'locale pattern';
    ok error_of(sub { $database->create($dbh, {'name' => 'x', 'locale_provider'  => 'builtin'}); }), 'provider whitelist';
    ok error_of(sub { $database->create($dbh, {'name' => 'x', 'icu_locale'       => 'de'}); }),      'ICU locale needs provider';
    ok error_of(sub { $database->create($dbh, {'name' => 'x', 'locale_provider'  => 'icu'}); }),     'provider icu needs locale';
    ok error_of(sub { $database->create($dbh, {'name' => 'x', 'connection_limit' => '1; DROP'}); }), 'limit is an integer';
    ok error_of(sub { $database->create($dbh, {'name' => 'x', 'connection_limit' => -2}); }),        'limit >= -1';
};

subtest 'alter and drop database' => sub {
    my $database = ddl_kind('database');
    my %changes  = (
        'name'              => 'b',
        'owner'             => 'o',
        'connection_limit'  => 5,
        'allow_connections' => Mojo::JSON->false,
        'is_template'       => 'true',
        'tablespace'        => 'ts',
        'comment'           => undef,
    );
    is_deeply [$database->alter($dbh, {'name' => 'a'}, \%changes)],
        [
        'ALTER DATABASE "a" OWNER TO "o"',
        'ALTER DATABASE "a" WITH ALLOW_CONNECTIONS false CONNECTION LIMIT 5 IS_TEMPLATE true',
        'ALTER DATABASE "a" SET TABLESPACE "ts"',
        'COMMENT ON DATABASE "a" IS NULL',
        'ALTER DATABASE "a" RENAME TO "b"',
        ],
        'all changes, rename last';
    is_deeply [$database->alter($dbh, {'name' => 'a'}, {'connection_limit' => undef})],
        ['ALTER DATABASE "a" WITH CONNECTION LIMIT -1'], 'no limit';
    ok error_of(sub { $database->alter($dbh, {'name' => 'a'}, {'is_template' => 'maybe'}); }), 'boolean';
    is error_of(sub { $database->alter($dbh, {'name' => 'postgres'}, {'name' => 'x'}); })->error,
        'The maintenance database cannot be renamed, moved or dropped', 'maintenance database not renamed';
    is_deeply [$database->alter($dbh, {'name' => 'postgres'}, {'comment' => 'x'})], [q{COMMENT ON DATABASE "postgres" IS 'x'}],
        'maintenance database may get a comment';

    is_deeply [$database->drop($dbh, {'name' => 'a'}, {})],             ['DROP DATABASE "a"'],              'drop';
    is_deeply [$database->drop($dbh, {'name' => 'a'}, {'force' => 1})], ['DROP DATABASE "a" WITH (FORCE)'], 'force';
    ok error_of(sub { $database->drop($dbh, {'name' => 'postgres'}, {}); }), 'maintenance database not dropped';

    my $connmgr = FakeConnMgr->new;
    my $context = {'connmgr' => $connmgr, 'user_id' => 1, 'server_id' => 2};
    $database->prepare($context, 'alter', {'name' => 'a'}, {'comment' => 'x'});
    is scalar @{$connmgr->{'released'}}, 0, 'comment keeps connections';
    $database->prepare($context, 'alter', {'name' => 'a'}, {'name' => 'b'});
    $database->prepare($context, 'drop',  {'name' => 'c'}, {});
    is_deeply $connmgr->{'released'}, [[1, 2, 'a'], [1, 2, 'c']], 'rename and drop release own pools';
};

subtest 'create table' => sub {
    my $table = ddl_kind('table');
    ok $table->transactional, 'one transaction';
    is_deeply [$table->create($dbh, {'schema' => 'public', 'name' => 'empty'})], ['CREATE TABLE "public"."empty" ()'], 'no columns';

    my %values = (
        'schema'     => 'app',
        'name'       => 'Order "1"',
        'owner'      => 'bob',
        'comment'    => q{Bob's orders},
        'unlogged'   => Mojo::JSON->true,
        'tablespace' => 'fast',
        'partition'  => {'method' => 'range', 'columns' => ['created']},
        'columns'    => [
            {'name' => 'id', '_sql_type' => 'bigint', 'identity' => 'always', 'primary_key' => 1},
            {
                'name'        => 'created', '_sql_type' => 'timestamp(3) with time zone', 'not_null' => 'true', 'default' => 'now()',
                'primary_key' => 1,
            },
            {'name' => 'note', '_sql_type' => 'text', 'default' => q{'it''s; fine'}, 'comment' => 'Free text'},
        ],
    );
    is_deeply [$table->create($dbh, \%values)],
        [
        qq{CREATE UNLOGGED TABLE "app"."Order ""1""" (\n} .
            qq{    "id" bigint GENERATED ALWAYS AS IDENTITY,\n} .
            qq{    "created" timestamp(3) with time zone NOT NULL DEFAULT (now()),\n} .
            qq{    "note" text DEFAULT ('it''s; fine'),\n} .
            qq{    PRIMARY KEY ("id", "created")\n} .
            q{) PARTITION BY RANGE ("created") TABLESPACE "fast"},
        'ALTER TABLE "app"."Order ""1""" OWNER TO "bob"',
        q{COMMENT ON TABLE "app"."Order ""1""" IS 'Bob''s orders'},
        q{COMMENT ON COLUMN "app"."Order ""1"""."note" IS 'Free text'},
        ],
        'all options, semicolon inside a string literal is fine';

    my sub field_error ($values) {
        my $err = error_of(sub { $table->create($dbh, {'schema' => 's', 'name' => 't', %{$values}}); });
        return $err ? join(',', sort keys %{$err->fields // {}}) : undef;
    }
    is field_error({'columns' => [{'name' => 'a', 'type' => 'int'}]}), 'columns.0.type', 'type must be validated first';
    is field_error({'columns' => [{'name' => 'a', '_sql_type' => 'int'}, {'name' => 'a', '_sql_type' => 'int'}]}),
        'columns.1.name', 'duplicate column';
    is field_error({'columns' => [{'name' => 'a', '_sql_type' => 'int', 'default' => '1); DROP TABLE x; --'}]}),
        'columns.0.default', 'statement separator in default';
    is field_error({'columns' => [{'name' => 'a', '_sql_type' => 'int', 'default'  => '1 /* x */'}]}), 'columns.0.default', 'comment';
    is field_error({'columns' => [{'name' => 'a', '_sql_type' => 'int', 'default'  => q{'open}}]}),    'columns.0.default', 'open quote';
    is field_error({'columns' => [{'name' => 'a', '_sql_type' => 'int', 'identity' => 'always', 'default' => '1'}]}),
        'columns.0.default', 'identity and default';
    is field_error({'columns' => [{'name' => 'a', '_sql_type' => 'int', 'identity' => 'sometimes'}]}), 'columns.0.identity',
        'identity kind';
    is field_error({'columns' => [{'name' => 'a', '_sql_type' => 'int'}], 'partition' => {'method' => 'tree', 'columns' => ['a']}}),
        'partition.method', 'partition method';
    is field_error({'columns' => [{'name' => 'a', '_sql_type' => 'int'}], 'partition' => {'method' => 'list', 'columns' => ['b']}}),
        'partition.columns', 'partition key must be a column';
    is field_error({'columns' => 'x'}), 'columns', 'columns must be a list';
};

subtest 'type names' => sub {
    my %cases = (
        'integer'                  => ['integer',                  undef,  0],
        ' varchar ( 20 ) '         => ['varchar',                  '20',   0],
        'numeric(10, 2)'           => ['numeric',                  '10,2', 0],
        'text[]'                   => ['text',                     undef,  1],
        'varchar(5)[][]'           => ['varchar',                  '5',    2],
        'timestamp with time zone' => ['timestamp with time zone', undef,  0],
        '"My Type"'                => ['"My Type"',                undef,  0],
        'public.mood'              => ['public.mood',              undef,  0],
    );
    for my $text (sort keys %cases) {
        is_deeply [Gagnastjori::Service::DDL::Table::parse_type('t', $text, undef)], $cases{$text}, "parse $text";
    }
    is_deeply [Gagnastjori::Service::DDL::Table::parse_type('t', 'varchar', '30')], ['varchar', '30', 0], 'separate length';
    ok error_of(sub { Gagnastjori::Service::DDL::Table::parse_type('t', 'int); DROP', undef); }), 'parenthesis rejected';
    ok error_of(sub { Gagnastjori::Service::DDL::Table::parse_type('t', 'varchar',    'x'); }),   'bad length';
    ok error_of(sub { Gagnastjori::Service::DDL::Table::parse_type('t', '',           undef); }), 'empty';
    is Gagnastjori::Service::DDL::Table::type_with_modifiers('timestamp with time zone', '3'), 'timestamp(3) with time zone',
        'timestamp precision';
    is Gagnastjori::Service::DDL::Table::type_with_modifiers('time without time zone', '0'),  'time(0) without time zone', 'time precision';
    is Gagnastjori::Service::DDL::Table::type_with_modifiers('character varying',      '20'), 'character varying(20)',     'length';
};

subtest 'alter, drop, truncate table' => sub {
    my $table = ddl_kind('table');
    is_deeply [$table->alter($dbh, {'schema' => 'a', 'name' => 't'}, {'owner' => 'o', 'comment' => '', 'name' => 'u', 'schema' => 'b'})],
        [
        'ALTER TABLE "a"."t" OWNER TO "o"',
        'COMMENT ON TABLE "a"."t" IS NULL',
        'ALTER TABLE "a"."t" RENAME TO "u"',
        'ALTER TABLE "a"."u" SET SCHEMA "b"',
        ],
        'rename before moving';
    is error_of(sub { $table->alter($dbh, {'schema' => 'a', 'name' => 't'}, {'name' => 't', 'schema' => 'a'}); })->error,
        'Nothing to change', 'unchanged';
    ok error_of(sub { $table->alter($dbh, {'name' => 't'}, {'name' => 'x'}); }), 'schema required';
    is_deeply [$table->drop($dbh, {'schema' => 'a', 'name' => 't'}, {'cascade' => 1})], ['DROP TABLE "a"."t" CASCADE'], 'drop';
    is_deeply [$table->action($dbh, 'truncate', {'schema' => 'a', 'name' => 't'}, {})], ['TRUNCATE TABLE "a"."t"'],     'truncate';
    is_deeply [
        $table->action($dbh, 'truncate', {'schema' => 'a', 'name' => 't'}, {'restart_identity' => Mojo::JSON->true, 'cascade' => 'true'}),
        ],
        ['TRUNCATE TABLE "a"."t" RESTART IDENTITY CASCADE'], 'truncate options';
    ok error_of(sub { $table->action($dbh, 'vacuum', {'schema' => 'a', 'name' => 't'}, {}); }), 'unknown action';
};

subtest 'columns' => sub {
    my $column = ddl_kind('column');
    my %target = ('schema' => 'app', 'table' => 'T 1', 'name' => 'c');
    is_deeply [$column->create($dbh, {%target, '_sql_type' => 'integer', 'not_null' => 1, 'default' => '0', 'comment' => 'x'})],
        ['ALTER TABLE "app"."T 1" ADD COLUMN "c" integer NOT NULL DEFAULT (0)', q{COMMENT ON COLUMN "app"."T 1"."c" IS 'x'}], 'add';
    is_deeply [$column->create($dbh, {%target, '_sql_type' => 'bigint', 'identity' => 'always'})],
        ['ALTER TABLE "app"."T 1" ADD COLUMN "c" bigint GENERATED ALWAYS AS IDENTITY'], 'identity';
    ok error_of(sub { $column->create($dbh, {%target, 'type' => 'int'}); }), 'type must be resolved';
    is_deeply [
        $column->alter(
            $dbh, \%target,
            {
                '_sql_type' => 'bigint', 'type'    => 'bigint', 'using' => 'c::bigint', 'not_null' => Mojo::JSON->false,
                'default'   => undef,    'comment' => '',       'name'  => 'd',
            },
        ),
        ],
        [
        'ALTER TABLE "app"."T 1" ALTER COLUMN "c" TYPE bigint USING c::bigint',
        'ALTER TABLE "app"."T 1" ALTER COLUMN "c" DROP NOT NULL',
        'ALTER TABLE "app"."T 1" ALTER COLUMN "c" DROP DEFAULT',
        'COMMENT ON COLUMN "app"."T 1"."c" IS NULL',
        'ALTER TABLE "app"."T 1" RENAME COLUMN "c" TO "d"',
        ],
        'all changes, rename last';
    is_deeply [$column->alter($dbh, \%target, {'default' => q{'a'}, 'not_null' => 'true'})],
        ['ALTER TABLE "app"."T 1" ALTER COLUMN "c" SET NOT NULL', q{ALTER TABLE "app"."T 1" ALTER COLUMN "c" SET DEFAULT 'a'}],
        'set default and not null';
    ok error_of(sub { $column->alter($dbh, \%target, {'type'      => 'int'}); }), 'type change must be resolved';
    ok error_of(sub { $column->alter($dbh, \%target, {'_sql_type' => 'int', 'type' => 'int', 'using' => '1; DROP'}); }), 'USING checked';
    is_deeply [$column->drop($dbh, \%target, {'cascade' => 1})], ['ALTER TABLE "app"."T 1" DROP COLUMN "c" CASCADE'], 'drop';
};

subtest 'constraints' => sub {
    my $constraint = ddl_kind('constraint');
    my %table      = ('schema' => 'app', 'table' => 't');
    is_deeply [$constraint->create($dbh, {%table, 'type' => 'primary_key', 'columns' => ['a', 'b']})],
        ['ALTER TABLE "app"."t" ADD PRIMARY KEY ("a", "b")'], 'primary key without name';
    is_deeply [
        $constraint->create(
            $dbh,
            {%table, 'name' => 'u', 'type' => 'unique', 'columns' => ['a'], 'deferrable' => 1, 'initially_deferred' => 1, 'comment' => 'c'},
        ),
        ],
        [
        'ALTER TABLE "app"."t" ADD CONSTRAINT "u" UNIQUE ("a") DEFERRABLE INITIALLY DEFERRED',
        q{COMMENT ON CONSTRAINT "u" ON "app"."t" IS 'c'},
        ],
        'unique, deferrable, comment';
    is_deeply [
        $constraint->create(
            $dbh,
            {
                %table, 'name' => 'fk', 'type' => 'foreign_key', 'columns' => ['customer_id'], 'ref_table' => 'customer',
                'ref_columns' => ['id'], 'on_delete' => 'cascade', 'on_update' => 'set_null', 'not_valid' => 1,
            },
        ),
        ],
        [
'ALTER TABLE "app"."t" ADD CONSTRAINT "fk" FOREIGN KEY ("customer_id") REFERENCES "app"."customer" ("id") ON DELETE CASCADE ON UPDATE SET NULL NOT VALID',
        ],
        'foreign key, referenced schema defaults to the table schema';
    is_deeply [$constraint->create($dbh, {%table, 'type' => 'check', 'expression' => q{price >= 0 AND note <> ';'}})],
        [q{ALTER TABLE "app"."t" ADD CHECK (price >= 0 AND note <> ';')}], 'check';
    ok error_of(sub { $constraint->create($dbh, {%table, 'type' => 'check', 'expression' => '1); DROP TABLE x; --'}); }),
        'check expression';
    ok error_of(sub { $constraint->create($dbh, {%table, 'type' => 'exclusion', 'columns' => ['a']}); }), 'type whitelist';
    ok error_of(sub { $constraint->create($dbh, {%table, 'type' => 'unique',    'columns' => []}); }),    'columns required';
    ok error_of(sub { $constraint->create($dbh, {%table, 'type' => 'unique',    'columns' => ['a'], 'not_valid' => 1}); }),
        'NOT VALID only fk/check';
    ok error_of(sub { $constraint->create($dbh, {%table, 'type' => 'check', 'expression' => 'x', 'deferrable' => 1}); }),
        'check not deferrable';
    ok error_of(sub {
        $constraint->create($dbh, {%table, 'type' => 'foreign_key', 'columns' => ['a'], 'ref_table' => 'b', 'on_delete' => 'explode'});
        }),
        'referential action whitelist';
    ok error_of(sub { $constraint->create($dbh, {%table, 'type' => 'unique', 'columns' => ['a'], 'comment' => 'x'}); }),
        'comment needs a name';

    my %target = (%table, 'name' => 'fk');
    is_deeply [$constraint->alter($dbh, \%target, {'name' => 'fk2', 'comment' => undef})],
        ['COMMENT ON CONSTRAINT "fk" ON "app"."t" IS NULL', 'ALTER TABLE "app"."t" RENAME CONSTRAINT "fk" TO "fk2"'], 'alter';
    is_deeply [$constraint->action($dbh, 'validate', \%target, {})], ['ALTER TABLE "app"."t" VALIDATE CONSTRAINT "fk"'], 'validate';
    is_deeply [$constraint->drop($dbh, \%target, {})], ['ALTER TABLE "app"."t" DROP CONSTRAINT "fk"'], 'drop';
    is_deeply [$constraint->drop($dbh, \%target, {'cascade' => 1})], ['ALTER TABLE "app"."t" DROP CONSTRAINT "fk" CASCADE'], 'drop cascade';
    is_deeply [$constraint->alter($dbh, \%target, {'comment' => ''})], ['COMMENT ON CONSTRAINT "fk" ON "app"."t" IS NULL'],
        'empty comment removes it';
    is_deeply [$constraint->alter($dbh, \%target, {'comment' => 'c', 'name' => 'fk'})], [q{COMMENT ON CONSTRAINT "fk" ON "app"."t" IS 'c'}],
        'same name is not renamed';
    is error_of(sub { $constraint->alter($dbh, \%target, {'name' => 'fk'}); })->error, 'Nothing to change', 'only the same name';
    is error_of(sub { $constraint->alter($dbh, \%target, {}); })->error,               'Nothing to change', 'no changes';
    is error_of(sub { $constraint->drop($dbh, ['fk'], {}); })->fields->{'target'}, 'must be an object', 'target must be an object';
    ok error_of(sub { $constraint->action($dbh, 'enable', \%target, {}); }), 'unknown action';
    is error_of(sub { $constraint->create($dbh, {%table, 'type' => 'unique', 'columns' => ['a'], 'ref_table' => 'b'}); })
        ->fields->{'ref_table'},
        'only for foreign keys', 'ref_table only for foreign keys';
    is error_of(sub { $constraint->create($dbh, {%table, 'type' => 'unique', 'columns' => 'a'}); })->fields->{'columns'},
        'is required', 'columns must be a list';
    is_deeply [
        $constraint->create(
            $dbh, {
                %table, 'type' => 'foreign_key', 'columns' => ['a'], 'ref_schema' => 'ref', 'ref_table' => 'b',
                'ref_columns' => '', 'on_delete' => '', 'deferrable' => 1, 'initially_deferred' => 0,
            },
        ),
        ],
        ['ALTER TABLE "app"."t" ADD FOREIGN KEY ("a") REFERENCES "ref"."b" DEFERRABLE'],
        'explicit referenced schema, primary key of the target, empty action ignored';
    is_deeply [
        $constraint->create(
            $dbh, {
                %table, 'name' => 'ck', 'type' => 'check', 'expression' => 'a > 0', 'not_valid' => Mojo::JSON->true,
                'comment' => '',
            },
        ),
        ],
        ['ALTER TABLE "app"."t" ADD CONSTRAINT "ck" CHECK (a > 0) NOT VALID'], 'check NOT VALID, empty comment ignored';
    my $options;
    $constraint->options_p(undef, {}, sub ($place) { return 1; })->then(sub ($result) {
        $options = $result;
    })->wait;
    is_deeply $options->{'types'}, [qw(primary_key unique foreign_key check)], 'options: types';
    ok scalar(grep { $_ eq 'cascade' } @{$options->{'referential_actions'}}), 'options: referential actions';
};

subtest 'indexes' => sub {
    my $index = ddl_kind('index');
    is_deeply [$index->create($dbh, {'schema' => 'app', 'table' => 't', 'keys' => [{'column' => 'a'}]})],
        ['CREATE INDEX ON "app"."t" USING btree ("a")'], 'minimal';
    is_deeply [
        $index->create(
            $dbh,
            {
                'schema'  => 'app', 'table' => 't', 'name' => 'i', 'unique' => 1, 'method' => 'btree', 'concurrently' => 1,
                'keys'    => [{'column' => 'a', 'order' => 'desc', 'nulls' => 'last'}, {'expression' => 'lower(b)'}],
                'include' => ['c'], 'tablespace' => 'fast', 'where' => q{deleted IS NULL}, 'comment' => 'x',
            },
        ),
        ],
        [
'CREATE UNIQUE INDEX CONCURRENTLY "i" ON "app"."t" USING btree ("a" DESC NULLS LAST, (lower(b))) INCLUDE ("c") TABLESPACE "fast" WHERE deleted IS NULL',
        q{COMMENT ON INDEX "app"."i" IS 'x'},
        ],
        'all options';
    ok error_of(sub { $index->create($dbh, {'schema' => 'a', 'table' => 't', 'keys' => []}); }), 'keys required';
    ok error_of(sub { $index->create($dbh, {'schema' => 'a', 'table' => 't', 'keys' => [{'column' => 'a'}], 'method' => 'rtree'}); }),
        'method';
    ok error_of(sub { $index->create($dbh, {'schema' => 'a', 'table' => 't', 'keys' => [{'expression' => 'a); DROP'}]}); }), 'expression';
    ok error_of(sub { $index->create($dbh, {'schema' => 'a', 'table' => 't', 'keys' => [{'column' => 'a', 'order' => 'up'}]}); }), 'order';

    ok $index->transactional({'action'  => 'create',  'request' => {'values'       => {}}}),                    'create in a transaction';
    ok !$index->transactional({'action' => 'create',  'request' => {'values'       => {'concurrently' => 1}}}), 'CONCURRENTLY not';
    ok !$index->transactional({'action' => 'drop',    'request' => {'concurrently' => 1}}),                     'drop CONCURRENTLY not';
    ok !$index->transactional({'action' => 'reindex', 'request' => {'options'      => {'concurrently' => 1}}}), 'reindex CONCURRENTLY not';

    my %target = ('schema' => 'app', 'name' => 'i');
    is_deeply [$index->alter($dbh, \%target, {'tablespace' => 'ts', 'comment' => 'c', 'name' => 'j'})],
        ['ALTER INDEX "app"."i" SET TABLESPACE "ts"', q{COMMENT ON INDEX "app"."i" IS 'c'}, 'ALTER INDEX "app"."i" RENAME TO "j"'], 'alter';
    is_deeply [$index->action($dbh, 'reindex', \%target, {'concurrently' => Mojo::JSON->true})], ['REINDEX INDEX CONCURRENTLY "app"."i"'],
        'reindex';
    is_deeply [$index->drop($dbh, \%target, {'concurrently' => 1})], ['DROP INDEX CONCURRENTLY "app"."i"'], 'drop concurrently';
    ok error_of(sub { $index->drop($dbh, \%target, {'concurrently' => 1, 'cascade' => 1}); }), 'not both';
};

subtest 'views' => sub {
    my $view   = ddl_kind('view');
    my %target = ('schema' => 'app', 'name' => 'v');
    is_deeply [
        $view->create($dbh, {%target, 'definition' => 'SELECT 1 AS x;', 'security_invoker' => 'true', 'owner' => 'o', 'comment' => 'c'}),
        ],
        [
        qq{CREATE VIEW "app"."v" WITH (security_invoker = true) AS\nSELECT 1 AS x}, 'ALTER VIEW "app"."v" OWNER TO "o"',
        q{COMMENT ON VIEW "app"."v" IS 'c'},
        ],
        'create';
    ok error_of(sub { $view->create($dbh, {%target, 'definition' => 'SELECT 1; SELECT 2'}); }), 'single statement';
    ok error_of(sub { $view->create($dbh, {%target, 'definition' => 'SELECT 1', 'check_option' => 'global'}); }), 'check option whitelist';
    is_deeply [
        $view->alter(
            $dbh, \%target, {'definition' => 'SELECT 2 AS x', '_current_options' => {'check_option' => 'local'}, 'security_barrier' => 1},
        ),
        ],
        [qq{CREATE OR REPLACE VIEW "app"."v" WITH (check_option = local, security_barrier = true) AS\nSELECT 2 AS x}],
        'replace keeps current options';
    is_deeply [$view->alter($dbh, \%target, {'security_barrier' => 1, 'check_option' => ''})],
        ['ALTER VIEW "app"."v" SET (security_barrier = true)', 'ALTER VIEW "app"."v" RESET (check_option)'], 'options only';
    is_deeply [$view->alter($dbh, \%target, {'name' => 'w', 'schema' => 'b'})],
        ['ALTER VIEW "app"."v" RENAME TO "w"', 'ALTER VIEW "app"."w" SET SCHEMA "b"'], 'rename and move';
    is_deeply [$view->drop($dbh, \%target, {'cascade' => 1})], ['DROP VIEW "app"."v" CASCADE'], 'drop';

    # Views whose query is checked (Controller::DDL), where the statement that defines them puts them
    is_deeply [$view->defined_views('create', {%target, 'definition' => 'SELECT 1'})], [\%target], 'created view';
    is_deeply [$view->defined_views('alter',  \%target, {'definition' => 'SELECT 1'})], [\%target], 'changed definition';
    is_deeply [$view->defined_views('alter',  \%target, {'definition' => 'SELECT 1', 'name' => 'w', 'schema' => 'b'})],
        [\%target], 'renamed and moved only afterwards';
    is_deeply [$view->defined_views('alter', \%target, {'name' => 'w'})],                            [],         'no definition, no check';
    is_deeply [$view->defined_views('drop', \%target)],                                              [],         'drop';
    is_deeply [ddl_kind('matview')->defined_views('create', {%target, 'definition' => 'SELECT 1'})], [\%target], 'materialized view';

    for my $kind (map { ddl_kind($_) } qw(view matview)) {
        my %changes =
            ('definition' => 'SELECT 1', 'name' => 'w', '_keep' => {'populated' => 1, 'indexes' => ['CREATE INDEX i ON app.v (x)']});
        my @create = $kind->create($dbh, {%target, 'definition' => 'SELECT 1', 'owner' => 'o', 'comment' => 'CREATE VIEW x'});
        is_deeply [map { $kind->defines_view($_) ? 1 : 0 } @create], [1, (0) x $#create], "$kind: defining statement of create";
        is scalar(grep { $kind->defines_view($_) } $kind->alter($dbh, \%target, \%changes)), 1, 'one in alter';
        is scalar(grep { $kind->defines_view($_) } $kind->alter($dbh, \%target, {'name' => 'w'}), $kind->drop($dbh, \%target, {})), 0,
            'none without a definition';
    }
};

subtest 'materialized views' => sub {
    my $matview = ddl_kind('matview');
    my %target  = ('schema' => 'app', 'name' => 'm');
    is_deeply [$matview->create($dbh, {%target, 'definition' => 'SELECT 1', 'tablespace' => 'ts', 'with_data' => 'false'})],
        [qq{CREATE MATERIALIZED VIEW "app"."m" TABLESPACE "ts" AS\nSELECT 1\nWITH NO DATA}], 'create without data';
    my %keep = (
        'owner' => 'o', 'comment' => 'c', 'tablespace' => undef, 'populated' => 1,
        'indexes' => ['CREATE INDEX i ON app.m USING btree (x)'], 'index_comments' => ['ic'], 'index_names' => ['i'],
    );
    is_deeply [$matview->alter($dbh, \%target, {'definition' => 'SELECT 2 AS x', '_keep' => \%keep})],
        [
        'DROP MATERIALIZED VIEW "app"."m"',
        qq{CREATE MATERIALIZED VIEW "app"."m" AS\nSELECT 2 AS x\nWITH NO DATA},
        'REFRESH MATERIALIZED VIEW "app"."m"',
        'ALTER MATERIALIZED VIEW "app"."m" OWNER TO "o"',
        q{COMMENT ON MATERIALIZED VIEW "app"."m" IS 'c'},
        'CREATE INDEX i ON app.m USING btree (x)',
        q{COMMENT ON INDEX "app"."i" IS 'ic'},
        ],
        'new definition recreates with owner, comment and indexes';
    is_deeply [$matview->action($dbh, 'refresh', \%target, {'concurrently' => Mojo::JSON->true})],
        ['REFRESH MATERIALIZED VIEW CONCURRENTLY "app"."m"'], 'refresh concurrently';
    ok error_of(sub { $matview->action($dbh, 'refresh', \%target, {'concurrently' => 1, 'with_data' => 0}); }), 'not both';
    ok !$matview->transactional({'action' => 'refresh', 'request' => {'options' => {'concurrently' => 1}}}),
        'CONCURRENTLY without transaction';
    ok $matview->transactional,                                           'transactional without request';
    ok $matview->transactional({'action' => 'refresh', 'request' => {}}), 'plain refresh in a transaction';
    is_deeply [$matview->create($dbh, {%target, 'definition' => 'SELECT 1', 'owner' => 'o', 'comment' => 'c', 'with_data' => 1})],
        [
        qq{CREATE MATERIALIZED VIEW "app"."m" AS\nSELECT 1\nWITH NO DATA}, 'REFRESH MATERIALIZED VIEW "app"."m"',
        'ALTER MATERIALIZED VIEW "app"."m" OWNER TO "o"',
        q{COMMENT ON MATERIALIZED VIEW "app"."m" IS 'c'},
        ],
        'create with owner and comment: filled apart, before the owner changes';
    my %unpopulated = (
        'owner' => 'o', 'comment' => 'old', 'tablespace' => 'ts', 'populated' => 0,
        'indexes' => ['CREATE INDEX j ON app.m USING btree (x)'], 'index_comments' => [undef], 'index_names' => ['j'],
    );
    is_deeply [
        $matview->alter(
            $dbh, \%target,
            {'definition' => 'SELECT 3 AS x', 'owner' => 'p', 'comment' => 'new', 'tablespace' => 'ts2', '_keep' => \%unpopulated},
        ),
        ],
        [
        'DROP MATERIALIZED VIEW "app"."m"',
        qq{CREATE MATERIALIZED VIEW "app"."m" TABLESPACE "ts2" AS\nSELECT 3 AS x\nWITH NO DATA},
        'ALTER MATERIALIZED VIEW "app"."m" OWNER TO "p"',
        q{COMMENT ON MATERIALIZED VIEW "app"."m" IS 'new'},
        'CREATE INDEX j ON app.m USING btree (x)',
        ],
        'changed values win over the kept ones; unpopulated stays without data; index without comment';
    is_deeply [$matview->alter($dbh, \%target, {'definition' => 'SELECT 1', '_keep' => {'populated' => 1}})],
        [
        'DROP MATERIALIZED VIEW "app"."m"', qq{CREATE MATERIALIZED VIEW "app"."m" AS\nSELECT 1\nWITH NO DATA},
        'REFRESH MATERIALIZED VIEW "app"."m"',
        ],
        'no indexes kept';
    is error_of(sub { $matview->alter($dbh, \%target, {'definition' => 'SELECT 1'}); })->fields->{'definition'},
        'could not read the current view', 'definition needs the kept state';
    is_deeply [$matview->alter($dbh, \%target, {'tablespace' => 'ts', 'owner' => 'o', 'comment' => ''})],
        [
        'ALTER MATERIALIZED VIEW "app"."m" SET TABLESPACE "ts"', 'ALTER MATERIALIZED VIEW "app"."m" OWNER TO "o"',
        'COMMENT ON MATERIALIZED VIEW "app"."m" IS NULL',
        ],
        'tablespace, owner, empty comment removes it';
    is error_of(sub { $matview->alter($dbh, \%target, {}); })->error, 'Nothing to change', 'nothing to change';
    is_deeply [$matview->drop($dbh, \%target, {})], ['DROP MATERIALIZED VIEW "app"."m"'], 'drop';
    is_deeply [$matview->drop($dbh, \%target, {'cascade' => 1})], ['DROP MATERIALIZED VIEW "app"."m" CASCADE'], 'drop cascade';
    is_deeply [$matview->action($dbh, 'refresh', \%target, {'with_data' => Mojo::JSON->false})],
        ['REFRESH MATERIALIZED VIEW "app"."m" WITH NO DATA'], 'refresh without data';
    is_deeply [$matview->action($dbh, 'refresh', \%target, {'concurrently' => 0, 'with_data' => 1})],
        ['REFRESH MATERIALIZED VIEW "app"."m"'], 'explicit defaults';
    is error_of(sub { $matview->action($dbh, 'vacuum', \%target, {}); })->fields->{'action'}, 'must be refresh', 'unknown action';
    is $matview->label({'schema' => 'app', 'name' => 'm'}),                                   'app.m',           'label';
    is_deeply [$matview->actions], ['refresh'], 'actions';
};

subtest 'sequences' => sub {
    my $sequence = ddl_kind('sequence');
    my %target   = ('schema' => 'app', 'name' => 's');
    is_deeply [$sequence->create($dbh, {%target, 'data_type' => 'integer', 'start' => ' +007 ', 'cycle' => 'true', 'owner' => 'o'})],
        ['CREATE SEQUENCE "app"."s" AS integer START WITH 7 CYCLE', 'ALTER SEQUENCE "app"."s" OWNER TO "o"'], 'create';
    is_deeply [$sequence->create($dbh, {%target, 'minvalue' => '', 'owned_by' => {'table' => 't', 'column' => 'id'}})],
        ['CREATE SEQUENCE "app"."s" OWNED BY "app"."t"."id"'], 'empty values skipped, OWNED BY in the same schema';
    is_deeply [$sequence->alter($dbh, \%target, {'maxvalue' => undef, 'cache' => '20', 'cycle' => undef, 'owned_by' => undef})],
        ['ALTER SEQUENCE "app"."s" NO MAXVALUE CACHE 20 NO CYCLE OWNED BY NONE'], 'alter: null resets';
    is_deeply [$sequence->action($dbh, 'setval', \%target, {'value' => '-9223372036854775808', 'is_called' => 'false'})],
        [q{SELECT pg_catalog.setval('"app"."s"'::pg_catalog.regclass, -9223372036854775808, false)}], 'setval at bigint minimum';
    is_deeply [$sequence->action($dbh, 'restart', \%target, {'value' => ''})], ['ALTER SEQUENCE "app"."s" RESTART'], 'restart';

    for my $bad (
        {'increment' => 0}, {'start' => '1.5'}, {'maxvalue' => '9223372036854775808'}, {'cache' => '-1'},
        {'data_type' => 'numeric'}, {'owned_by' => ['t', 'id']},
        )
    {
        my ($field) = keys %{$bad};
        is_deeply [keys %{error_of(sub { $sequence->create($dbh, {%target, %{$bad}}); })->fields}], [$field], "invalid $field";
    }
    ok error_of(sub { $sequence->action($dbh, 'setval', \%target, {}); }), 'setval needs a value';
};

subtest 'extensions' => sub {
    my $extension = ddl_kind('extension');
    is_deeply [$extension->create($dbh, {'name' => 'uuid-ossp', 'schema' => 'ext', 'version' => '1.1', 'cascade' => 'true'})],
        [q{CREATE EXTENSION "uuid-ossp" SCHEMA "ext" VERSION '1.1' CASCADE}], 'create';
    is_deeply [$extension->create($dbh, {'name' => 'hstore', 'schema' => '', 'version' => '', 'cascade' => 'false', 'comment' => 'kv'})],
        ['CREATE EXTENSION "hstore"', q{COMMENT ON EXTENSION "hstore" IS 'kv'}], 'create with defaults';
    is_deeply [$extension->alter($dbh, {'name' => 'hstore'}, {'version' => undef, 'schema' => 'public'})],
        ['ALTER EXTENSION "hstore" UPDATE', 'ALTER EXTENSION "hstore" SET SCHEMA "public"'], 'update to default, move';
    is_deeply [$extension->drop($dbh, {'name' => 'hstore'}, {'cascade' => 1})], ['DROP EXTENSION "hstore" CASCADE'], 'drop';
    is_deeply [keys %{error_of(sub { $extension->create($dbh, {'name' => 'x', 'version' => q{1'; --}}); })->fields}], ['version'],
        'bad version';
    is_deeply [keys %{error_of(sub { $extension->alter($dbh, {'name' => 'x'}, {'name' => 'y'}); })->fields}], ['name'], 'no rename';
};

subtest 'functions' => sub {
    my $function = ddl_kind('function');
    my $body     = q{CREATE OR REPLACE FUNCTION f(x int) RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN x; END; $$};
    is_deeply [$function->create($dbh, {'definition' => "  $body ;\n"})], [$body], 'one statement with dollar quoting';
    is_deeply [$function->create($dbh, {'definition' => 'CREATE PROCEDURE p() BEGIN ATOMIC SELECT 1; SELECT 2; END'})],
        ['CREATE PROCEDURE p() BEGIN ATOMIC SELECT 1; SELECT 2; END'], 'BEGIN ATOMIC body';
    for my $bad ('CREATE OR REPLACE VIEW v AS SELECT 1', "$body; DROP TABLE t", 'CREATE OR FUNCTION f()', undef) {
        ok error_of(sub { $function->create($dbh, {'definition' => $bad}); })->fields->{'definition'}, 'refused: ' . ($bad // 'undef');
    }
    my %target = ('schema' => 'app', 'name' => 'f', 'arguments' => 'ignored', '_routine' => {'kind' => 'f', 'arguments' => 'x integer'});
    is_deeply [$function->alter($dbh, \%target, {'security_definer' => 'false', 'leakproof' => 'true', 'strict' => 'false'})],
        ['ALTER FUNCTION "app"."f"(x integer) CALLED ON NULL INPUT SECURITY INVOKER LEAKPROOF'], 'attributes use the catalog signature';
    is_deeply [$function->drop($dbh, {%target, '_routine' => {'kind' => 'p', 'arguments' => 'IN x integer'}}, {'cascade' => 1})],
        ['DROP PROCEDURE "app"."f"(IN x integer) CASCADE'], 'drop procedure';
    ok error_of(sub { $function->drop($dbh, {'schema' => 'app', 'name' => 'f', 'arguments' => 'x integer'}, {}); }),
        'needs the looked up routine';
    ok error_of(sub { $function->alter($dbh, \%target, {'cost' => '-1'}); })->fields->{'cost'}, 'cost must be positive';
};

subtest 'triggers' => sub {
    my $trigger = ddl_kind('trigger');
    my %values  = (
        'schema' => 'app', 'table' => 't', 'name' => 'tr', 'timing' => 'after', 'events' => ['delete', 'insert'],
        'level' => 'statement', 'function' => {'schema' => 'app', 'name' => 'f'}, 'arguments' => [q{it's}, '1'],
    );
    is_deeply [$trigger->create($dbh, \%values)],
        [q{CREATE TRIGGER "tr" AFTER INSERT OR DELETE ON "app"."t" FOR EACH STATEMENT EXECUTE FUNCTION "app"."f"('it''s', '1')}],
        'events in catalog order, arguments as literals';
    is_deeply [$trigger->create($dbh, {%values, 'timing' => 'instead_of', 'level' => undef, 'events' => ['update'], 'arguments' => []})],
        ['CREATE TRIGGER "tr" INSTEAD OF UPDATE ON "app"."t" FOR EACH ROW EXECUTE FUNCTION "app"."f"()'],
        'INSTEAD OF, row level by default';
    my %target = ('schema' => 'app', 'table' => 't', 'name' => 'tr');
    is_deeply [$trigger->action($dbh, 'enable', \%target, {'mode' => 'replica'})], ['ALTER TABLE "app"."t" ENABLE REPLICA TRIGGER "tr"'],
        'enable replica';
    is_deeply [$trigger->action($dbh, 'disable', \%target, {})], ['ALTER TABLE "app"."t" DISABLE TRIGGER "tr"'], 'disable';
    ok error_of(sub { $trigger->create($dbh, {%values, 'when' => 'x -- comment'}); })->fields->{'when'}, 'WHEN is one expression';
    ok error_of(sub { $trigger->alter($dbh, \%target, {'name' => 'tr'}); }),                             'same name: nothing to change';
    is_deeply [$trigger->alter($dbh, \%target, {'name' => 'tr2', 'comment' => ''})],
        ['COMMENT ON TRIGGER "tr" ON "app"."t" IS NULL', 'ALTER TRIGGER "tr" ON "app"."t" RENAME TO "tr2"'], 'rename, remove comment';
    is_deeply [$trigger->alter($dbh, \%target, {'comment' => 'c', 'name' => 'tr'})], [q{COMMENT ON TRIGGER "tr" ON "app"."t" IS 'c'}],
        'comment, same name';
    is error_of(sub { $trigger->alter($dbh, \%target, {}); })->error, 'Nothing to change', 'no changes';
    is_deeply [$trigger->drop($dbh, \%target, {})],               ['DROP TRIGGER "tr" ON "app"."t"'],         'drop';
    is_deeply [$trigger->drop($dbh, \%target, {'cascade' => 1})], ['DROP TRIGGER "tr" ON "app"."t" CASCADE'], 'drop cascade';
    is_deeply [$trigger->action($dbh, 'enable', \%target, {})], ['ALTER TABLE "app"."t" ENABLE TRIGGER "tr"'], 'enable (origin)';
    is_deeply [$trigger->action($dbh, 'enable', \%target, {'mode' => 'always'})], ['ALTER TABLE "app"."t" ENABLE ALWAYS TRIGGER "tr"'],
        'enable always';
    is error_of(sub { $trigger->action($dbh, 'fire', \%target, {}); })->fields->{'action'}, 'must be enable or disable', 'unknown action';
    ok error_of(sub { $trigger->action($dbh, 'enable', \%target, {'mode' => 'never'}); }), 'unknown mode';
    is error_of(sub { $trigger->drop($dbh, 'tr', {}); })->fields->{'target'}, 'must be an object', 'target must be an object';
    is $trigger->label(\%target),                                             'tr ON app.t',       'label';
    is $trigger->label({'schema' => 'app', 'table' => 't'}),                  ' ON app.t',         'label without name';
    ok $trigger->transactional, 'transactional';

    is_deeply [
        $trigger->create(
            $dbh, {
                %values, 'timing' => 'before', 'level' => 'row', 'events' => ['update', 'insert'],
                'update_columns' => ['a', 'b'], 'when' => 'NEW.a IS DISTINCT FROM OLD.a', 'arguments' => undef, 'comment' => 'c',
            },
        ),
        ],
        [
q{CREATE TRIGGER "tr" BEFORE INSERT OR UPDATE OF "a", "b" ON "app"."t" FOR EACH ROW WHEN (NEW.a IS DISTINCT FROM OLD.a) EXECUTE FUNCTION "app"."f"()},
        q{COMMENT ON TRIGGER "tr" ON "app"."t" IS 'c'},
        ],
        'UPDATE OF columns, WHEN, comment';
    is_deeply [$trigger->create($dbh, {%values, 'when' => '', 'comment' => ''})],
        [q{CREATE TRIGGER "tr" AFTER INSERT OR DELETE ON "app"."t" FOR EACH STATEMENT EXECUTE FUNCTION "app"."f"('it''s', '1')}],
        'empty WHEN and comment are ignored';
    my %instead = (%values, 'timing' => 'instead_of', 'events' => ['update'], 'arguments' => []);
    is error_of(sub { $trigger->create($dbh, {%instead, 'level' => 'row', 'when' => 'true'}); })->fields->{'when'},
        'not possible for INSTEAD OF triggers', 'INSTEAD OF without WHEN';
    is error_of(sub { $trigger->create($dbh, {%instead, 'level' => 'statement'}); })->fields->{'level'},
        'INSTEAD OF triggers are row level', 'INSTEAD OF is row level';
    is error_of(sub { $trigger->create($dbh, {%values, 'level' => 'row', 'events' => ['truncate']}); })->fields->{'level'},
        'TRUNCATE triggers are statement level', 'TRUNCATE is statement level';
    is error_of(sub { $trigger->create($dbh, {%values, 'arguments' => [{}]}); })->fields->{'arguments'},
        'must be a list of strings', 'arguments are strings';
    is error_of(sub { $trigger->create($dbh, {%values, 'arguments' => [undef]}); })->fields->{'arguments'},
        'must be a list of strings', 'no undef arguments';
    is error_of(sub { $trigger->create($dbh, {%values, 'arguments' => 'x'}); })->fields->{'arguments'},
        'must be a list of strings', 'arguments are a list';
    is error_of(sub { $trigger->create($dbh, {%values, 'events' => []}); })->fields->{'events'}, 'choose at least one event', 'no events';
    is error_of(sub { $trigger->create($dbh, {%values, 'events' => 'insert'}); })->fields->{'events'}, 'choose at least one event',
        'events are a list';
    is error_of(sub { $trigger->create($dbh, {%values, 'update_columns' => 'a'}); })->fields->{'update_columns'},
        'must be a list of column names', 'update columns are a list';
    is error_of(sub { $trigger->create($dbh, {%values, 'update_columns' => ['a']}); })->fields->{'update_columns'},
        'only with the event UPDATE', 'update columns need UPDATE';
    is error_of(sub { $trigger->create($dbh, {%values, 'function' => 'f'}); })->fields->{'function'}, 'is required', 'function object';
};

subtest 'types' => sub {
    my $type = ddl_kind('type');
    is_deeply [
        $type->create($dbh, {'kind' => 'enum', 'schema' => 'app', 'name' => 'mood', 'values' => ['sad', q{it's ok}], 'comment' => 'm'}),
        ],
        [q{CREATE TYPE "app"."mood" AS ENUM ('sad', 'it''s ok')}, q{COMMENT ON TYPE "app"."mood" IS 'm'}], 'enum with literals';
    is_deeply [$type->create($dbh, {'kind' => 'enum', 'schema' => 'app', 'name' => 'e'})], ['CREATE TYPE "app"."e" AS ENUM ()'],
        'empty enum';
    ok error_of(sub { $type->create($dbh, {'kind' => 'enum', 'schema' => 'app', 'name' => 'e', 'values' => ['a', 'a']}); })
        ->fields->{'values.1'},
        'duplicate value';
    is_deeply [
        $type->create(
            $dbh, {
                'kind'       => 'composite', 'schema' => 'app', 'name' => 'pt', 'owner' => 'bob',
                'attributes' => [{'name' => 'x', '_sql_type' => 'integer'}, {'name' => 'y', '_sql_type' => 'numeric(10,2)'}],
            },
        ),
        ],
        [qq{CREATE TYPE "app"."pt" AS (\n    "x" integer,\n    "y" numeric(10,2)\n)}, 'ALTER TYPE "app"."pt" OWNER TO "bob"'], 'composite';
    ok error_of(sub {
        $type->create(
            $dbh,
            {'kind' => 'composite', 'schema' => 'app', 'name' => 'pt', 'attributes' => [{'name' => 'x', 'type' => 'int'}]},
        );
    })->fields->{'attributes.0.type'}, 'attribute types must be resolved';
    is_deeply [
        $type->create($dbh, {'kind' => 'range', 'schema' => 'app', 'name' => 'fr', '_subtype' => {'_sql_type' => 'double precision'}}),
        ],
        ['CREATE TYPE "app"."fr" AS RANGE (SUBTYPE = double precision)'], 'range';
    ok error_of(sub { $type->create($dbh, {'kind' => 'base', 'schema' => 'app', 'name' => 'b'}); })->fields->{'kind'}, 'no base types';

    my %enum = ('schema' => 'app', 'name' => 'mood', '_type' => {'typtype' => 'e'});
    is_deeply [$type->action($dbh, 'add_value', \%enum, {'value' => 'happy', 'after' => 'sad'})],
        [q{ALTER TYPE "app"."mood" ADD VALUE 'happy' AFTER 'sad'}], 'add value after';
    is_deeply [$type->action($dbh, 'add_value', \%enum, {'value' => 'x', 'before' => ''})], [q{ALTER TYPE "app"."mood" ADD VALUE 'x'}],
        'add at the end';
    ok error_of(sub { $type->action($dbh, 'add_value', \%enum, {'value' => 'x', 'before' => 'a', 'after' => 'b'}); }), 'before or after';
    is_deeply [$type->action($dbh, 'rename_value', \%enum, {'value' => 'sad', 'new_value' => 'blue'})],
        [q{ALTER TYPE "app"."mood" RENAME VALUE 'sad' TO 'blue'}], 'rename value';
    ok error_of(sub { $type->action($dbh, 'drop_attribute', \%enum, {'name' => 'x'}); })->fields->{'action'},
        'attributes only for composites';

    my %composite = ('schema' => 'app', 'name' => 'pt', '_type' => {'typtype' => 'c'});
    is_deeply [$type->action($dbh, 'add_attribute', \%composite, {'name' => 'z', '_sql_type' => 'text', 'cascade' => Mojo::JSON::true})],
        ['ALTER TYPE "app"."pt" ADD ATTRIBUTE "z" text CASCADE'], 'add attribute';
    is_deeply [$type->action($dbh, 'drop_attribute', \%composite, {'name' => 'z'})], ['ALTER TYPE "app"."pt" DROP ATTRIBUTE "z"'],
        'drop attribute';
    is_deeply [$type->action($dbh, 'rename_attribute', \%composite, {'name' => 'x', 'new_name' => 'xx'})],
        ['ALTER TYPE "app"."pt" RENAME ATTRIBUTE "x" TO "xx"'], 'rename attribute';
    ok error_of(sub { $type->action($dbh, 'add_value', \%composite, {'value' => 'x'}); })->fields->{'action'}, 'values only for enums';
    ok error_of(sub { $type->action($dbh, 'add_value', {'schema' => 'app', 'name' => 'mood'}, {'value' => 'x'}); }),
        'needs the looked up type';

    is_deeply [$type->alter($dbh, \%enum, {'comment' => '', 'name' => 'feeling', 'schema' => 'other'})],
        [
        'COMMENT ON TYPE "app"."mood" IS NULL', 'ALTER TYPE "app"."mood" RENAME TO "feeling"',
        'ALTER TYPE "app"."feeling" SET SCHEMA "other"',
        ],
        'comment, rename, move';
    is_deeply [$type->drop($dbh, \%enum, {'cascade' => 1})], ['DROP TYPE "app"."mood" CASCADE'], 'drop';
};

subtest 'domains' => sub {
    my $domain = ddl_kind('domain');
    is_deeply [
        $domain->create(
            $dbh, {
                'schema'      => 'app', 'name' => 'pos', '_sql_type' => 'integer', 'default' => '1', 'not_null' => Mojo::JSON::true,
                'constraints' => [{'name' => 'positive', 'check' => 'VALUE > 0'}, {'check' => 'VALUE < 100'}],
            },
        ),
        ],
        ['CREATE DOMAIN "app"."pos" AS integer DEFAULT (1) NOT NULL CONSTRAINT "positive" CHECK (VALUE > 0) CHECK (VALUE < 100)'], 'create';
    ok error_of(sub { $domain->create($dbh, {'schema' => 'app', 'name' => 'd', 'type' => 'int'}); })->fields->{'type'},
        'type must be resolved';
    ok error_of(sub {
        $domain->create(
            $dbh,
            {'schema' => 'app', 'name' => 'd', '_sql_type' => 'integer', 'constraints' => [{'check' => '1); DROP TABLE x; --'}]},
        );
    })->fields->{'constraints.0.check'}, 'check is one expression';
    my %target = ('schema' => 'app', 'name' => 'pos');
    is_deeply [$domain->alter($dbh, \%target, {'default' => undef, 'not_null' => Mojo::JSON::false, 'owner' => 'bob'})],
        ['ALTER DOMAIN "app"."pos" DROP DEFAULT', 'ALTER DOMAIN "app"."pos" DROP NOT NULL', 'ALTER DOMAIN "app"."pos" OWNER TO "bob"'],
        'drop default and NOT NULL, owner';
    is_deeply [$domain->alter($dbh, \%target, {'default' => '42', 'not_null' => 'true'})],
        ['ALTER DOMAIN "app"."pos" SET DEFAULT 42', 'ALTER DOMAIN "app"."pos" SET NOT NULL'], 'set default and NOT NULL';
    is_deeply [
        $domain->action($dbh, 'add_constraint', \%target, {'name' => 'small', 'check' => 'VALUE < 10', 'not_valid' => Mojo::JSON::true}),
        ],
        ['ALTER DOMAIN "app"."pos" ADD CONSTRAINT "small" CHECK (VALUE < 10) NOT VALID'], 'add constraint NOT VALID';
    is_deeply [$domain->action($dbh, 'validate_constraint', \%target, {'name' => 'small'})],
        ['ALTER DOMAIN "app"."pos" VALIDATE CONSTRAINT "small"'], 'validate';
    is_deeply [$domain->action($dbh, 'rename_constraint', \%target, {'name' => 'small', 'new_name' => 'tiny'})],
        ['ALTER DOMAIN "app"."pos" RENAME CONSTRAINT "small" TO "tiny"'], 'rename constraint';
    is_deeply [$domain->action($dbh, 'drop_constraint', \%target, {'name' => 'tiny', 'cascade' => 1})],
        ['ALTER DOMAIN "app"."pos" DROP CONSTRAINT "tiny" CASCADE'],
        'drop constraint';
    is_deeply [$domain->drop($dbh, \%target, {})], ['DROP DOMAIN "app"."pos"'], 'drop domain';
    ok !grep({ $_ eq 'add_value'; } $domain->actions), 'no enum actions for domains';
};

subtest 'roles' => sub {
    my $role = ddl_kind('role');
    is $role->level, 'server', 'server level';
    my @sql = $role->create(
        $dbh, {
            'name'             => 'app', 'password'    => 'secret', 'login' => Mojo::JSON::true, 'inherit' => Mojo::JSON::false,
            'connection_limit' => 5,     'valid_until' => '2030-01-31 12:00+01',
            'member_of'        => ['readers', {'name' => 'admins', 'admin_option' => 1}],
            'comment'          => 'App',
        },
    );
    my $prefix =
        q{CREATE ROLE "app" WITH LOGIN NOINHERIT CONNECTION LIMIT 5 VALID UNTIL '2030-01-31 12:00+01' PASSWORD 'SCRAM-SHA-256$4096:};
    is substr($sql[0], 0, length $prefix), $prefix, 'create with SCRAM verifier';
    my ($salt, $stored_key, $server_key) = $sql[0] =~ m{\$4096:([^\$]+)\$([^:]+):([^']+)'\z}x;
    is_deeply [map { length decode_base64($_ // '') } $salt, $stored_key, $server_key], [16, 32, 32], 'salt and keys';
    unlike $sql[0], qr/secret/x, 'no plain password';
    is_deeply [@sql[1 .. 3]], ['GRANT "readers" TO "app"', 'GRANT "admins" TO "app" WITH ADMIN OPTION', q{COMMENT ON ROLE "app" IS 'App'}],
        'memberships and comment';
    is_deeply [$role->create($dbh, {'name' => 'u', 'password' => 'pässwört'})], [q{CREATE ROLE "u" WITH PASSWORD 'pässwört'}],
        'not ASCII: PostgreSQL hashes (SASLprep)';
    is_deeply [$role->create($dbh, {'name' => 'u', 'password' => '', 'connection_limit' => '', 'valid_until' => undef})],
        ['CREATE ROLE "u"'],
        'empty values are not given';
    is $role->scram_verifier('pencil', 'x' x 16), $role->scram_verifier('pencil', 'x' x 16), 'verifier is deterministic per salt';
    isnt $role->scram_verifier('pencil'),         $role->scram_verifier('pencil'),           'random salt';

    ok error_of(sub { $role->create($dbh, {'name' => 'pg_x'}); })->fields->{'name'}, 'pg_ is reserved';
    ok error_of(sub { $role->create($dbh, {'name' => 'u', 'password' => "a\nb"}); })->fields->{'password'}, 'no control characters';
    ok error_of(sub { $role->create($dbh, {'name' => 'u', 'password' => 'md5' . ('0' x 32)}); })->fields->{'password'}, 'no MD5 lookalike';
    ok error_of(sub { $role->create($dbh, {'name' => 'u', 'valid_until' => 'tomorrow'}); })->fields->{'valid_until'},   'timestamp format';
    ok error_of(sub { $role->create($dbh, {'name' => 'u', 'login'       => 'yes'}); })->fields->{'login'},              'booleans';
    ok error_of(sub { $role->create($dbh, {'name' => 'u', 'member_of'   => [{'name' => 'g', 'admin_option' => 'x'}]}); })
        ->fields->{'member_of.0.admin_option'},
        'field of a membership';

    my %target = ('name' => 'app');
    is_deeply [
        $role->alter(
            $dbh, \%target, {'password' => undef, 'superuser' => Mojo::JSON::true, 'connection_limit' => undef, 'valid_until' => undef},
        ),
        ],
        [q{ALTER ROLE "app" WITH SUPERUSER CONNECTION LIMIT -1 VALID UNTIL 'infinity' PASSWORD NULL}], 'alter: remove limits and password';
    is_deeply [$role->alter($dbh, \%target, {'name' => 'app2', 'comment' => ''})],
        ['COMMENT ON ROLE "app" IS NULL', 'ALTER ROLE "app" RENAME TO "app2"'],
        'comment and rename';
    ok error_of(sub { $role->alter($dbh, \%target, {}); }), 'nothing to change';

    is_deeply [$role->drop($dbh, \%target, {})], ['DROP ROLE "app"'], 'drop';
    is_deeply [$role->drop($dbh, \%target, {'drop_owned' => 1})], ['DROP OWNED BY "app"', 'DROP ROLE "app"'], 'drop owned first';
    is_deeply [$role->action($dbh, 'grant', \%target, {'role' => 'g', 'admin_option' => Mojo::JSON::true})],
        ['GRANT "g" TO "app" WITH ADMIN OPTION'], 'grant';
    is_deeply [$role->action($dbh, 'revoke', \%target, {'role' => 'g', 'admin_option_only' => 1})],
        ['REVOKE ADMIN OPTION FOR "g" FROM "app"'], 'revoke admin option';
    is_deeply [$role->action($dbh, 'add_member',     \%target, {'member'    => 'm'})], ['GRANT "app" TO "m"'],    'add member';
    is_deeply [$role->action($dbh, 'remove_member',  \%target, {'member'    => 'm'})], ['REVOKE "app" FROM "m"'], 'remove member';
    is_deeply [$role->action($dbh, 'reassign_owned', \%target, {'new_owner' => 'postgres'})], ['REASSIGN OWNED BY "app" TO "postgres"'],
        'reassign';

    is $role->redact(q{CREATE ROLE "u" WITH LOGIN PASSWORD 'it''s secret'}), q{CREATE ROLE "u" WITH LOGIN PASSWORD '***'}, 'redact';
    is $role->redact(q{ALTER ROLE "x PASSWORD 'a" WITH PASSWORD 'secret'}), q{ALTER ROLE "x PASSWORD 'a" WITH PASSWORD '***'},
        'PASSWORD inside a name does not hide the literal';
    is $role->redact(q{COMMENT ON ROLE "u" IS 'my PASSWORD ''x'''}), q{COMMENT ON ROLE "u" IS 'my PASSWORD ''x'''}, 'other literals stay';
    is $role->redact(q{ALTER ROLE "u" WITH PASSWORD NULL}),          q{ALTER ROLE "u" WITH PASSWORD NULL},          'NULL stays';
    is $role->redact(undef),                                         undef,                                         'undef';
};

done_testing;

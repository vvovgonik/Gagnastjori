# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Test::Mojo;
use Gagnastjori::Plugin::Errors;

# Minimal stand-in for a DBD::Pg database handle after a failed statement
package FakeDbh { ## no critic (RequireFilenameMatchesPackage) - test double for DBD::Pg
    use v5.40;
    use feature 'signatures';
    sub new            ($class, %fields) { return bless {%fields}, $class; }
    sub state          ($self)           { return $self->{'state'}; }       ## no critic (ProhibitBuiltinHomonyms) - DBI API
    sub pg_error_field ($self, $name)    { return $self->{$name}; }
}

my $info = \&Gagnastjori::Plugin::Errors::pg_error_info;

subtest 'syntax error with handle' => sub {
    my $dbh = FakeDbh->new(
        'state'              => '42601',
        'primary'            => 'syntax error at or near "SELEC"',
        'statement_position' => '1',
    );
    my $err =
        qq{DBD::Pg::st execute failed: ERROR:  syntax error at or near "SELEC"\n} . qq{LINE 1: SELEC 1\n        ^ at lib/Foo.pm line 12.\n};
    is_deeply $info->($err, $dbh),
        {
        'status'   => 422,
        'sqlstate' => '42601',
        'error'    => 'syntax error at or near "SELEC"',
        'position' => 1,
        },
        'mapped to 422 with position';
};

subtest 'detail and hint from handle' => sub {
    my $dbh = FakeDbh->new(
        'state'   => '23505',
        'primary' => 'duplicate key value violates unique constraint "t_pkey"',
        'detail'  => 'Key (id)=(1) already exists.',
        'hint'    => '',
    );
    my $r = $info->('ignored', $dbh);
    is $r->{'status'}, 422,                            'unique violation is 422';
    is $r->{'detail'}, 'Key (id)=(1) already exists.', 'detail';
    ok !exists $r->{'hint'},      'empty hint dropped';
    ok !defined $r->{'position'}, 'no position';
};

subtest 'status mapping' => sub {
    my %cases = (
        '08006' => 400,
        '28P01' => 400,
        '3D000' => 400,
        '22012' => 422,
        '42501' => 403,
        '40P01' => 422,
        '57014' => 422,
        'P0001' => 422,
        '57P01' => 500,
        '53100' => 500,
        'XX000' => 500,
    );
    for my $state (sort keys %cases) {
        my $dbh = FakeDbh->new('state' => $state, 'primary' => 'x');
        is $info->('x', $dbh)->{'status'}, $cases{$state}, "$state => $cases{$state}";
    }
};

subtest 'connection failure without handle' => sub {
    my $err = q{DBI connect('dbname=foo;host=nowhere','bob',...) failed: } .
        qq{could not translate host name "nowhere" to address at lib/Mojo/Pg.pm line 73.\n};
    my $r = $info->($err);
    is $r->{'status'}, 400,                                                  'status is 400';
    is $r->{'error'},  'Could not connect to database server',               'error';
    is $r->{'detail'}, 'could not translate host name "nowhere" to address', 'detail';
    unlike $r->{'detail'}, qr/bob/, 'DSN/user not leaked';
};

subtest 'plain string error' => sub {
    my $r = $info->("ERROR:  something odd\nmore context at x.pl line 3.\n");
    is $r->{'status'}, 500,             'unknown is 500';
    is $r->{'error'},  'something odd', 'primary line';
    is $r->{'detail'}, 'more context',  'rest as detail';

    is $info->('ERROR: syntax error at character 17')->{'position'}, 17, 'TERSE position parsed';
};

subtest 'mis-encoded server messages are repaired' => sub {
    my $doubled = "Relation \x{c2}\x{bb}tabelle_\x{c3}\x{bc}\x{c2}\x{ab} existiert nicht"; # UTF-8 bytes flagged as chars
    my $dbh     = FakeDbh->new('state' => '42P01', 'primary' => $doubled);
    is $info->('x', $dbh)->{'error'}, "Relation \x{bb}tabelle_\x{fc}\x{ab} existiert nicht", 'double encoding fixed';

    my $bytes = "FEHLER:  Rolle \xc2\xbbx\xc2\xab existiert nicht";                        # undecoded errstr
    is $info->($bytes)->{'error'}, "Rolle \x{bb}x\x{ab} existiert nicht", 'raw UTF-8 bytes decoded';

    is Gagnastjori::Plugin::Errors::fix_text("gr\x{fc}n"),   "gr\x{fc}n",   'proper latin-1 range text untouched';
    is Gagnastjori::Plugin::Errors::fix_text("\x{263a} ok"), "\x{263a} ok", 'wide characters untouched';
};

subtest 'reply helpers' => sub {
    local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
    my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'});
    my $r    = $test->app->routes;

    $r->get(
        '/api/test/json_error' => sub ($c) {
            $c->reply->json_error(400, 'Invalid port', 'detail' => 'must be 1-65535');
        },
    );
    $r->get(
        '/api/test/pg_error' => sub ($c) {
            my $dbh = FakeDbh->new(
                'state'              => '42P01', 'primary' => 'relation "x" does not exist',
                'statement_position' => 15,
            );
            $c->reply->pg_error('ERROR: relation "x" does not exist', $dbh);
        },
    );
    $r->get(
        '/api/test/pg_error_500' => sub ($c) {
            $c->reply->pg_error("ERROR:  internal\nsecret internals");
        },
    );

    $test->get_ok('/api/test/json_error')
        ->status_is(400)
        ->json_is({'error' => 'Invalid port', 'detail' => 'must be 1-65535', 'position' => undef});

    $test->get_ok('/api/test/pg_error')
        ->status_is(422)
        ->json_is('/error'    => 'relation "x" does not exist')
        ->json_is('/position' => 15)
        ->json_is('/sqlstate' => '42P01');

    $test->app->mode('production');
    $test->get_ok('/api/test/pg_error_500')->status_is(500)->json_is('/error' => 'internal')->json_is('/detail' => undef);
};

done_testing;

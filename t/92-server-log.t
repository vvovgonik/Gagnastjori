# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Encode qw(encode);
use Mojo::IOLoop;
use Mojo::Promise;
use Mojo::Util qw(monkey_patch);
use Test::Mojo;

use Gagnastjori::Service::ServerLog qw(read_range chunk_lines log_hints valid_log_name log_format);

subtest 'range of a block' => sub {
    is_deeply [read_range(1000, undef, undef, 300)], [700,  300], 'without offset: the end of the file';
    is_deeply [read_range(100,  undef, undef, 300)], [0,    100], 'small file: all of it';
    is_deeply [read_range(1000,  0,    50,    300)], [0,    50],  'from the start';
    is_deeply [read_range(1000,  900,  300,   300)], [900,  100], 'not beyond the end';
    is_deeply [read_range(1000,  100,  5000,  300)], [100,  300], 'at most max';
    is_deeply [read_range(1000, -5,    10,    300)], [0,    10],  'not before the start';
    is_deeply [read_range(1000,  2000, 10,    300)], [1000, 0],   'beyond the end: nothing';
};

subtest 'whole lines' => sub {
    my $file = "first line\nsecond line\nthird line\n";
    my $size = length $file;
    is_deeply chunk_lines($file, 0, $size), {'text' => $file, 'start' => 0, 'end' => $size}, 'whole file';

    my $tail = substr $file, 5; # "line\nsecond line\nthird line\n"
    is_deeply chunk_lines($tail, 5, $size), {'text' => "second line\nthird line\n", 'start' => 11, 'end' => $size},
        'partial first line cut off';

    my $head = substr $file, 0, 15; # "first line\nseco"
    is_deeply chunk_lines($head, 0, $size), {'text' => "first line\n", 'start' => 0, 'end' => 11}, 'partial last line cut off';

    my $middle = substr $file, 3, 20; # "st line\nsecond line\nth"
    is_deeply chunk_lines($middle, 3, $size), {'text' => "second line\n", 'start' => 11, 'end' => 23}, 'both cut off';

    is_deeply chunk_lines('xxxxx', 3, 100), {'text' => q{}, 'start' => 3, 'end' => 8}, 'no line end: range used up';

    my $umlaut = encode('UTF-8', "a\nÄrger über Größe\nz\n");
    my $cut    = substr $umlaut, 0, 6; # ends inside "Ä…"
    is chunk_lines($cut,              0, length $umlaut)->{'text'}, "a\n",                      'a multibyte character is never split';
    is chunk_lines($umlaut,           0, length $umlaut)->{'text'}, "a\nÄrger über Größe\nz\n", 'decoded as UTF-8';
    is chunk_lines("bad \xff byte\n", 0, 10)->{'text'},             "bad \x{fffd} byte\n",      'invalid UTF-8 replaced';
};

subtest 'hints' => sub {
    is_deeply log_hints({'logging_collector' => 'off'}), ['sensitive', 'no_collector'], 'no collector';
    is_deeply log_hints({'logging_collector' => 'on', 'log_rotation_age' => '0', 'log_rotation_size' => '0'}),
        ['sensitive', 'no_rotation', 'not_deleted'], 'no rotation';
    is_deeply log_hints({'logging_collector' => 'on', 'log_rotation_age' => '1440', 'log_destination' => 'syslog'}),
        ['sensitive', 'not_deleted', 'other_destination'], 'syslog only';
    is_deeply log_hints({'logging_collector' => 'on', 'log_rotation_age' => '1440', 'log_statement' => 'all'}),
        ['sensitive', 'not_deleted', 'all_statements'], 'all statements';
    ok scalar(grep { $_ eq 'all_statements' } @{log_hints({'log_min_duration_statement' => '0'})}), 'every duration';
};

subtest 'file names and formats' => sub {
    ok valid_log_name('postgresql-2026-11-29_000000.log'), 'log file';
    ok !valid_log_name($_), "refused: $_" for ('../etc/passwd', 'log/x.log', q{}, '.', '..', "a\nb", 'x' x 256);
    is log_format('postgresql.csv'),  'csv',  'csvlog';
    is log_format('postgresql.json'), 'json', 'jsonlog';
    is log_format('postgresql.log'),  'text', 'stderr';
};

subtest 'timeout between the two queries of a block' => sub {
    local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
    my $test = Test::Mojo->new(
        'Gagnastjori',
        {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}, 'server_log' => {'read_timeout' => 1}},
    );
    my $app = $test->app;
    $app->users->add('alice', $app->passwords->hash('alice-password-123'), 'is_admin' => 1);
    $test->post_ok('/api/login' => 'json' => {'username' => 'alice', 'password' => 'alice-password-123'})->status_is(200);

    # The first query (size of the file) answers after the timeout
    my @queries;
    my $fake = FakeDatabase->new({'size' => 10, 'bytes' => "line\n"});
    monkey_patch 'Gagnastjori::Service::ConnMgr',      'database'        => sub (@ignored) { return $fake; };
    monkey_patch 'Gagnastjori::Controller::ServerLog', 'query_checked_p' => sub ($database, $sql, @bind) {
        push @queries, $sql;
        my $promise = Mojo::Promise->new;
        Mojo::IOLoop->timer(1.5 => sub (@ignored) { $promise->resolve($fake); });
        return $promise;
    };

    my @statuses;
    $test->ua->get(
        '/api/connections/1/log/files/postgresql.log' => sub ($agent, $transaction) { push @statuses, $transaction->res->code; },
    );
    Mojo::IOLoop->timer(3 => sub (@ignored) { Mojo::IOLoop->stop; });
    Mojo::IOLoop->start;
    is_deeply \@statuses, [504], 'one answer: 504';
    is scalar @queries, 1, 'no second query after the timeout';
    ok $fake->{'cancelled'}, 'running query cancelled';
};

# Database handle and query results in one
package FakeDatabase { ## no critic (RequireFilenameMatchesPackage) - test double
    sub new       ($class, $row) { return bless {'row' => $row}, $class; }
    sub dbh       ($self)        { return $self; }
    sub hash      ($self)        { return $self->{'row'}; }
    sub pg_cancel ($self)        { $self->{'cancelled'} = 1; return 1; }
}

done_testing;

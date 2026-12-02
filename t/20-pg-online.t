# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql:///postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $test     = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'});
my $postgres = Mojo::Pg->new($ENV{'TEST_ONLINE'});

# Real DBD::Pg errors from non-blocking queries through the reply helper
$test->app->routes->post(
    '/api/test/query' => sub ($c) {
        my $database = $postgres->db;
        $c->render_later;
        $database->query_p($c->req->json->{'sql'})->then(sub ($res) {
            $c->render('json' => {'rows' => $res->arrays->to_array});
        })->catch(sub ($err) {
            $c->reply->pg_error($err, $database);
        });
    },
);

$test->post_ok('/api/test/query' => 'json' => {'sql' => 'SELECT 1'})->status_is(200)->json_is('/rows' => [[1]]);

$test->post_ok('/api/test/query' => 'json' => {'sql' => 'SELECT 1 FROM nope_does_not_exist'})
    ->status_is(422)
    ->json_is('/sqlstate' => '42P01')
    ->json_like('/error' => qr/nope_does_not_exist/)
    ->json_is('/position' => 15);

$test->post_ok('/api/test/query' => 'json' => {'sql' => 'SELEC 1'})
    ->status_is(422)
    ->json_is('/sqlstate' => '42601')
    ->json_is('/position' => 1);

$test->post_ok('/api/test/query' => 'json' => {'sql' => 'SELECT 1/0'})->status_is(422)->json_is('/sqlstate' => '22012');

# Connection failures surface synchronously from ->db
my $bad = Mojo::Pg->new($ENV{'TEST_ONLINE'})->username('gagnastjori_no_such_role')->password('x');
$test->app->routes->get(
    '/api/test/connect' => sub ($c) {
        my $database = eval { $bad->db } or return $c->reply->pg_error($@);
        $c->render('json' => {'connected' => 1});
    },
);

$test->get_ok('/api/test/connect')
    ->status_is(400)
    ->json_is('/error' => 'Could not connect to database server')
    ->json_like('/detail' => qr/gagnastjori_no_such_role/);
note $test->tx->res->json('/detail');

done_testing;

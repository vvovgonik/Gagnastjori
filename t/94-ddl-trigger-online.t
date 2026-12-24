# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

plan 'skip_all' => 'set TEST_ONLINE to a PostgreSQL connection string (e.g. postgresql://user@localhost/postgres)'
    unless $ENV{'TEST_ONLINE'};

use Test::Mojo;
use Mojo::Pg;
use Mojo::URL;
use Mojo::Util;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $url = Mojo::URL->new($ENV{'TEST_ONLINE'});

my $admin  = Mojo::Pg->new($ENV{'TEST_ONLINE'});
my $testdb = "gagnastjori_test_$$";
$admin->db->query(qq{CREATE DATABASE "$testdb"});

my $test = Test::Mojo->new(
    'Gagnastjori', {
        'app_db'      => ':temp:',
        'argon2'      => {'t_cost'       => 1, 'm_cost' => '1M'},
        'connections' => {'allow_pgpass' => defined $url->password ? 0 : 1},
    },
);
my $app = $test->app;
$app->users->add('alice', $app->passwords->hash('alice-password-123'), 'is_admin' => 1);

# bob may use everything but the profiles of this test are not assigned to him
$app->groups->add_member($app->groups->find_by_name('DBA')->{'id'}, $app->users->add('bob', $app->passwords->hash('bob-password-123')));

sub login ($name) {
    my $client = Test::Mojo->new($app);
    $client->post_ok('/api/login' => 'json' => {'username' => $name, 'password' => "$name-password-123"})->status_is(200);
    return ($client, {'X-CSRF-Token' => $client->tx->res->json('/csrf_token')});
}
my ($alice, $alice_headers) = login('alice');
my ($bob,   $bob_headers)   = login('bob');

$alice->post_ok(
    '/api/admin/servers' => $alice_headers => 'json' => {
        'ssl_mode'       => 'prefer', # the test server may have no TLS
        'name'           => 'local',
        'host'           => $url->host || 'localhost',
        'port'           => $url->port || 5432,
        'maintenance_db' => $url->path->parts->[0] // 'postgres',
        'username'       => $url->username         // $ENV{'USER'},
        'password'       => $url->password,
    },
)->status_is(201);
my $db_url = '/api/connections/' . $alice->tx->res->json('/id') . "/db/$testdb";

sub rows_of ($sql) {
    return $alice->post_ok("$db_url/query" => $alice_headers => 'json' => {'sql' => $sql})->tx->res->json('/rows');
}
rows_of(<<~'SQL');
  CREATE SCHEMA audit;
  CREATE TABLE item (id int PRIMARY KEY, name text, price numeric, changed int DEFAULT 0);
  CREATE TABLE audit.log (what text);
  CREATE VIEW item_view AS SELECT id, name FROM item;
  CREATE FUNCTION audit.touch() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN NEW.changed := NEW.changed + coalesce(TG_ARGV[0]::int, 1); RETURN NEW; END; $$;
  CREATE FUNCTION audit.note() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN INSERT INTO audit.log VALUES (TG_OP || ' ' || TG_TABLE_NAME); RETURN NULL; END; $$;
  CREATE FUNCTION audit.view_insert() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN INSERT INTO item (id, name) VALUES (NEW.id, NEW.name); RETURN NEW; END; $$;
  CREATE FUNCTION audit.plain() RETURNS int LANGUAGE sql AS 'SELECT 1';
  SQL
my $trigger = "$db_url/ddl/trigger";
my %touch   = (
    'schema'         => 'public',  'table' => 'item', 'name' => 'touch "it"', 'timing' => 'before', 'events' => ['update', 'insert'],
    'update_columns' => ['price'], 'level' => 'row',  'when' => 'NEW.price IS NOT NULL',
    'function'       => {'schema' => 'audit', 'name' => 'touch'},
    'arguments'      => ['2'], 'comment' => q{counts changes},
);

subtest 'create' => sub {
    $alice->post_ok($trigger => $alice_headers => 'json' => {'values' => \%touch, 'preview' => 1})->status_is(200)->json_is(
        '/sql' => [
q{CREATE TRIGGER "touch ""it""" BEFORE INSERT OR UPDATE OF "price" ON "public"."item" FOR EACH ROW WHEN (NEW.price IS NOT NULL) EXECUTE FUNCTION "audit"."touch"('2')},
            q{COMMENT ON TRIGGER "touch ""it""" ON "public"."item" IS 'counts changes'},
        ],
    );
    $alice->post_ok($trigger => $alice_headers => 'json' => {'values' => \%touch})->status_is(200);
    rows_of(q{INSERT INTO item VALUES (1, 'a', 10); UPDATE item SET name = 'b'; UPDATE item SET price = 11});
    is rows_of('SELECT changed FROM item')->[0][0], 4, 'insert +2, name update ignored, price update +2';

    $alice->post_ok(
        $trigger => $alice_headers => 'json' => {
            'values' => {
                'schema' => 'public',     'table' => 'item',      'name'     => 'note', 'timing' => 'after',
                'events' => ['truncate'], 'level' => 'statement', 'function' => {'schema' => 'audit', 'name' => 'note'},
            },
        },
    )->status_is(200);
    rows_of('TRUNCATE item');
    is rows_of('SELECT what FROM audit.log')->[0][0], 'TRUNCATE item', 'statement trigger';

    $alice->post_ok(
        $trigger => $alice_headers => 'json' => {
            'values' => {
                'schema' => 'public',   'table'    => 'item_view', 'name' => 'ins', 'timing' => 'instead_of',
                'events' => ['insert'], 'function' => {'schema' => 'audit', 'name' => 'view_insert'},
            },
        },
    )->status_is(200);
    rows_of(q{INSERT INTO item_view VALUES (5, 'v')});
    is rows_of('SELECT name FROM item WHERE id = 5')->[0][0], 'v', 'INSTEAD OF on a view';

    my %base = (
        'schema'   => 'public', 'table' => 'item', 'name' => 'bad', 'timing' => 'after', 'events' => ['insert'],
        'function' => {'schema' => 'audit', 'name' => 'note'},
    );
    for my $bad (
        ['function'       => {'schema' => 'audit', 'name' => 'plain'}], ['function' => {'schema' => 'audit', 'name' => 'nope'}],
        ['events'         => []], ['events' => ['select']], ['timing' => 'during'], ['when' => '1; DROP TABLE item'],
        ['events'         => ['truncate'], 'level' => 'row'], ['timing'    => 'instead_of', 'level' => 'statement'],
        ['update_columns' => ['price']],                      ['arguments' => [{}]],
        )
    {
        my ($field) = @{$bad};
        $field = 'level' if $field eq 'events' && ref $bad->[1] eq 'ARRAY' && grep { $_ eq 'truncate' } @{$bad->[1]};
        $field = 'level' if $field eq 'timing' && $bad->[1] eq 'instead_of';
        $alice->post_ok($trigger => $alice_headers => 'json' => {'values' => {%base, @{$bad}}})->status_is(422)->json_has("/fields/$field");
    }
    $alice->post_ok($trigger => $alice_headers => 'json' => {'values' => {%base, 'name' => 'note'}})
        ->status_is(422)
        ->json_is('/sqlstate' => '42710');
};

subtest 'tree and properties' => sub {
    $alice->get_ok("$db_url/tables/public/item/triggers")
        ->status_is(200)
        ->json_is('/0/label'            => 'note')
        ->json_is('/1/label'            => 'touch "it"')
        ->json_is('/1/metadata/enabled' => 'origin')
        ->json_like('/1/metadata/definition' => qr/BEFORE\ INSERT\ OR\ UPDATE\ OF\ price/x)
        ->json_hasnt('/2');
    rows_of('CREATE TABLE other (id int REFERENCES item)');
    $alice->get_ok("$db_url/tables/public/other/triggers")->status_is(200)->json_is('' => [], 'foreign key triggers are internal');
    $alice->get_ok("$trigger?schema=public&table=item&name=" . Mojo::Util::url_escape('touch "it"'))
        ->status_is(200)
        ->json_is('/timing'         => 'before')
        ->json_is('/level'          => 'row')
        ->json_is('/events'         => ['insert', 'update'])
        ->json_is('/update_columns' => ['price'])
        ->json_is('/function'       => {'schema' => 'audit', 'name' => 'touch'})
        ->json_is('/comment'        => 'counts changes')
        ->json_is('/enabled'        => 'origin')
        ->json_is('/relkind'        => 'r');
    $alice->get_ok("$trigger/options?schema=public&table=item")
        ->status_is(200)
        ->json_is('/functions' => [map { +{'schema' => 'audit', 'name' => $_} } qw(note touch view_insert)])
        ->json_is('/columns'   => [qw(id name price changed)]);
    $alice->get_ok("$trigger/options")->status_is(200)->json_has('/functions/0')->json_hasnt('/columns');
    $alice->get_ok("$trigger?schema=public&table=item_view&name=ins")
        ->status_is(200)
        ->json_is('/timing'  => 'instead_of')
        ->json_is('/level'   => 'row')
        ->json_is('/events'  => ['insert'])
        ->json_is('/relkind' => 'v');
    $alice->get_ok("$trigger?schema=public&table=item&name=note")
        ->status_is(200)
        ->json_is('/timing' => 'after')
        ->json_is('/level'  => 'statement')
        ->json_is('/events' => ['truncate']);
    $alice->get_ok("$trigger?schema=public&table=item&name=nope")->status_is(404);
};

subtest 'enable, disable, rename, drop' => sub {
    my $target = {'schema' => 'public', 'table' => 'item', 'name' => 'touch "it"'};
    $alice->post_ok("$trigger/action/disable" => $alice_headers => 'json' => {'target' => $target})
        ->status_is(200)
        ->json_is('/sql' => ['ALTER TABLE "public"."item" DISABLE TRIGGER "touch ""it"""']);
    rows_of(q{UPDATE item SET price = 1});
    is rows_of('SELECT changed FROM item WHERE id = 5')->[0][0], 0, 'disabled';
    $alice->get_ok("$db_url/tables/public/item/triggers")->json_is('/1/metadata/enabled' => 'disabled');
    $alice->post_ok("$trigger/action/enable" => $alice_headers => 'json' => {'target' => $target, 'options' => {'mode' => 'always'}})
        ->status_is(200)
        ->json_is('/sql' => ['ALTER TABLE "public"."item" ENABLE ALWAYS TRIGGER "touch ""it"""']);
    $alice->post_ok("$trigger/action/enable" => $alice_headers => 'json' => {'target' => $target, 'options' => {'mode' => 'never'}})
        ->status_is(422)
        ->json_has('/fields/mode');
    $alice->post_ok("$trigger/action/enable" => $alice_headers => 'json' => {'target' => $target})->status_is(200);
    $alice->get_ok("$trigger?schema=public&table=item&name=" . Mojo::Util::url_escape('touch "it"'))->json_is('/enabled' => 'origin');

    $alice->patch_ok($trigger => $alice_headers => 'json' => {'target' => $target, 'changes' => {'name' => 'touch', 'comment' => undef}})
        ->status_is(200)
        ->json_is(
        '/sql' => [
            'COMMENT ON TRIGGER "touch ""it""" ON "public"."item" IS NULL',
            'ALTER TRIGGER "touch ""it""" ON "public"."item" RENAME TO "touch"',
        ],
        );
    $alice->get_ok("$trigger?schema=public&table=item&name=touch")->status_is(200)->json_is('/comment' => undef);
    $alice->delete_ok($trigger => $alice_headers => 'json' => {'target' => {%{$target}, 'name' => 'touch'}})
        ->status_is(200)
        ->json_is('/sql' => ['DROP TRIGGER "touch" ON "public"."item"']);
    $alice->get_ok("$trigger?schema=public&table=item&name=touch")->status_is(404);
    $alice->delete_ok($trigger => $alice_headers => 'json' => {'target' => {'schema' => 'public', 'table' => 'item_view', 'name' => 'ins'}})
        ->status_is(200);
};

subtest 'access' => sub {
    $alice->post_ok("$trigger/action/disable" => 'json' => {'target' => {'schema' => 'public', 'table' => 'item', 'name' => 'note'}})
        ->status_is(403);
    $bob->post_ok(
        "$trigger/action/disable" => $bob_headers => 'json' => {'target' => {'schema' => 'public', 'table' => 'item', 'name' => 'note'}},)
        ->status_is(404);
};

$app->connmgr->release_session($_->{'session_id'}) for @{$app->connmgr->stats};
$admin->db->query(qq{DROP DATABASE "$testdb" WITH (FORCE)});

done_testing;

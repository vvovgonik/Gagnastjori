# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;

use Test::More;
use Test::Mojo;
use File::Temp qw(tempdir);
use Locale::PO;
use Mojo::File qw(path);
use Gagnastjori::Service::I18N;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;

subtest 'catalog parsing' => sub {
    my $dir = path(tempdir('CLEANUP' => 1));
    $dir->child('xx.po')->spew(<<~'PO', 'UTF-8');
      msgid ""
      msgstr ""
      "Content-Type: text/plain; charset=UTF-8\n"
      "Plural-Forms: nplurals=3; plural=(n==1 ? 0 : n==2 ? 1 : 2);\n"

      msgid "Save"
      msgstr "Spejjern"

      msgid "Say \"hi\"\n"
      msgstr "Sag „hi“\n"

      msgid "{n} row"
      msgid_plural "{n} rows"
      msgstr[0] "{n} eins"
      msgstr[1] "{n} zwei"
      msgstr[2] "{n} viele"

      msgctxt "verb"
      msgid "Open"
      msgstr "Öffnen"

      #, fuzzy
      msgid "Fuzzy"
      msgstr "Unsicher"

      msgid "Untranslated"
      msgstr ""

      #~ msgid "Obsolete"
      #~ msgstr "Veraltet"
      PO
    $dir->child('README')->spew('not a catalog');
    $dir->child('en.po')->spew(qq{msgid "Save"\nmsgstr "Sauve"\n});

    my $i18n = Gagnastjori::Service::I18N->new('dir' => $dir->to_string);
    is_deeply [$i18n->codes], ['en', 'xx'], 'English is built in, en.po ignored';
    my $catalog = $i18n->catalog('xx');
    is $catalog->{'plural_forms'}, 'nplurals=3; plural=(n==1 ? 0 : n==2 ? 1 : 2);', 'Plural-Forms header';
    is_deeply $catalog->{'messages'}, {
        'Save'         => 'Spejjern',
        "Say \"hi\"\n" => "Sag „hi“\n",
        '{n} row'      => ['{n} eins', '{n} zwei', '{n} viele'],
        "verb\x04Open" => 'Öffnen',
        },
        'escapes, plurals, context; no fuzzy, empty or obsolete entries';
    is $i18n->translate('xx', 'Save'),    'Spejjern', 'translates';
    is $i18n->translate('xx', 'Missing'), 'Missing',  'falls back to the msgid';
    is $i18n->translate('en', 'Save'),    'Save',     'English needs no catalog';
    is_deeply [$i18n->codes], ['en', 'xx'], 'translating does not add catalogs';
};

subtest 'negotiation and direction' => sub {
    my $dir = path(tempdir('CLEANUP' => 1));
    $dir->child("$_.po")->spew(qq{msgid ""\nmsgstr ""\n"Content-Type: text/plain; charset=UTF-8\\n"\n}) for qw(de he pt_BR);
    my $i18n = Gagnastjori::Service::I18N->new('dir' => $dir->to_string);

    is $i18n->negotiate(undef),                       'en',    'no header';
    is $i18n->negotiate(''),                          'en',    'empty header';
    is $i18n->negotiate('de-DE,de;q=0.9,en;q=0.8'),   'de',    'region falls back to the language';
    is $i18n->negotiate('fr-FR, en;q=0.5, de;q=0.7'), 'de',    'quality order';
    is $i18n->negotiate('pt-BR'),                     'pt_BR', 'language with region';
    is $i18n->negotiate('pt'),                        'en',    'no catalog for plain pt';
    is $i18n->negotiate('de;q=0, he'),                'he',    'q=0 excludes';
    is $i18n->negotiate('*'),                         'en',    'wildcard';
    is $i18n->direction('he'),                        'rtl',   'Hebrew is right to left';
    is $i18n->direction('de'),                        'ltr',   'German is left to right';
    ok !$i18n->is_supported('../de'), 'only known codes';
    is_deeply [map { $_->{'name'} } @{$i18n->languages}], ['English', 'Deutsch', 'עברית', 'pt_BR'], 'native names';
};

subtest 'shipped catalogs are complete' => sub {
    my $home = path(__FILE__)->dirname->dirname;
    my $pot  = Locale::PO->load_file_asarray($home->child('po', 'gagnastjori.pot')->to_string, 'UTF-8');
    my @ids  = grep { $_ ne '' }
        map { (defined $_->msgctxt ? Locale::PO->dequote($_->msgctxt) . "\x04" : '') . Locale::PO->dequote($_->msgid) } @{$pot};
    ok @ids > 100, 'template catalog has the UI texts';

    my $i18n    = Gagnastjori::Service::I18N->new('dir' => $home->child('po')->to_string);
    my $german  = $i18n->catalog('de')->{'messages'};
    my @missing = grep { !exists $german->{$_} } @ids;
    is_deeply \@missing, [], 'German translates every text (no fuzzy or empty entries)';
};

my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}});
my $app  = $test->app;

# The app with the shipped catalogs plus a Hebrew one (no Hebrew catalog is
# shipped; it stands for a right-to-left language)
my $catalogs = path(tempdir('CLEANUP' => 1));
path(__FILE__)->dirname->dirname->child('po')->list->grep(sub ($file) {
    $file->basename =~ m/\.po\z/x;
})->each(sub ($file, $index) { $file->copy_to($catalogs); });
$catalogs->child('he.po')->spew(<<~'PO', 'UTF-8');
  msgid ""
  msgstr ""
  "Content-Type: text/plain; charset=UTF-8\n"
  "Plural-Forms: nplurals=2; plural=(n != 1);\n"
  PO
$app->i18n->dir($catalogs->to_string)->load;
ok $app->i18n->is_supported('he'), 'Hebrew catalog for the right-to-left tests';
$app->users->add('alice', $app->passwords->hash('alice-password-1'), 'is_admin' => 1);

subtest 'page language' => sub {
    $test->get_ok('/' => {'Accept-Language' => 'de-DE,de;q=0.9'})
        ->status_is(200)
        ->attr_is('html', 'lang'          => 'de')
        ->attr_is('html', 'data-language' => 'de')
        ->attr_is('html', 'dir'           => 'ltr')
        ->text_is('#login-form button[type=submit]' => 'Anmelden');
    $test->get_ok('/' => {'Accept-Language' => 'he-IL'})
        ->status_is(200)
        ->attr_is('html', 'lang' => 'he')
        ->attr_is('html', 'dir'  => 'rtl')
        ->text_is('#login-form button[type=submit]' => 'Sign in', 'untranslated texts stay English');
    $test->get_ok('/')->status_is(200)->attr_is('html', 'lang' => 'en')->text_is('#login-form button[type=submit]' => 'Sign in');
};

subtest 'catalog endpoint' => sub {
    $test->get_ok('/i18n/de.json')
        ->status_is(200)
        ->content_type_like(qr{application/json}x)
        ->json_is('/language'         => 'de')
        ->json_is('/dir'              => 'ltr')
        ->json_is('/messages/Sign in' => 'Anmelden')
        ->json_is('/messages/{n} row' => ['{n} Zeile', '{n} Zeilen'])
        ->json_like('/plural_forms' => qr/nplurals=2/x);
    my $etag = $test->tx->res->headers->etag;
    ok $etag, 'ETag';
    $test->get_ok('/i18n/de.json' => {'If-None-Match' => $etag})->status_is(304);
    $test->get_ok('/i18n/he.json')->status_is(200)->json_is('/dir'      => 'rtl');
    $test->get_ok('/i18n/en.json')->status_is(200)->json_is('/messages' => {});
    $test->get_ok('/i18n/xx.json')->status_is(404);

    # Newer Mojolicious releases refuse ".." path segments with 400 before the
    # app sees the request, older ones leave it to the route (404)
    $test->get_ok('/i18n/..%2Fde.json');
    like $test->tx->res->code, qr/\A40[04]\z/x, 'path traversal refused';
};

subtest 'user preference' => sub {
    $test->post_ok('/api/login' => {'Accept-Language' => 'de'} => 'json' => {'username' => 'alice', 'password' => 'alice-password-1'})
        ->status_is(200)
        ->json_is('/locale'      => undef)
        ->json_is('/language'    => 'de', 'browser language')
        ->json_is('/languages/0' => {'code' => 'en', 'name' => 'English', 'dir' => 'ltr'});
    my $csrf = {'X-CSRF-Token' => $test->tx->res->json('/csrf_token')};

    $test->put_ok('/api/me/locale' => $csrf => 'json' => {'locale' => 'he'})
        ->status_is(200)
        ->json_is('/locale'   => 'he')
        ->json_is('/language' => 'he');
    $test->get_ok('/'       => {'Accept-Language' => 'de'})->attr_is('html', 'dir' => 'rtl', 'stored preference wins');
    $test->get_ok('/api/me' => {'Accept-Language' => 'de'})->json_is('/language' => 'he');

    $test->put_ok('/api/me/locale' => $csrf  => 'json' => {'locale' => 'xx'})->status_is(422);
    $test->put_ok('/api/me/locale' => $csrf  => 'json' => {'locale' => ['de']})->status_is(422);
    $test->put_ok('/api/me/locale' => $csrf  => 'json' => {})->status_is(400);
    $test->put_ok('/api/me/locale' => 'json' => {'locale' => 'de'})->status_is(403, 'CSRF token required');

    $test->put_ok('/api/me/locale' => {%{$csrf}, 'Accept-Language' => 'de'} => 'json' => {'locale' => undef})
        ->status_is(200)
        ->json_is('/locale'   => undef)
        ->json_is('/language' => 'de', 'back to the browser language');
    $test->get_ok('/' => {'Accept-Language' => 'de'})->attr_is('html', 'lang' => 'de');
};

done_testing;

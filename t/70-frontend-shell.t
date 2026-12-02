# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Test::Mojo;
use Mojo::File qw(curfile path);

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $test = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'});
my $home = $test->app->home;

subtest 'shell page' => sub {
    $test->get_ok('/')
        ->status_is(200)
        ->content_type_like(qr{text/html}x)
        ->element_exists('#view-login form#login-form')
        ->element_exists('#view-app #tree-pane')
        ->element_exists('#splitter[role="separator"]')
        ->element_exists('#tabbar[role="tablist"]')
        ->element_exists('#tabpanels')
        ->element_exists('script[type="module"][src="/js/app.js"]');
};

subtest 'security headers' => sub {
    $test->get_ok('/');
    my $csp = $test->tx->res->headers->header('Content-Security-Policy');
    like $csp, qr/script-src\ 'self'(?:;|\z)/x,                             'scripts only from self';
    like $csp, qr/style-src\ 'self'\ 'nonce-([A-Za-z0-9_-]{24})'(?:;|\z)/x, 'styles from self + nonce';
    my ($nonce) = $csp =~ m/'nonce-([^']+)'/x;
    is $test->tx->res->dom->at('meta[name="csp-nonce"]')->attr('content'), $nonce, 'nonce exposed via meta';
    $test->get_ok('/');
    my ($nonce2) = $test->tx->res->headers->header('Content-Security-Policy') =~ m/'nonce-([^']+)'/x;
    isnt $nonce2, $nonce, 'fresh nonce per response';
    like $csp,   qr/frame-ancestors\ 'none'/x,   'no framing';
    unlike $csp, qr/unsafe-inline|unsafe-eval/x, 'no unsafe-*';
    $test->header_is('X-Content-Type-Options' => 'nosniff')
        ->header_is('Referrer-Policy' => 'no-referrer')
        ->header_is('X-Frame-Options' => 'DENY');

    $test->get_ok('/api/health')
        ->header_is('Cache-Control' => 'no-store', 'API responses not cached')
        ->header_like('Content-Security-Policy' => qr/default-src\ 'self'/x);
    $test->get_ok('/js/app.js')->status_is(200)->header_is('Cache-Control' => 'no-cache', 'modules revalidated');
    $test->get_ok('/')->header_is('Cache-Control' => 'no-cache', 'page revalidated');
    my $etag = $test->get_ok('/js/app.js')->tx->res->headers->etag;
    $test->get_ok('/js/app.js' => {'If-None-Match' => $etag})->status_is(304, 'unchanged module: 304');
};

subtest 'no inline code in rendered page' => sub {
    my $dom = $test->get_ok('/')->tx->res->dom;
    for my $script ($dom->find('script')->each) {
        ok $script->attr('src'), 'script has src: ' . ($script->attr('src') // 'INLINE');
        is $script->text, '', 'script body empty';
    }
    is $dom->find('style')->size, 0, 'no <style> elements';
    my @inline = grep {
        my $error = $_;
        grep { m/\Aon/ix } keys %{$error->attr}
    } $dom->find('*')->each;
    is scalar @inline,              0, 'no on* event handler attributes';
    is $dom->find('[style]')->size, 0, 'no style attributes';
};

subtest 'templates contain no inline JavaScript' => sub {
    for my $file ($home->child('templates')->list_tree->grep(qr/\.ep\z/x)->each) {
        my $src = $file->slurp;
        unlike $src, qr/<script(?![^>]*\bsrc=)[^>]*>/ix, "$file: no inline <script>";
        unlike $src, qr/\son\w+\s*=/ix,                  "$file: no on* handlers";
        unlike $src, qr/javascript:/ix,                  "$file: no javascript: URLs";
    }
};

subtest 'static assets' => sub {
    for my $asset (qw(/js/app.js /js/api.js /js/auth.js /js/tabs.js /js/splitter.js /js/toast.js /js/workspace.js
        /vendor/codemirror.js /vendor/tabulator/tabulator_esm.min.js))
    {
        $test->get_ok($asset)->status_is(200)->content_type_like(qr{javascript}, "$asset is JavaScript");
    }
    $test->get_ok('/css/app.css')->status_is(200)->content_type_like(qr{text/css}x);
    $test->get_ok('/vendor/tabulator/tabulator.min.css')->status_is(200);
    $test->get_ok('/img/favicon.svg')->status_is(200)->content_type_like(qr{image/svg}x);
};

subtest 'JS module imports resolve' => sub {
    my $js_dir = $home->child('public', 'js');
    for my $file ($js_dir->list->grep(qr/\.js\z/x)->each) {
        my $src = $file->slurp;
        for my $import ($src =~ m/\bfrom\s+'([^']+)'/gx) {
            my $target = path($file->dirname, $import)->to_abs;
            ok -f $target, $file->basename . " imports existing $import";
        }
    }
};

subtest 'vendor bundles' => sub {
    my $vendor = $home->child('public', 'vendor');
    like $vendor->child('codemirror.js')->slurp, qr/export\{.*\bEditorView\b.*\bPostgreSQL\b.*\bsql\b/sx,
        'CodeMirror bundle exports editor and PostgreSQL dialect';
    like $vendor->child('tabulator', 'tabulator_esm.min.js')->slurp, qr/export\{.*TabulatorFull/sx, 'Tabulator ESM build';
    ok -f $vendor->child('codemirror.LICENSE'),   'CodeMirror license';
    ok -f $vendor->child('tabulator', 'LICENSE'), 'Tabulator license';
    ok -f $vendor->child('VERSIONS.json'),        'versions recorded';
};

done_testing;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use FindBin qw($RealBin);

# JavaScript unit tests (xt/js/*.test.mjs) with Node's built-in test runner.
# Skipped without Node.js 20+; the browser code itself has no build step.

# Output (stdout and stderr) and success of a command, without a shell
sub run (@command) {
    open(my $pipe, '-|', 'sh', '-c', '"$@" 2>&1', 'sh', @command) or return ('', 0);
    my $output = do { local $/ = undef; <$pipe>; }
        // '';
    my $ok = close $pipe;
    return ($output, $ok);
}

my ($version) = run('node', '--version');
my ($major)   = $version =~ m/\Av(\d+)\./x;
plan 'skip_all' => 'Node.js 20+ is required for the JavaScript tests' if !$major || $major < 20;

my @files = sort glob "$RealBin/js/*.test.mjs";
ok @files, 'test files found';

for my $file (@files) {
    my ($output, $ok) = run('node', '--test', '--test-reporter=spec', $file);
    ok $ok, 'node --test ' . ($file =~ s{\A\Q$RealBin\E/}{}xr) or diag $output;
}

done_testing;

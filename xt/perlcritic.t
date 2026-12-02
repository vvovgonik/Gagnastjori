# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::Perl::Critic ('-profile' => '.perlcriticrc');

# Application code, tools and the project's own Perl::Critic policies (in
# lib/Perl/Critic/Policy/, loaded from there with prove -l). Only the
# top level of tools/: tools/vendor holds the frontend build (node_modules).
# Tests are checked by xt/perlcritic-tests.t.
all_critic_ok('lib/Gagnastjori.pm', 'lib/Gagnastjori', 'lib/Perl', 'bin', grep { -f } glob 'tools/*');

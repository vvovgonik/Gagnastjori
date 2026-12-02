# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

# Tests use the project profile (.perlcriticrc) unchanged; *.t files are
# programs there (program-extensions), so module rules do not apply.
use Test::Perl::Critic ('-profile' => '.perlcriticrc');

all_critic_ok('t', 'xt');

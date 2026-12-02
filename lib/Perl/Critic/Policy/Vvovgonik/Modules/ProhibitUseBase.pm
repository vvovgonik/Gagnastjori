package Perl::Critic::Policy::Vvovgonik::Modules::ProhibitUseBase;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;

use parent 'Perl::Critic::Policy';

use Perl::Critic::Utils qw(:severities);

our $VERSION = '1.0';

sub supported_parameters { return (); }
sub default_severity     { return $SEVERITY_MEDIUM; }
sub default_themes       { return qw(core maintenance); }
sub applies_to           { return 'PPI::Statement::Include'; }

sub violates {
    my ($self, $elem, $doc) = @_;

    return unless $elem->type eq 'use';
    return unless $elem->module eq 'base';

    return $self->violation(
        'Use "parent" instead of "base"',
        '"use base" is deprecated.',
        $elem,
    );
}

1;

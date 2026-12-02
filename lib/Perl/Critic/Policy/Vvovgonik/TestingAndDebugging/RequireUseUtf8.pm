package Perl::Critic::Policy::Vvovgonik::TestingAndDebugging::RequireUseUtf8;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;

use parent 'Perl::Critic::Policy';

use Perl::Critic::Utils qw(:severities);

our $VERSION = '1.0';

sub supported_parameters { return (); }
sub default_severity     { return $SEVERITY_HIGH; }
sub default_themes       { return qw(core pbp bugs); }
sub applies_to           { return 'PPI::Document'; }

sub violates {
    my ($self, $document) = @_;

    if (my $includes = $document->find('PPI::Statement::Include')) {
        for my $inc (@{$includes}) {
            next unless $inc->type eq 'use';

            my $module = $inc->module || '';
            return if $module eq 'utf8';
        }
    }

    return $self->violation(
        'Missing "use utf8;"',
        'Every file must contain "use utf8;".',
        $document,
    );
}

1;

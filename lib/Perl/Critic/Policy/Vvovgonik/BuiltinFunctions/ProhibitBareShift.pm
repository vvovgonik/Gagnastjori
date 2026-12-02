package Perl::Critic::Policy::Vvovgonik::BuiltinFunctions::ProhibitBareShift;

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
sub applies_to           { return 'PPI::Token::Word'; }

sub violates {
    my ($self, $elem, $doc) = @_;

    return unless $elem->content eq 'shift';

    # sub shift { } —> allowed
    my $parent = $elem->parent;
    return if $parent && $parent->isa('PPI::Statement::Sub');

    # $obj->shift or &shift —> allowed
    my $prev = $elem->sprevious_sibling;
    return if $prev && $prev->isa('PPI::Token::Operator') && $prev->content eq '->';
    return if $prev && $prev->isa('PPI::Token::Cast')     && $prev->content eq '&';

    my $next = $elem->snext_sibling;

    # shift @array -> allowed
    return if $next && $next->isa('PPI::Token::Symbol') && $next->content =~ m/\A\@/xms;

    # shift @{$scalar} or shift @{expr} -> allowed
    return if $next && $next->isa('PPI::Token::Cast') && $next->content eq '@';

    # shift(@array) -> allowed
    if ($next && $next->isa('PPI::Structure::List')) {
        return if $next->find_any(sub {
            $_[1]->isa('PPI::Token::Symbol') && $_[1]->content =~ m/\A\@/xms;
        });
    }

    return $self->violation(
        'Bare shift for argument extraction',
        'Use list assignment: my ($self, $arg) = @_',
        $elem,
    );
}

1;

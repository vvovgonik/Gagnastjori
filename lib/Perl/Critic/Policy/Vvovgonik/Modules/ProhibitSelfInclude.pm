package Perl::Critic::Policy::Vvovgonik::Modules::ProhibitSelfInclude;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use 5.010001;
use strict;
use warnings;
use utf8;

use Perl::Critic::Utils qw{ :booleans :severities :classification };
use parent 'Perl::Critic::Policy';

our $VERSION = '0.01';

#-----------------------------------------------------------------------------

my $explain    = 'Generate circular reference';
my $desription = 'The code should not contain any include of itself ([package])';

#-----------------------------------------------------------------------------

sub default_severity { return $SEVERITY_HIGH; }
sub default_themes   { return qw(core bugs); }
sub applies_to       { return 'PPI::Document'; }

sub default_maximum_violations_per_document { return 1; }

#-----------------------------------------------------------------------------

sub prepare_to_scan_document {
    my ($self, $document) = @_;

    return $document->is_module;
}

sub violates {
    my ($self, $elem, $doc) = @_;

    # Find the first 'package' statement
    my $package_stmnt     = $doc->find_first('PPI::Statement::Package');
    my $package_namespace = $package_stmnt ? $package_stmnt->namespace : undef;

    # Find all statements that aren't 'package' statements
    my $stmnts_ref = $doc->find('PPI::Statement');
    return if !$stmnts_ref;

    my @non_packages = grep { $self->_is_statement_of_interest($_, $package_namespace) } @{$stmnts_ref};
    return if !@non_packages;

    my @violations;
    for my $stmnt (@non_packages) {
        push @violations, $self->violation($desription =~ s/\[package\]/$package_namespace/rx, $explain, $stmnt);
    }

    return @violations;
}

sub _is_statement_of_interest {
    my ($self, $elem, $package_namespace) = @_;

    $elem or
        return $FALSE;

    $elem->isa('PPI::Statement::Package') and
        return $FALSE;

    if ($elem->isa('PPI::Statement::Include')) {
        if ($package_namespace && $elem->module eq $package_namespace) {
            return $TRUE;
        }
    }

    return $FALSE;
}

1;

__END__

#-----------------------------------------------------------------------------

=pod

=head1 NAME

Perl::Critic::Policy::Modules::ProhibitSelfInclude - Prohibit circular references by importing package itself.

=head1 DESCRIPTION

This policy is used to check whether a package includes itself via C<use> or C<require>.
This can lead to circular references and disrupt the encapsulation in the code.

The maximum number of violations per document for this policy defaults
to 1.

=head1 AUTHOR

Dirk Langer <dirk@wtfoxtrot.de>

=head1 COPYRIGHT

Copyright (c) 2024 Whiskey Tango Foxtrot GmbH.  All rights reserved.

This program is free software; you can redistribute it and/or modify
it under the same terms as Perl itself.  The full text of this license
can be found in the LICENSE file included with this module.

=cut

# Local Variables:
#   mode: cperl
#   cperl-indent-level: 4
#   fill-column: 78
#   indent-tabs-mode: nil
#   c-indentation-style: bsd
# End:
# ex: set ts=8 sts=4 sw=4 tw=78 ft=perl expandtab shiftround :

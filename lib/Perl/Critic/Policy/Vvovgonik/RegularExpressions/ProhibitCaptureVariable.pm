package Perl::Critic::Policy::Vvovgonik::RegularExpressions::ProhibitCaptureVariable;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use 5.006001;
use strict;
use warnings;
use utf8;

use Readonly;

use Perl::Critic::Utils qw(:severities);

use parent 'Perl::Critic::Policy';

# $ PERL5LIB=server/lib perlcritic --quiet --only --statistics --single-policy Vvovgonik::RegularExpressions::ProhibitCaptureVariable server/lib/* ...

our $VERSION = '0.1';

#-----------------------------------------------------------------------------

Readonly::Scalar my $DESC => q{Capture variable %s found};
Readonly::Scalar my $EXPL => q{Use lexical variables instead: if (my ($x) = $str =~ m/(..)/) { ... }};

#-----------------------------------------------------------------------------

# Can't handle named parameters yet.
sub supported_parameters {
    return ();
}

sub default_severity { return $SEVERITY_MEDIUM; }
sub default_themes   { return qw( core maintenance ); }
sub applies_to       { return qw( PPI::Token::Magic ); }

#-----------------------------------------------------------------------------

sub violates {
    my ($self, $elem) = @_;

    my $name = $elem->content();

    return unless $name =~ m/^\$[1-9]\d*$/x;

    my $desc = sprintf $DESC, $name;
    return $self->violation($desc, $EXPL, $elem);
}

1;

__END__

# Local Variables:
#   mode: cperl
#   cperl-indent-level: 4
#   fill-column: 78
#   indent-tabs-mode: nil
#   c-indentation-style: bsd
# End:
# ex: set ts=8 sts=4 sw=4 tw=78 ft=perl expandtab shiftround :

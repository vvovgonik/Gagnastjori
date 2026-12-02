package Perl::Critic::Policy::Vvovgonik::RegularExpressions::ProhibitImplicitRegex;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use 5.006001;
use strict;
use warnings;
use utf8;

use English qw< -no_match_vars >;
use Readonly;

use Perl::Critic::Utils qw(:booleans :characters :severities);

use parent 'Perl::Critic::Policy';

# $ PERL5LIB=server/lib perlcritic --quiet --only --statistics --single-policy Vvovgonik::RegularExpressions::ProhibitImplicitRegex server/lib/* ...

our $VERSION = '0.1';

#-----------------------------------------------------------------------------

Readonly::Scalar my $DESC => q{Implicit regex found};
Readonly::Scalar my $EXPL => q{Use explicit m//, s///, tr/// or y///};

#-----------------------------------------------------------------------------

# Can't handle named parameters yet.
sub supported_parameters {
    return ();
}

sub default_severity { return $SEVERITY_MEDIUM; }
sub default_themes   { return qw< core pbp maintenance >; }
sub applies_to       { return qw< PPI::Token::Regexp::Match >; }

#-----------------------------------------------------------------------------

sub violates {
    my ($self, $elem) = @_;

    my $content = $elem->content();

    # We want to catch patterns like:
    # - /pattern/
    # But NOT:
    # - m/pattern/ (or m{pattern}, m!pattern!, …)
    # - s/pattern/replacement/
    # - tr/pattern/replacement/ or y/pattern/replacement/
    # - qr/pattern/

    # Skip explicit 'm' forms (any delimiter: / {} () ! | etc.)
    return if $content =~ m{\A m (?=\W)}xms;

    # Implicit regex if the token begins with a bare slash form '/...'
    if ($content =~ m{\A /}xms) {

        # Get surrounding context
        my $line         = $elem->logical_line_number;
        my $doc          = $elem->document;
        my $line_content = '';

        if ($doc && defined $line && $line > 0) {
            my @lines = split m/\R/x, $doc->content;
            $line_content = $lines[$line - 1] if $line <= @lines;
            $line_content =~ s/^\s+//x;
            $line_content =~ s/\s+$//x;

            # Optional: crop around the token column to keep the message concise
            my $col = eval { $elem->column_number } || 1;
            if (length $line_content > 160) {
                my $from    = $col > 20 ? $col - 20 : 1;
                my $snippet = substr($line_content, $from - 1, 160);
                my $prefix  = $from > 1                                ? '…' : '';
                my $suffix  = ($from - 1 + 160) < length $line_content ? '…' : '';
                $line_content = $prefix . $snippet . $suffix;
            }
        }

        my $desc = qq{Implicit regex in: $line_content};
        return $self->violation($desc, $EXPL, $elem);
    }

    return;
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

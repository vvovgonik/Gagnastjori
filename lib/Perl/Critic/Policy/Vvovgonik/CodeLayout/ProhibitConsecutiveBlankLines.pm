package Perl::Critic::Policy::Vvovgonik::CodeLayout::ProhibitConsecutiveBlankLines;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;

use parent 'Perl::Critic::Policy';

use Perl::Critic::Utils qw(:severities);

our $VERSION = '1.0';

sub supported_parameters { return (); }
sub default_severity     { return $SEVERITY_LOW; }
sub default_themes       { return qw(core maintenance); }
sub applies_to           { return 'PPI::Document'; }

sub violates {
    my ($self, $document) = @_;

    my $all_tokens = $document->find('PPI::Token') || [];
    my @violations;
    my $newline_count = 0;
    my $last_newline;
    my $reported = 0;

    for my $tok (@{$all_tokens}) {
        if (!$tok->isa('PPI::Token::Whitespace')) {
            $newline_count = 0;
            $last_newline  = undef;
            $reported      = 0;
            next;
        }
        my $content = $tok->content;
        my $count   = ($content =~ tr/\n//);
        if ($count > 0) {
            $newline_count += $count;
            $last_newline = $tok;

            if ($newline_count >= 3 && !$reported) {
                push @violations, $self->violation(
                    'Consecutive blank lines',
                    'More than one consecutive blank line is not allowed.',
                    $tok,
                );
                $reported = 1;
            }
        }
    }

    if ($newline_count == 2 && $last_newline) {
        push @violations, $self->violation(
            'Duplicate trailing blank line at end of file',
            'Files must end with exactly one newline character.',
            $last_newline,
        );
    }

    return @violations;
}

1;

__END__

=head1 NAME

Perl::Critic::Policy::Vvovgonik::CodeLayout::ProhibitConsecutiveBlankLines - Detects multiple consecutive blank lines

=head1 DESCRIPTION

Reports code sections where more than one blank line appears in a row.
At most one blank line between code blocks is allowed.

=head1 CONFIGURATION

This policy is not configurable except for the standard options.

=cut

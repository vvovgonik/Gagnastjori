package Perl::Critic::Policy::Vvovgonik::NamingConventions::NameLength;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;

use 5.006001;
use English qw< -no_match_vars >;
use Readonly;

use Perl::Critic::Utils qw<
    :booleans :characters :severities
    is_perl_global
>;
use Perl::Critic::Utils::Perl qw< symbol_without_sigil >;

use parent 'Perl::Critic::Policy';

# $ PERL5LIB=server/lib perlcritic --quiet --only --statistics --single-policy Vvovgonik::NamingConventions::NameLength server/lib/* ...

our $VERSION = '0.1';

Readonly::Hash my %NAME_FOR_TYPE => (
    'label'      => 'Label',
    'subroutine' => 'Subroutine',
    'variable'   => 'Variable',
);

Readonly::Scalar my $EXPL          => q{Consider refactoring};
Readonly::Scalar my $PACKAGE_REGEX => qr/ :: | ' /xms;

#-----------------------------------------------------------------------------

# Can't handle named parameters yet.
sub supported_parameters {
    return ({
            'name'           => 'min_length_variable',
            'description'    => 'Minimal length of variables.',
            'default_string' => '4',
            'behavior'       => 'integer',
        },
        {
            'name'           => 'max_length_variable',
            'description'    => 'Maximal length of variables.',
            'default_string' => '64',
            'behavior'       => 'integer',
        },
        {
            'name'           => 'min_length_subroutine',
            'description'    => 'Minimal length of subroutines.',
            'default_string' => '4',
            'behavior'       => 'integer',
        },
        {
            'name'           => 'max_length_subroutine',
            'description'    => 'Maximal length of subroutines.',
            'default_string' => '64',
            'behavior'       => 'integer',
        },
        {
            'name'           => 'ignore_this',
            'description'    => 'These names will be ignored.',
            'default_string' => '',
            'behavior'       => 'string',
        },
    );
}

sub default_severity { return $SEVERITY_MEDIUM; }
sub default_themes   { return qw< core pbp cosmetic >; }
sub applies_to       { return qw< PPI::Statement PPI::Token::Label PPI::Token::Symbol >; }

#-----------------------------------------------------------------------------

sub violates {
    my ($self, $elem) = @_;

    if ($elem->isa('PPI::Token::Symbol')) {
        return $self->_variable_length($elem);
    }

    if ($elem->isa('PPI::Statement::Sub')) {
        return $self->_subroutine_length($elem);
    }

    if ($elem->isa('PPI::Token::Label')) {
        return $self->_label_length($elem);
    }

    return;
}

sub _a_or_b_in_special_context {

    # $a und $b sind keine globalen Variabeln in diesen Kontexten, dafür aber
    # stehende Ausdrücke in Perl, die damit nicht weiter untersucht werden.
    my ($self, $elem) = @_;

    my $parent = $elem->parent;
    while (defined $parent) {
        if ($parent->isa('PPI::Statement') && $parent->content =~ m/\bsort\b|\breduce\b/x) {
            return 1; # Keine Verletzung, da innerhalb von `sort`
        }
        $parent = $parent->parent;
    }

    # Wenn kein `sort`-Block gefunden wurde, behandle als normale Variable
    return 0;
}

sub _variable_length {
    my ($self, $elem) = @_;

    # Der Name der Variable
    my $name = $elem->content;

    # Überspringe $a und $b im Kontext von `sort`
    if (($name eq '$a' || $name eq '$b') && !$self->_a_or_b_in_special_context($elem)) {

        # Führe die Längenprüfung symbolisch durch, a und b sind eh ausserhalb sort nicht wirklich erlaubt
        return $self->_check_length(
            symbol_without_sigil($name),
            $name,
            'variable',
            $elem,
        );
    }

    # Prüfe, ob das Symbol einen voll qualifizierten Namen hat oder eine Perl-Globalvariable ist
    return if $name =~ m/$PACKAGE_REGEX/xms;
    return if is_perl_global($name);

    # Führe die Längenprüfung durch
    return $self->_check_length(
        symbol_without_sigil($name),
        $name,
        'variable',
        $elem,
    );
}

sub _subroutine_length {
    my ($self, $elem) = @_;

    # These names are fixed and you've got no choice what to call them.
    return if $elem->isa('PPI::Statement::Scheduled');

    my $name = $elem->name();
    $name =~ s{ .* :: }{}smx; # Allow for "sub Some::Package::foo {}"

    return $self->_check_length($name, $name, 'subroutine', $elem);
}

sub _is_not_real_label {
    my ($elem) = @_;

    # PPI misparses part of a ternary expression as a label
    # when the token to the left of the ":" is a bareword.
    # See http://rt.cpan.org/Ticket/Display.html?id=41170
    # For example...
    #
    # $foo = $condition ? undef : 1;
    #
    # PPI thinks that "undef" is a label.  To workaround this,
    # I'm going to check that whatever PPI thinks is the label,
    # actually is the first token in the statement.  I believe
    # this should be true for all real labels.

    my $stmnt       = $elem->statement() || return;
    my $first_child = $stmnt->schild(0)  || return;
    return $first_child ne $elem;
}

sub _label_length {
    my ($self, $elem) = @_;

    return if _is_not_real_label($elem);
    my $label = $elem->content();
    $label =~ s/ \s* : \z //xms;
    return $self->_check_length($label, $label, 'label', $elem);
}

sub _check_length {
    my ($self, $to_match, $full_name, $name_type, $elem) = @_;

    my @ignore_list = split m/ /, $self->{'_ignore_this'};
    return if grep { $full_name eq $_ } @ignore_list;

    my %minlength = (
        'label'      => $self->{'_min_length_variable'},
        'subroutine' => $self->{'_min_length_subroutine'},
        'variable'   => $self->{'_min_length_variable'},
    );
    my %maxlength = (
        'label'      => $self->{'_max_length_variable'},
        'subroutine' => $self->{'_max_length_subroutine'},
        'variable'   => $self->{'_max_length_variable'},
    );

    my $length  = length($to_match);
    my $message = '';
    if ($length < $minlength{$name_type}) {
        $message = 'Length too short. MinimalLength: ' . $minlength{$name_type};
    }
    if ($length > $maxlength{$name_type}) {
        $message = 'Length exceed MaximalLength: ' . $maxlength{$name_type};
    }

    if ($message) {
        return $self->violation(
            qq<$NAME_FOR_TYPE{$name_type} "$full_name" $message>,
            $EXPL,
            $elem,
        );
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

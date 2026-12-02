package Perl::Critic::Policy::Vvovgonik::Modules::RequireExplicitInclusion;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use strict;
use warnings;
use utf8;

use parent 'Perl::Critic::Policy::Modules::RequireExplicitInclusion';

use Perl::Critic;
use Perl::Critic::StricterSubs::Utils qw(&get_package_names_from_package_statements);

{
    no warnings 'redefine'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    *Perl::Critic::Policy::Modules::RequireExplicitInclusion::policy_short_name =
        sub { return __PACKAGE__ =~ s{Perl::Critic::Policy::}{}xmrs; };
}

sub violates {
    my ($self, undef, $doc) = @_;

    my @declared_packages = get_package_names_from_package_statements($doc);
    return if @declared_packages > 1;

    return $self->SUPER::violates(undef, $doc);
}

sub supported_parameters {
    return ({
            'name'           => 'nested_packages',
            'description'    => 'This modules will be used as valid base.',
            'default_string' => '',
            'behavior'       => 'string',
        },
    );
}

# Overrides the method of Perl::Critic::Policy::Modules::RequireExplicitInclusion
# (called by its violates) to accept nested packages
sub _find_violations { ## no critic (ProhibitUnusedPrivateSubroutines) - called by the parent class
    my ($self, $doc, $included_packages, $finder, $package_extractor) = @_;
    my @violations;

    my @nested_packages = split(' ', $self->{'_nested_packages'});
    for my $call ($finder->($doc)) {
        my $package = $package_extractor->($call);
        next if exists $included_packages->{$package};

        if (grep { $call =~ m/\Q$_\E::/x && exists $included_packages->{$_} } @nested_packages) {
            next;
        } else {
            next if $self->_find_method_without_need_of_package($doc, 'catch', $call);

            # find the package which contains the nested package $call
            for my $nested_package (@nested_packages) {
                if ($call =~ m/\Q$nested_package\E::/x) {
                    $package = $nested_package;
                    last;
                }
            }
        }

        my $desc = qq{Use of "$call" without including "$package"};
        my $expl = 'Without importing a package, it is unlikely that references to things inside it even exist.';
        push @violations, $self->violation($desc, $expl, $call);
    }

    return @violations;
}

sub _find_method_without_need_of_package {
    my ($self, $doc, $method, $package) = @_;

    my $calls = $doc->find(sub {
        my (undef, $elem) = @_;
        return $elem->isa('PPI::Token::Word') && $elem->content eq $method && $elem->snext_sibling->content eq $package;
    });

    return 1 if $calls;
    return 0;
}

1;

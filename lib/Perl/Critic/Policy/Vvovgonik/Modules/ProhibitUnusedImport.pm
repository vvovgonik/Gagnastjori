package Perl::Critic::Policy::Vvovgonik::Modules::ProhibitUnusedImport;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use strict;
use warnings;
use utf8;

use parent 'Perl::Critic::Policy';

use Perl::Critic::Utils qw(:severities);

our $VERSION = '1.0';

my %PRAGMATA = map { $_ => 1 } qw(
    strict warnings utf8 feature constant lib
    integer overload bytes base vars parent
    English sigtrap Class::Role Exporter
);

my %_class_role_cache;

# Module mit bekannten impliziten Exports — Nutzung anhand spezifischer Symbole erkennbar
my %IMPLICIT_EXPORTS = (
    'Class::Accessor'          => [qw(mk_accessors mk_ro_accessors mk_wo_accessors has)],
    'Locale::TextDomain::UTF8' => [qw(__ __x __p __n __nx __np __npx)],
    'Moo'                      => [qw(has extends with around before after requires)],
);

# Bekannte Tag-Exports für statische Prüfung
my %TAG_EXPORTS = (
    'Error' => {':try' => [qw(try catch with except otherwise finally)]},
);

sub supported_parameters {
    return ({
            'name'           => 'ignore_modules',
            'description'    => 'These modules will be ignored',
            'default_string' => '',
            'behavior'       => 'string',
        },
        {
            'name'           => 'implicit_export_modules',
            'description'    => 'Module=[sym1,sym2] pairs for project-specific implicit export detection',
            'default_string' => '',
            'behavior'       => 'string',
        },
    );
}

sub default_severity { return $SEVERITY_MEDIUM; }
sub default_themes   { return qw(core maintenance); }
sub applies_to       { return 'PPI::Document'; }

sub violates {
    my ($self, $document) = @_;

    my $includes = $document->find('PPI::Statement::Include') || [];

    # Sammle alle Words im Code (außer aus use/require)
    my %words;
    if (my $wds = $document->find('PPI::Token::Word')) {
        for my $word (@{$wds}) {
            if (my $inc = _include_statement($word)) {
                next unless $PRAGMATA{$inc->module || ''};
            }

            $words{$word->content} = 1;
        }
    }

    # Sammle Variablen für Prüfungen auf implizite Exports (z.B. mk_accessors)
    if (my $syms = $document->find('PPI::Token::Symbol')) {
        for my $sym (@{$syms}) {
            next if _include_statement($sym);
            $words{$sym->content} = 1;
        }
    }

    # Sammle Modulnamen aus einfach-quotierten Strings (z.B. tie %h, 'Tie::IxHash')
    if (my $tokens = $document->find('PPI::Token::Quote::Single')) {
        for my $tok (@{$tokens}) {
            next if _include_statement($tok);
            my $content = $tok->content;
            $content =~ s/^'//x;
            $content =~ s/'$//x;
            $words{$content} = 1 if $content =~ m/^\w[\w:]*$/x;
        }
    }

    # Sammle Variablen aus interpolierten Strings und Regexen — PPI liefert dort
    # keine eigenen Symbol-Tokens (z.B. "$FindBin::Bin" in dq-Strings oder s///)
    for my $type (qw(
        PPI::Token::Quote::Double
        PPI::Token::QuoteLike::Backtick
        PPI::Token::Regexp::Match
        PPI::Token::Regexp::Substitute
    ))
    {
        if (my $tokens = $document->find($type)) {
            for my $tok (@{$tokens}) {
                my $content = $tok->content;
                $words{$_} = 1 for $content =~ m/(\$[\w:]+)/gx;
            }
        }
    }

    # Lade konfigurierbare Pakete, die ignoriert werden sollen
    my %config_ignore;
    if (my $cfg = $self->{'_ignore_modules'}) {
        $config_ignore{$_} = 1 for split m/ /, $cfg;
    }

    # Lade projektspezifische Module mit impliziten Exports aus der Konfiguration
    my %config_implicit_exports;
    if (my $cfg = $self->{'_implicit_export_modules'}) {
        my @pairs = $cfg =~ m/([\w:]+)=\[([^\]]*)\]/gx;
        while (my ($mod, $syms) = splice @pairs, 0, 2) {
            $config_implicit_exports{$mod} = [split m/,/x, $syms];
        }
    }

    my @violations;

    for my $inc (@{$includes}) {
        next unless $inc->type eq 'use';
        my $module = $inc->module or next;

        # überspringe bekannte Pragmata oder konfigurierte Ignores
        next if $PRAGMATA{$module} || $config_ignore{$module};

        # Module mit impliziten Exports: nur anschlagen wenn kein Nutzungs-Pattern gefunden
        if (my $syms = $IMPLICIT_EXPORTS{$module} // $config_implicit_exports{$module}) {
            push @violations, $self->violation('Unused module import', "Module \"$module\" is never used in this file", $inc)
                unless grep { $words{$_} } @{$syms};
            next;
        }

        # ---- Extrahiere importierte Symbole via schildren ----
        # PPI::Statement::Include::arguments() gibt in PPI 1.281 keinen brauchbaren Wert zurück.
        # Struktur: [0] use-Keyword, [1] Modulname, [2..] Argumente (ohne Semikolon/Versionsnummer)
        my @imports;
        my @inc_children = $inc->schildren;
        my @arg_tokens   = grep { !$_->isa('PPI::Token::Structure') && !$_->isa('PPI::Token::Number') } @inc_children[2 .. $#inc_children];

        for my $tok (@arg_tokens) {
            my @parts = $tok->isa('PPI::Structure::List') ? @{$tok->find(sub { _is_import_token($_[1]); }) || []} :
                ($tok);
            push @imports, map { _import_names($_) } @parts;
        }

        my $used = 0;

        # Bekannte Tags expandieren statt überspringen
        if (my $tag_map = $TAG_EXPORTS{$module}) {
            my @expanded;
            for my $sym (@imports) {
                if ($sym =~ m/^:/x && exists $tag_map->{$sym}) {
                    push @expanded, @{$tag_map->{$sym}};
                } else {
                    push @expanded, $sym;
                }
            }

            # Fallback: raw content prüfen wenn arguments nicht geparst werden konnte
            if (!@expanded) {
                my $stmt = $inc->content;
                for my $tag (keys %{$tag_map}) {
                    if ($stmt =~ m/\Q$tag\E/x) {
                        push @expanded, @{$tag_map->{$tag}};
                    }
                }
            }
            @imports = @expanded;
        }

        # Generische Tag-Imports (:tag) können nicht statisch geprüft werden
        # (nicht für Module mit bekannten Tag-Exports — die wurden bereits expandiert)
        unless (exists $TAG_EXPORTS{$module}) {
            next if grep { m/^:/x } @imports;
            next if grep { m/^-\w/x } @imports; # options like -profile => ... configure the module
            next if $inc->content =~ m/\bqw\b.*:\w/x;
        }

        # Symbole benutzt?
        for my $sym (@imports) {
            if ($words{$sym}) {
                $used = 1;
                last;
            }
        }

        # Modulname oder vollqualifizierte Symbole benutzt?
        if (!$used) {
            if ($words{$module}) {
                $used = 1;
            } else {
                for my $sym (keys %words) {
                    (my $bare = $sym) =~ s/^[\$\@\%\&]//x;
                    if ($bare =~ m/^\Q$module\E::/x) {
                        $used = 1;
                        last;
                    }
                }
            }
        }

        push @violations, $self->violation('Unused module import', "Module \"$module\" is never used in this file", $inc)
            unless $used || _is_class_role($module);
    }

    return @violations;
}

# Tokens of an import list that name symbols
sub _is_import_token {
    my ($elem) = @_;
    return $elem->isa('PPI::Token::Word') || $elem->isa('PPI::Token::QuoteLike::Words') || $elem->isa('PPI::Token::Quote::Single');
}

# Imported names of one token of an import list (without a leading &)
sub _import_names {
    my ($tok) = @_;
    return $tok->content =~ s/^&//rx      if $tok->isa('PPI::Token::Word');
    return map { s/^&//rx } $tok->literal if $tok->isa('PPI::Token::QuoteLike::Words');
    if ($tok->isa('PPI::Token::Quote::Single')) {
        my $raw = $tok->literal;
        return length $raw ? $raw : ();
    }
    return;
}

sub _include_statement {
    my ($token) = @_;

    my $stmt = $token->statement;
    return $stmt if $stmt && $stmt->isa('PPI::Statement::Include');
    return;
}

sub _is_class_role {
    my ($module) = @_;

    return $_class_role_cache{$module} if exists $_class_role_cache{$module};

    (my $file = $module) =~ s{::}{/}gx;
    $file .= '.pm';

    for my $dir (@INC) {
        next if ref $dir;
        next unless -f "$dir/$file";
        open(my $filehandle, '<', "$dir/$file") or next;
        while (my $line = <$filehandle>) {
            if ($line =~ m/^\s*use\s+Class::Role\s*(?:;|-|\()/x) {
                close $filehandle;
                $_class_role_cache{$module} = 1;
                return 1;
            }
        }
        close $filehandle;
        $_class_role_cache{$module} = 0;
        return 0;
    }

    $_class_role_cache{$module} = 0;
    return 0;
}

1;

__END__

=head1 NAME

Perl::Critic::Policy::Vvovgonik::Modules::ProhibitUnusedImport - Detects unused 'use Module;' statements

=head1 DESCRIPTION

This policy reports C<use> statements where the module or the imported symbols
are not used in the file.

=head2 Automatic detection

The following are recognised as "used" without any configuration:

=over 4

=item * Pragmata: C<strict>, C<warnings>, C<utf8>, C<feature>, C<parent>, C<sigtrap>, C<Class::Role>, C<Exporter>, and others

=item * Modules with explicit import lists — any listed symbol that appears in the code

=item * Fully qualified calls: C<Foo::Bar::baz(...)> or C<Foo::Bar-E<gt>method>

=item * Package variables: C<$Foo::Bar::var> in strings, regexes, or plain code

=item * Module names passed as strings: C<tie %h, 'Tie::IxHash'>

=item * Tag imports: C<use Error qw(:try)> — C<try>/C<catch> etc. are expanded statically

=item * Built-in implicit exporters: C<Moo> (C<has>, C<extends>, ...), C<Class::Accessor> (C<mk_accessors>, ...),
C<Locale::TextDomain::UTF8> (C<__>, C<__x>, ...)

=item * Class::Role module definitions — any module that contains C<use Class::Role;> is recognised
as a role and treated as a side-effect import (auto-detected via C<@INC> lookup)

=back

=head2 Configuration

Modules to skip entirely:

    [Vvovgonik::Modules::ProhibitUnusedImport]
    ignore_modules = Some::Module Other::Module

Project-specific modules with implicit exports, detectable via known symbols:

    [Vvovgonik::Modules::ProhibitUnusedImport]
    implicit_export_modules = My::Logger=[$log] My::Transactions=[transact,retry]

The format is C<Module=[sym1,sym2]>, entries space-separated. The module is only
flagged if none of the listed symbols appear in the file.

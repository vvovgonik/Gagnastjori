package Gagnastjori::Service::I18N;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;
use Mojo::File qw(path);
use Locale::PO;

# User interface translations from gettext catalogs (po/<language>.po).
# English is the source language: msgids are the English texts, so "en"
# needs no catalog. Fuzzy and untranslated entries fall back to English.

has 'dir'; # directory with the .po files
has 'catalogs' => sub { +{}; };

my $SOURCE_LANGUAGE = 'en';

# Native names for the language switcher; others are shown by their code
my %NATIVE_NAMES = (
    'de' => 'Deutsch',
    'en' => 'English',
    'fr' => 'Français',
    'he' => 'עברית',
);

# Scripts written right to left
my %RTL = map { $_ => 1 } qw(ar dv fa he ps ur yi);

# Language codes as used for file names and the API: "de", "pt_BR"
my $CODE = qr/\A[a-z]{2,3}(?:_[A-Z]{2})?\z/x;

sub new ($class, @args) {
    my $self = $class->SUPER::new(@args);
    $self->load;
    return $self;
}

# (Re)read all catalogs from dir
sub load ($self) {
    my %catalogs;
    for my $file (path($self->dir)->list->grep(sub { $_->basename =~ m/\.po\z/x; })->each) {
        my $code = $file->basename('.po');
        next if $code !~ $CODE || $code eq $SOURCE_LANGUAGE;
        $catalogs{$code} = _read_catalog($file);
    }
    $self->catalogs(\%catalogs);
    return $self;
}

# Supported language codes, source language first
sub codes ($self) {
    return ($SOURCE_LANGUAGE, sort keys %{$self->catalogs});
}

sub is_supported ($self, $code) {
    return defined $code && !ref $code && ($code eq $SOURCE_LANGUAGE || exists $self->catalogs->{$code});
}

# [{code, name, dir}] for the language switcher
sub languages ($self) {
    return [map { +{'code' => $_, 'name' => $NATIVE_NAMES{$_} // $_, 'dir' => $self->direction($_)} } $self->codes];
}

sub direction ($self, $code) {
    my ($language) = split m/_/x, $code // '';
    return $RTL{$language // ''} ? 'rtl' : 'ltr';
}

# Best supported language for an Accept-Language header, else English
sub negotiate ($self, $header) {
    my @wanted;
    for my $part (split m/\s*,\s*/x, $header // '') {
        my ($tag, @params) = split m/\s*;\s*/x, $part;
        next if !defined $tag || $tag eq '' || $tag eq '*';
        my ($quality) = map { m/\Aq=([01](?:\.\d{0,3})?)\z/ix } @params;
        $quality //= 1;
        push @wanted, [$tag, $quality + 0, scalar @wanted] if $quality > 0;
    }
    for my $entry (sort { $b->[1] <=> $a->[1] || $a->[2] <=> $b->[2]; } @wanted) {
        my ($language, $region) = split m/-/x, $entry->[0];
        $language = lc $language;
        my $full = defined $region && length $region == 2 ? $language . '_' . uc $region : undef;
        return $full if defined $full && $self->is_supported($full);
        return $language if $self->is_supported($language);
    }
    return $SOURCE_LANGUAGE;
}

# Translate one message for templates (no plural forms needed there)
sub translate ($self, $code, $msgid) {
    my $catalog = $self->catalogs->{$code // ''} or return $msgid; # no autovivification
    my $text    = $catalog->{'messages'}{$msgid};
    return ref $text ? $text->[0] : $text // $msgid;
}

# Catalog for the frontend: { language, dir, plural_forms, messages }
# messages: msgid (or "context\x04msgid") => translation, or [forms] for plurals
sub catalog ($self, $code) {
    my $catalog = $self->catalogs->{$code} // {'plural_forms' => 'nplurals=2; plural=(n != 1);', 'messages' => {}};
    return {
        'language'     => $code,
        'dir'          => $self->direction($code),
        'plural_forms' => $catalog->{'plural_forms'},
        'messages'     => $catalog->{'messages'},
    };
}

sub _read_catalog ($file) {
    my $entries = Locale::PO->load_file_asarray($file->to_string, 'UTF-8') // [];
    my %catalog = ('plural_forms' => 'nplurals=2; plural=(n != 1);', 'messages' => {});
    for my $entry (@{$entries}) {
        next if $entry->obsolete;
        my $msgid = _text($entry->msgid);
        if ($msgid eq '') {
            my ($forms) = _text($entry->msgstr) =~ m/^Plural-Forms:\s*(.+?)\s*$/mx;
            $catalog{'plural_forms'} = $forms if $forms;
            next;
        }
        next if $entry->fuzzy;

        my $translation;
        if (defined $entry->msgid_plural) {
            my $forms = $entry->msgstr_n // {};
            my @forms = map { _text($forms->{$_}) } sort { $a <=> $b; } keys %{$forms};
            next if !@forms || grep { $_ eq '' } @forms;
            $translation = \@forms;
        } else {
            $translation = _text($entry->msgstr);
            next if $translation eq '';
        }
        my $context = defined $entry->msgctxt ? _text($entry->msgctxt) . "\x04" : '';
        $catalog{'messages'}{$context . $msgid} = $translation;
    }
    return \%catalog;
}

# Quoted PO string to text
sub _text ($quoted) {
    return '' if !defined $quoted;
    return Locale::PO->dequote($quoted);
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::I18N - gettext catalogs for the user interface

=head1 DESCRIPTION

Reads C<po/*.po> (English msgids) with L<Locale::PO> and serves them to the
frontend as JSON (C<GET /i18n/:language.json>) and to templates (helper
C<l>). The language of a request is the user's stored preference, else the
best match for C<Accept-Language>, else English. Right-to-left languages
(e.g. Hebrew) set C<< <html dir="rtl"> >>.

=cut

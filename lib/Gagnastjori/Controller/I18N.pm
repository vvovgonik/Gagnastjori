package Gagnastjori::Controller::I18N;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::JSON qw(encode_json);
use Mojo::Util qw(md5_sum);

# GET /i18n/:language.json
#
# { language, dir, plural_forms, messages } for public/js/i18n.js. Cached by
# the browser and revalidated with an ETag.
sub catalog ($self) {
    my $language = $self->param('language');
    return $self->reply->json_error(404, 'Unknown language') if !$self->i18n->is_supported($language);

    my $body = encode_json($self->i18n->catalog($language));
    my $etag = md5_sum($body);
    $self->res->headers->cache_control('no-cache');
    return $self->rendered(304) if $self->is_fresh('etag' => $etag);
    $self->res->headers->content_type('application/json;charset=UTF-8');
    return $self->render('data' => $body);
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::I18N - Translation catalogs for the frontend

=cut

package Gagnastjori::Sessions;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Sessions';

# "auto": the cookie gets the Secure flag when the request came over HTTPS
# (behind a reverse proxy: X-Forwarded-Proto, with proxy support on);
# 1: always; 0: never
has 'secure_mode' => 'auto';

sub store ($self, $c) {

    # store runs synchronously: the flag cannot leak into another request
    local $self->{'secure'} = $self->secure_for($c);
    return $self->SUPER::store($c);
}

# Whether cookies of the response get the Secure flag
sub secure_for ($self, $c) {
    return $self->secure_mode if $self->secure_mode ne 'auto';
    return $c->req->is_secure ? 1 : 0;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Sessions - Session cookies with the Secure flag by request

=head1 DESCRIPTION

L<Mojolicious::Sessions> with C<secure_mode>: C<auto> (default) sets the
C<Secure> flag for requests over HTTPS, C<1> always, C<0> never (local
development over plain HTTP). Configured with C<secure_cookies>.

=cut

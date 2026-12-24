package Gagnastjori::Exception;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojo::Exception';

# HTTP status and API error fields; message() mirrors "error".
has 'status' => 500;
has 'error'  => sub ($self) { return $self->message; };

# provider_status, retry_after, category: answers of an AI provider;
# permission: the capability a 403 lacks; gained_permission: the one a rename or
# move would give
my @FIELDS = qw(detail position sqlstate hint fields provider_status retry_after category permission gained_permission);
has [@FIELDS];

# Names of the API error fields besides status and error
sub field_names ($class) { return @FIELDS; }

# Gagnastjori::Exception->throw(404, 'Server not found', detail => '...')
sub throw ($class, $status, $error, %fields) {
    my $exception = $class->new($error)->status($status)->error($error);
    $exception->$_($fields{$_}) for grep { defined $fields{$_} } @FIELDS;
    die $exception; ## no critic (RequireCarping) - exception object
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Exception - Exception carrying an HTTP status and API error fields

=head1 SYNOPSIS

  Gagnastjori::Exception->throw(404, 'Server not found');

  # in a controller
  my $database = eval { $c->connmgr->database(...) } or return $c->reply->pg_error($@);

L<Gagnastjori::Plugin::Errors/"reply-E<gt>pg_error"> renders these exceptions
with their own status and fields.

=cut

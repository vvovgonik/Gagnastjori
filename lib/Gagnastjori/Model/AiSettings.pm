package Gagnastjori::Model::AiSettings;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;

# AI assistant settings per user (see migrations/gagnastjori.sql). The API key
# is stored encrypted; find never returns it, only has_api_key.

has 'sqlite';

my @WRITABLE = qw(provider model effort optimize_effort api_key_encrypted sample_rows consent_at);

# { provider, model, effort, optimize_effort, sample_rows, consent_at, has_api_key, updated_at } or undef
sub find ($self, $user_id) {
    return $self->sqlite->db->select(
        'ai_settings',
        [qw(provider model effort optimize_effort sample_rows consent_at updated_at), \'api_key_encrypted IS NOT NULL AS has_api_key'],
        {'user_id' => $user_id},
    )->hash;
}

# The same with api_key_encrypted
sub find_with_secret ($self, $user_id) {
    return $self->sqlite->db->select('ai_settings', undef, {'user_id' => $user_id})->hash;
}

# Insert or update the given fields (others stay as they are)
sub save ($self, $user_id, $fields) {
    my %row = map { $_ => $fields->{$_} } grep { exists $fields->{$_} } @WRITABLE;
    return if !%row;
    my @columns = sort keys %row;
    my $sql =
        'INSERT INTO ai_settings (user_id, ' .
        join(', ', @columns) .
        ') VALUES (?' .
        (', ?' x @columns) . ') ' .
        'ON CONFLICT (user_id) DO UPDATE SET ' .
        join(', ', map { "$_ = excluded.$_" } @columns) .
        q{, updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')};
    $self->sqlite->db->query($sql, $user_id, @row{@columns});
    return;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::AiSettings - Per-user settings of the AI assistant

=head1 DESCRIPTION

C<api_key_encrypted> must already be encrypted (L<Gagnastjori::Service::Crypto>,
context C<ai:$user_id>); C<find> reports C<has_api_key> instead of the key.

=cut

package Gagnastjori::Model::QueryHistory;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;

has 'sqlite';
has 'max_limit' => 500;

my @WRITABLE = qw(user_id server_id dbname sql duration_ms row_count error ai_prompt);

# Returns the new entry id.
sub add ($self, $entry) {
    my %row = map { $_ => $entry->{$_} } grep { exists $entry->{$_} } @WRITABLE;
    return $self->sqlite->db->insert('query_history', \%row)->last_insert_id;
}

# Newest first. Options: server_id, dbname, limit, offset.
sub list ($self, $user_id, %opt) {
    my %where = ('user_id' => $user_id);
    for my $key (qw(server_id dbname)) {
        $where{$key} = $opt{$key} if defined $opt{$key};
    }

    my $limit = $opt{'limit'} // 100;
    $limit = $self->max_limit if $limit > $self->max_limit || $limit < 1;
    my $offset = $opt{'offset'} // 0;
    $offset = 0 if $offset < 0;

    return $self->sqlite->db->select(
        'query_history', undef, \%where,
        {'order_by' => {'-desc' => ['executed_at', 'id']}, 'limit' => $limit, 'offset' => $offset},
    )->hashes->to_array;
}

# Delete all entries of a user (optionally only for one server).
sub clear ($self, $user_id, %opt) {
    my %where = ('user_id' => $user_id);
    $where{'server_id'} = $opt{'server_id'} if defined $opt{'server_id'};
    return $self->sqlite->db->delete('query_history', \%where)->rows;
}

# Keep only the newest $keep entries of a user.
sub prune ($self, $user_id, $keep) {
    return $self->sqlite->db->query(
        'DELETE FROM query_history WHERE user_id = ? AND id NOT IN (' .
            'SELECT id FROM query_history WHERE user_id = ? ORDER BY executed_at DESC, id DESC LIMIT ?)',
        $user_id, $user_id, $keep,
    )->rows;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::QueryHistory - Executed SQL statements per user

=cut

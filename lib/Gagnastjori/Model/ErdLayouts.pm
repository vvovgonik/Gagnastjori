package Gagnastjori::Model::ErdLayouts;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;
use Mojo::JSON qw(decode_json encode_json);

# Saved table positions of entity-relationship diagrams, per user, server,
# database and scope, with the diagram's choice to show column details
# (see migrations/gagnastjori.sql)

has 'sqlite';

# { positions => [{schema, name, x, y, details?}], details => 0|1 } or undef
sub find ($self, $user_id, $server_id, $dbname, $scope) {
    my $row = $self->sqlite->db->select(
        'erd_layouts', ['positions', 'details'],
        {'user_id' => $user_id, 'server_id' => $server_id, 'dbname' => $dbname, 'scope' => $scope},
    )->hash or return;
    return {'positions' => decode_json($row->{'positions'}), 'details' => $row->{'details'} ? 1 : 0};
}

sub save ($self, $user_id, $server_id, $dbname, $scope, $positions, $details = 1) {
    $self->sqlite->db->query(
        'INSERT INTO erd_layouts (user_id, server_id, dbname, scope, positions, details) VALUES (?, ?, ?, ?, ?, ?) ' .
            q{ON CONFLICT (user_id, server_id, dbname, scope) DO UPDATE SET positions = excluded.positions, } .
            q{details = excluded.details, updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')},
        $user_id, $server_id, $dbname, $scope, encode_json($positions), $details ? 1 : 0,
    );
    return;
}

sub remove ($self, $user_id, $server_id, $dbname, $scope) {
    return $self->sqlite->db->delete(
        'erd_layouts', {'user_id' => $user_id, 'server_id' => $server_id, 'dbname' => $dbname, 'scope' => $scope},
    )->rows;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::ErdLayouts - Saved layouts of entity-relationship diagrams

=cut

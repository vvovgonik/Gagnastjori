package Gagnastjori::Model::AuditLog;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;
use Mojo::JSON qw(encode_json);

has 'sqlite';
has 'max_limit' => 1000;

# $entry: {user_id, action, capability?, target? (hash, stored as JSON)}
sub add ($self, $entry) {
    my $target = $entry->{'target'};
    return $self->sqlite->db->insert(
        'audit_log',
        {
            'user_id'    => $entry->{'user_id'},
            'action'     => $entry->{'action'},
            'capability' => $entry->{'capability'},
            'target'     => ref $target ? encode_json($target) : $target,
        },
    )->last_insert_id;
}

# Kinds of entries for filtering: denied requests, administrative changes,
# privileged actions (everything else)
my %CATEGORY = (
    'denied'     => q{a.action = 'denied'},
    'admin'      => q{a.action LIKE 'admin.%'},
    'privileged' => q{a.action <> 'denied' AND a.action NOT LIKE 'admin.%'},
);

sub categories ($class) { my @names = sort keys %CATEGORY; return @names; }

# Newest first, with the user name. Options: user_id, action, category
# (denied, admin, privileged), capability, from, to (timestamps as stored,
# compared as text), search (in action and target), limit, offset.
sub list ($self, %opt) {
    my (@where, @bind);
    for my $column (qw(user_id action capability)) {
        next if !defined $opt{$column};
        push @where, "a.$column = ?";
        push @bind,  $opt{$column};
    }
    push @where, $CATEGORY{$opt{'category'}} if defined $opt{'category'} && $CATEGORY{$opt{'category'}};
    if (defined $opt{'from'}) { push @where, 'a.at >= ?'; push @bind, $opt{'from'}; }
    if (defined $opt{'to'})   { push @where, 'a.at < ?';  push @bind, $opt{'to'}; }
    if (defined $opt{'search'} && length $opt{'search'}) {
        my $pattern = '%' . ($opt{'search'} =~ s/([\\%_])/\\$1/grx) . '%';
        push @where, q{(a.action LIKE ? ESCAPE '\' OR a.target LIKE ? ESCAPE '\' OR u.username LIKE ? ESCAPE '\')};
        push @bind, ($pattern) x 3;
    }
    my $limit = $opt{'limit'} // 100;
    $limit = $self->max_limit if $limit > $self->max_limit || $limit < 1;
    my $where = @where ? 'WHERE ' . join(' AND ', @where) : q{};
    return $self->sqlite->db->query(<<~"SQL", @bind, $limit, $opt{'offset'} // 0)->hashes->to_array;
        SELECT a.id, a.at, a.user_id, u.username, a.action, a.capability, a.target
          FROM audit_log a LEFT JOIN users u ON u.id = a.user_id
         $where
         ORDER BY a.at DESC, a.id DESC
         LIMIT ? OFFSET ?
        SQL
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Model::AuditLog - Denied requests, privileged actions, permission changes

=head1 DESCRIPTION

Entries name the acting user, an action (e.g. C<denied>, C<terminal.start>,
C<admin.grant>), the capability concerned and the target as JSON. SQL texts
and passwords are never stored here.

=cut

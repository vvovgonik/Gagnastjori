package Gagnastjori::Service::Notices;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter qw(import);

use Gagnastjori::Plugin::Errors;

our @EXPORT_OK = qw(collect_notices);

# Messages of the server (INFO, NOTICE, WARNING, e.g. of VACUUM VERBOSE) for
# one database handle while a statement runs:
#
#   my $collector = collect_notices($dbh) or ...;   # undef: one runs already
#   ... run the statement (non-blocking) ...
#   my @messages = $collector->();                  # stops collecting
#
# DBD::Pg passes these messages to warn() when PrintWarn is on; Mojo::Pg
# switches it off for its handles, so while it is on only this handle warns
# with server messages. Messages cannot be told apart by handle, so there is
# at most one collection per process at a time. Other warnings go on to the
# previous handler.

my $ACTIVE;   # {dbh, messages} of the running collection
my $PREVIOUS; # $SIG{__WARN__} before the first collection
my $INSTALLED;

# Server messages start with the (translated) severity and two spaces,
# e.g. "INFO:  ", "WARNING:  ", "WARNUNG:  "
my $SERVER_MESSAGE = qr/\A[[:upper:]]+:[ ][ ]/x;

sub collect_notices ($dbh) {
    return     if $ACTIVE;
    _install() if !$INSTALLED;
    my $collection = {'dbh' => $dbh, 'messages' => [], 'print_warn' => $dbh->{'PrintWarn'}};
    $ACTIVE = $collection;
    $dbh->{'PrintWarn'} = 1;
    return sub {
        return @{$collection->{'messages'}} if !$ACTIVE || $ACTIVE != $collection;
        $collection->{'dbh'}{'PrintWarn'} = $collection->{'print_warn'};
        $ACTIVE = undef;
        return @{$collection->{'messages'}};
    };
}

sub _install () {
    $PREVIOUS        = $SIG{'__WARN__'};
    $INSTALLED       = 1;
    $SIG{'__WARN__'} = \&_warn;         ## no critic (RequireLocalizedPunctuationVars) - process-wide handler, chained
    return;
}

sub _warn (@args) {
    my $text = join q{}, @args;
    if ($ACTIVE && $text =~ $SERVER_MESSAGE) {
        push @{$ACTIVE->{'messages'}}, Gagnastjori::Plugin::Errors::fix_text($text =~ s/\s+\z//rx);
        return;
    }
    return $PREVIOUS->(@args) if ref $PREVIOUS eq 'CODE';
    print {*STDERR} $text;
    return;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Notices - Collect server messages (INFO, WARNING) of one statement

=cut

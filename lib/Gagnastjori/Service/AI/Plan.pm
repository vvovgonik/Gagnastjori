package Gagnastjori::Service::AI::Plan;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Exporter   qw(import);
use Mojo::JSON qw(decode_json);
use Mojo::Promise;
use Mojo::Util   qw(encode);
use Scalar::Util qw(blessed);

use Gagnastjori::Exception;
use Gagnastjori::Plugin::Errors;
use Gagnastjori::Service::PgResults qw(query_checked_p);

our @EXPORT_OK = qw(statement_kind plan_p @PLAN_MODES);

# Execution plan of one statement for the AI assistant (task "optimize"):
#
#   plan_p($database, $statement, { analyze?, timeout_ms? })
#   → promise of { plan: [...] (EXPLAIN JSON), mode: explain|analyze }
#
# $statement is one statement of Service::SQLScript (sql, offset, keyword,
# is_query). EXPLAIN runs in a transaction that is always rolled back:
#
#   explain   EXPLAIN (FORMAT JSON, VERBOSE, COSTS) in a READ ONLY
#             transaction - plans only, nothing is executed (also not for
#             INSERT, UPDATE, DELETE, MERGE)
#   analyze   adds ANALYZE, BUFFERS: the statement IS executed - queries in a
#             READ ONLY transaction (a function that writes fails), data
#             changes in a normal one; both are rolled back afterwards
#
# with SET LOCAL statement_timeout. Errors are rejected as
# Gagnastjori::Exception with the position relative to the statement.

our @PLAN_MODES = qw(none explain analyze);

my %DATA_CHANGE = map { $_ => 1 } qw(INSERT UPDATE DELETE MERGE);

# Keywords of the transaction that ends the plan request
my $ROLLBACK = 'ROLLBACK';

# 'query' (SELECT, WITH, VALUES, TABLE without data changes), 'dml' (INSERT,
# UPDATE, DELETE, MERGE, also inside WITH, and SELECT INTO) or undef for
# statements EXPLAIN does not accept or that are not worth optimizing
sub statement_kind ($statement) {
    return 'query' if $statement->{'is_query'};
    my $keyword = $statement->{'keyword'} // q{};
    return 'dml' if $DATA_CHANGE{$keyword};
    return 'dml' if $keyword =~ m/\A(?:SELECT|WITH|VALUES|TABLE|[(])\z/x; # data change inside WITH, SELECT INTO
    return;
}

sub plan_p ($database, $statement, $options = {}) {
    my $kind = statement_kind($statement)
        // return Mojo::Promise->reject(Gagnastjori::Exception->new('Statement cannot be explained')
            ->status(422)
            ->error('Statement cannot be explained')
            ->detail('Only queries and INSERT, UPDATE, DELETE or MERGE can be optimized'));
    my $analyze = $options->{'analyze'} ? 1 : 0;
    my $timeout = int($options->{'timeout_ms'} // 0);
    my $prefix  = 'EXPLAIN (FORMAT JSON, VERBOSE, COSTS' . ($analyze ? ', ANALYZE, BUFFERS' : q{}) . ') ';
    my $begin   = $analyze && $kind eq 'dml' ? 'BEGIN' : 'BEGIN READ ONLY';
    my $dbh     = $database->dbh;

    # User SQL as in a run: only $1-style placeholders (? is a jsonb operator)
    $dbh->{'pg_placeholder_dollaronly'} = 1;
    $dbh->{'pg_placeholder_nocolons'}   = 1;

    my $in_explain;
    my $chain = $database->query_p($begin);
    $chain = $chain->then(sub { $database->query_p("SET LOCAL statement_timeout = $timeout"); }) if $timeout > 0;
    return $chain->then(sub {
        $in_explain = 1;
        return query_checked_p($database, $prefix . $statement->{'sql'});
    })->then(sub ($results) {
        $in_explain = 0;
        my $json = $results->array->[0];
        my $plan = ref $json ? $json : decode_json(encode('UTF-8', $json));
        return $database->query_p($ROLLBACK)->then(sub { +{'plan' => $plan, 'mode' => $analyze ? 'analyze' : 'explain'}; });
    })->catch(sub ($err) {
        die $err if blessed $err && $err->isa('Gagnastjori::Exception');        ## no critic (RequireCarping) - rethrow
        my $info = Gagnastjori::Plugin::Errors::pg_error_info($err, $database); # read before the rollback
        if (defined $info->{'position'}) {
            my $position = $in_explain ? $info->{'position'} - length $prefix : 0;
            $info->{'position'} = $position >= 1 ? $position : undef;
        }
        my $exception = Gagnastjori::Exception->new($info->{'error'})->status($info->{'status'})->error($info->{'error'});
        $exception->$_($info->{$_}) for grep { defined $info->{$_} } qw(detail position sqlstate hint);
        return $database->query_p($ROLLBACK)->catch(sub { })->then(sub { die $exception; }); ## no critic (RequireCarping) - exception object
    });
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::AI::Plan - Execution plans (EXPLAIN) for the AI assistant, always rolled back

=cut

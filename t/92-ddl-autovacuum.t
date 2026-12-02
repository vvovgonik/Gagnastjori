# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;

use Gagnastjori::Service::DDL::Autovacuum qw(autovacuum_parameters autovacuum_sql reloptions_map);
use Gagnastjori::Service::DDL::Column;
use Gagnastjori::Service::DDL::Table;

# quote_identifier like DBD::Pg, without a database connection
package FakeHandle { ## no critic (RequireFilenameMatchesPackage) - test double for DBD::Pg
    sub new              ($class, $version = 180_000) { return bless {'pg_server_version' => $version}, $class; }
    sub quote_identifier ($self, $name) { return q{"} . ($name =~ s/"/""/gxr) . q{"}; }
    sub quote            ($self, $text) { return q{'} . ($text =~ s/'/''/gxr) . q{'}; }
}

my $pg18     = 180_000;
my %settings = (
    'autovacuum_vacuum_cost_limit' => {'setting' => '-1', 'min_val' => '-1', 'max_val' => '10000', 'unit' => undef, 'source' => 'default'},
    'autovacuum_vacuum_threshold'  =>
        {'setting' => '50', 'min_val' => '0', 'max_val' => '2147483647', 'unit' => undef, 'source' => 'configuration file'},
    'autovacuum_vacuum_cost_delay' => {'setting' => '2', 'min_val' => '-1', 'max_val' => '100', 'unit' => 'ms', 'source' => 'default'},
);
my $table = '"shop"."orders"';

sub sql ($changes, $version = $pg18) { return [autovacuum_sql(FakeHandle->new, $table, $changes, $version, \%settings)]; }

sub fields_of ($code) {
    my $ok = eval { $code->(); 1 };
    return if $ok;
    return [sort keys %{$@->fields // {}}];
}

subtest 'parameters of the server version' => sub {
    my %v14 = map { ($_->{'name'} => $_) } @{autovacuum_parameters(140_000, \%settings)};
    my %v18 = map { ($_->{'name'} => $_) } @{autovacuum_parameters($pg18,   \%settings)};
    ok !$v14{'autovacuum_vacuum_max_threshold'}, 'no maximum threshold before 18';
    ok $v18{'autovacuum_vacuum_max_threshold'},  'from 18 on';
    is $v18{'autovacuum_vacuum_cost_limit'}{'min'},   1,    'storage parameter range narrower than the setting (-1)';
    is $v18{'autovacuum_vacuum_threshold'}{'global'}, '50', 'global value';
    is $v18{'autovacuum_vacuum_cost_delay'}{'unit'},  'ms', 'unit';
    ok !${$v18{'autovacuum_analyze_threshold'}{'toast'}}, 'no TOAST variant for analyze';
    ok ${$v18{'autovacuum_enabled'}{'toast'}},            'TOAST variant';
};

subtest 'SET and RESET' => sub {
    is_deeply sql({'autovacuum_enabled' => \0, 'autovacuum_vacuum_scale_factor' => '0.05', 'autovacuum_vacuum_threshold' => 1000}),
        [
        qq{ALTER TABLE $table SET (autovacuum_enabled = false, autovacuum_vacuum_scale_factor = 0.05, autovacuum_vacuum_threshold = 1000)}],
        'set, sorted';
    is_deeply sql({'autovacuum_analyze_threshold' => undef, 'toast.autovacuum_enabled' => q{}}),
        [qq{ALTER TABLE $table RESET (autovacuum_analyze_threshold, toast.autovacuum_enabled)}], 'reset';
    is_deeply sql({'toast.autovacuum_vacuum_cost_delay' => 0.5, 'autovacuum_freeze_max_age' => undef}),
        [qq{ALTER TABLE $table SET (toast.autovacuum_vacuum_cost_delay = 0.5)}, qq{ALTER TABLE $table RESET (autovacuum_freeze_max_age)}],
        'both';
    is_deeply sql({'autovacuum_enabled' => 'true'}), [qq{ALTER TABLE $table SET (autovacuum_enabled = true)}], 'true as text';
};

subtest 'refused input' => sub {
    is_deeply fields_of(sub { sql({'fillfactor' => 50}); }), ['autovacuum.fillfactor'], 'not an autovacuum parameter';
    is_deeply fields_of(sub { sql({'toast.autovacuum_analyze_threshold' => 5}); }), ['autovacuum.toast.autovacuum_analyze_threshold'],
        'no TOAST variant';
    is_deeply fields_of(sub { sql({'autovacuum_vacuum_max_threshold' => 5}, 170_000); }), ['autovacuum.autovacuum_vacuum_max_threshold'],
        'server version';
    is_deeply fields_of(sub { sql({'autovacuum_vacuum_cost_limit' => 0}); }), ['autovacuum.autovacuum_vacuum_cost_limit'],
        'below the range';
    is_deeply fields_of(sub { sql({'autovacuum_vacuum_scale_factor' => 101}); }), ['autovacuum.autovacuum_vacuum_scale_factor'],
        'above the range';
    is_deeply fields_of(sub { sql({'autovacuum_vacuum_threshold' => '1.5'}); }), ['autovacuum.autovacuum_vacuum_threshold'], 'whole number';
    is_deeply fields_of(sub { sql({'autovacuum_vacuum_threshold' => '1); DROP TABLE x; --'}); }),
        ['autovacuum.autovacuum_vacuum_threshold'], 'no SQL';
    is_deeply fields_of(sub { sql({'autovacuum_enabled' => 'maybe'}); }), ['autovacuum.autovacuum_enabled'], 'boolean';
    is_deeply fields_of(sub { sql({}); }),                                ['autovacuum'],                    'nothing to change';
    is_deeply fields_of(sub { sql([]); }),                                ['autovacuum'],                    'must be an object';
};

subtest 'table: alter and stored parameters' => sub {
    my @sql = Gagnastjori::Service::DDL::Table->alter(
        FakeHandle->new, {'schema' => 'shop', 'name' => 'orders'},
        {'comment' => 'x', 'autovacuum' => {'autovacuum_vacuum_threshold' => 10}, '_autovacuum_settings' => \%settings},
    );
    is $sql[0], qq{ALTER TABLE $table SET (autovacuum_vacuum_threshold = 10)}, 'autovacuum first';
    like $sql[1], qr/\ACOMMENT\ ON\ TABLE/x, 'then the rest';
    is_deeply reloptions_map(['fillfactor=70', 'autovacuum_enabled=false'], ['autovacuum_vacuum_threshold=5']),
        {'autovacuum_enabled' => 'false', 'toast.autovacuum_vacuum_threshold' => '5'}, 'stored parameters of table and TOAST table';
};

subtest 'column: statistics target and distinct values' => sub {
    my $column = sub ($changes) {
        return [
            Gagnastjori::Service::DDL::Column->alter(
                FakeHandle->new, {'schema' => 'shop', 'table' => 'orders', 'name' => 'total'}, $changes,
            ),
        ];
    };
    is_deeply $column->({'statistics' => 500}), [qq{ALTER TABLE $table ALTER COLUMN "total" SET STATISTICS 500}], 'statistics target';
    is_deeply $column->({'statistics' => -1}),  [qq{ALTER TABLE $table ALTER COLUMN "total" SET STATISTICS -1}],  'back to the default';
    is_deeply $column->({'n_distinct' => '-0.5', 'n_distinct_inherited' => 200}),
        [qq{ALTER TABLE $table ALTER COLUMN "total" SET (n_distinct = -0.5, n_distinct_inherited = 200)}], 'distinct values';
    is_deeply $column->({'n_distinct' => undef}), [qq{ALTER TABLE $table ALTER COLUMN "total" RESET (n_distinct)}], 'reset';
    is_deeply fields_of(sub { $column->({'statistics' => 10_001}); }), ['statistics'], 'statistics above 10000';
    is_deeply fields_of(sub { $column->({'statistics' => -2}); }),     ['statistics'], 'below -1';
    is_deeply fields_of(sub { $column->({'n_distinct' => -1.5}); }),   ['n_distinct'], 'below -1';
    is_deeply fields_of(sub { $column->({'n_distinct' => 'many'}); }), ['n_distinct'], 'a number';
};

done_testing;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Test::Mojo;
use Carp qw(croak);
use Gagnastjori::Command::user;

local $ENV{'GAGNASTJORI_MASTER_KEY'} = 'k' x 32;
my $app = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:', 'argon2' => {'t_cost' => 1, 'm_cost' => '1M'}})->app;

sub run_cmd ($input, @args) {
    my $cmd = Gagnastjori::Command::user->new('app' => $app);
    open(my $input_fh, '<', \$input) or croak "Cannot read input: $!";
    $cmd->input($input_fh);
    my $out = '';
    open(my $output_fh, '>', \$out) or croak "Cannot capture output: $!";
    my $old = select $output_fh;           ## no critic (ProhibitOneArgSelect) - the command prints to the selected handle
    my $ok  = eval { $cmd->run(@args); 1 };
    select $old;                           ## no critic (ProhibitOneArgSelect)
    close $output_fh;
    close $input_fh;
    return ($ok ? undef : $@, $out);
}

my ($err, $out) = run_cmd("admin-password-1\n", 'add', 'admin', '--password-stdin');
is $err, undef, 'add succeeded';
like $out, qr/Created\ user\ "admin"/x, 'output';
my $user = $app->users->find_by_username('admin');
ok $app->passwords->verify($user->{'password_hash'}, 'admin-password-1'), 'password stored as hash';

($err) = run_cmd("admin-password-1\n", 'add', 'Admin', '--password-stdin');
like $err, qr/already exists/, 'duplicate rejected';

($err) = run_cmd("short\n", 'add', 'eve', '--password-stdin');
like $err, qr/at least 12 characters/, 'policy enforced';
ok !$app->users->find_by_username('eve'), 'not created';

($err) = run_cmd("whatever-password\n", 'add', 'eve');
like $err, qr/No\ terminal;\ use\ --password-stdin/x, 'interactive prompt needs a terminal';

($err, $out) = run_cmd("new-admin-password\n", 'passwd', 'admin', '--password-stdin');
is $err, undef, 'passwd succeeded';
ok $app->passwords->verify($app->users->find($user->{'id'})->{'password_hash'}, 'new-admin-password'), 'changed';
is $app->audit_log->list->[0]{'action'}, 'admin.user_password', 'audited';
like $app->audit_log->list->[0]{'target'}, qr/"via":"cli"/x, 'as done on the command line';

($err, $out) = run_cmd('', 'list');
like $out, qr/\A$user->{'id'}\tadmin\t\d{4}-/x, 'list';

($err) = run_cmd('', 'passwd', 'ghost', '--password-stdin');
like $err, qr/not found/, 'unknown user';

ok $app->users->find($user->{'id'})->{'is_admin'}, 'first user becomes administrator';
($err) = run_cmd('', 'delete', 'admin');
like $err, qr/last\ enabled\ administrator/x, 'last administrator kept';

($err, $out) = run_cmd("other-password-12\n", 'add', 'temp', '--password-stdin');
unlike $out, qr/administrator/x, 'later users are no administrators';
($err, $out) = run_cmd('', 'delete', 'temp');
like $out, qr/Deleted\ user\ "temp"/x, 'deleted';
is $app->users->count, 1, 'gone';

($err) = run_cmd('', 'frobnicate');
like $err, qr/Usage:\ APPLICATION\ user\ add/x, 'usage on unknown action';

($err) = run_cmd('');
like $err, qr/Usage:\ APPLICATION\ user\ add/x, 'usage without action';

for my $action (qw(add passwd delete)) {
    ($err) = run_cmd("some-long-password\n", $action, '--password-stdin');
    like $err, qr/Usage:/x, "$action without username";
    ($err) = run_cmd("some-long-password\n", $action, '', '--password-stdin');
    like $err, qr/Usage:/x, "$action with empty username";
}

($err) = run_cmd('', 'delete', 'ghost');
like $err, qr/User\ "ghost"\ not\ found/x, 'delete unknown user';

($err) = run_cmd('', 'add', 'eve', '--password-stdin');
like $err, qr/Password\ is\ required/x, 'empty STDIN';
ok !$app->users->find_by_username('eve'), 'not created without password';

# Interactive prompt: answers come from a list instead of a terminal
package PromptedCommand { ## no critic (RequireFilenameMatchesPackage) - test double without a terminal
    use Mojo::Base 'Gagnastjori::Command::user';
    has 'answers' => sub { []; };

    sub _prompt ($self, $label) { ## no critic (ProhibitUnusedPrivateSubroutines) - overrides the terminal prompt
        my ($answer, @rest) = @{$self->answers};
        $self->answers(\@rest);
        return $answer;
    }
}

sub run_prompted ($args, @answers) {
    my $cmd     = PromptedCommand->new('app' => $app, 'answers' => \@answers);
    my $printed = '';
    open(my $output_fh, '>', \$printed) or croak "Cannot capture output: $!";
    my $old = select $output_fh;              ## no critic (ProhibitOneArgSelect) - the command prints to the selected handle
    my $ok  = eval { $cmd->run(@{$args}); 1 };
    select $old;                              ## no critic (ProhibitOneArgSelect)
    close $output_fh;
    return ($ok ? undef : $@, $printed);
}

($err, $out) = run_prompted(['add', 'carol'], 'prompted-password', 'prompted-password');
is $err, undef, 'interactive add';
like $out, qr/Created\ user\ "carol"/x, 'created after prompt';
($err) = run_prompted(['passwd', 'carol'], 'prompted-password', 'other-password-1');
like $err, qr/Passwords\ do\ not\ match/x, 'repeated password differs';
($err) = run_prompted(['passwd', 'carol'], undef, undef);
like $err, qr/Passwords\ do\ not\ match/x, 'no answer';
($err) = run_prompted(['passwd', 'carol'], 'prompted-password', undef);
like $err, qr/Passwords\ do\ not\ match/x, 'no repetition';

subtest 'administrators, disabled users, groups' => sub {
    ($err, $out) = run_cmd("dave-password-12\n", 'add', 'dave', '--group', 'Analyst', '--group', 'viewer', '--password-stdin');
    is $err, undef, 'add with groups';
    like $out, qr/Groups:\ Analyst,\ Viewer/x, 'groups named';
    my $dave = $app->users->find_by_username('dave');
    ok !$dave->{'is_admin'}, 'no administrator';

    ($err) = run_cmd("x-password-1234\n", 'add', 'xavier', '--group', 'Nope', '--password-stdin');
    like $err, qr/Group\ "Nope"\ not\ found/x, 'unknown group';
    ok !$app->users->find_by_username('xavier'), 'not created';

    ($err, $out) = run_cmd('', 'can', 'dave', 'data.read');
    is $out, "yes\n", 'Analyst reads data';
    ($err, $out) = run_cmd('', 'can', 'dave', 'terminal.use');
    is $out, "no\n", 'but has no terminal';
    ($err) = run_cmd('', 'can', 'dave', 'frobnicate');
    like $err, qr/Unknown\ permission/x, 'unknown permission';

    ($err, $out) = run_cmd('', 'groups', 'dave', 'DBA');
    is $out, "DBA\n", 'groups replaced';
    ($err, $out) = run_cmd('', 'can', 'dave', 'terminal.use');
    is $out, "yes\n", 'DBA has a terminal';

    ($err, $out) = run_cmd('', 'list');
    like $out, qr/\tdave\t[^\t]+\t-\tDBA$/mx,    'list shows flags and groups';
    like $out, qr/\tadmin\t[^\t]+\tadmin\t-$/mx, 'administrator flagged';

    ($err, $out) = run_cmd('', 'admin', 'dave', 'on');
    like $out, qr/administrator\ now/x, 'promoted';
    ($err, $out) = run_cmd('', 'admin', 'admin', 'off');
    is $err, undef, 'other administrator may be demoted now';
    ($err) = run_cmd('', 'disable', 'dave');
    like $err, qr/last\ enabled\ administrator/x, 'last enabled administrator cannot be disabled';
    ($err) = run_cmd('', 'admin', 'dave', 'maybe');
    like $err, qr/Usage:/x, 'on or off';

    run_cmd('', 'admin', 'admin', 'on');
    ($err, $out) = run_cmd('', 'disable', 'dave');
    like $out, qr/Disabled\ "dave"/x, 'disabled';
    ok $app->users->find($dave->{'id'})->{'disabled'}, 'stored';
    ($err, $out) = run_cmd('', 'can', 'dave', 'tree.browse');
    is $out, "no (user disabled)\n", 'disabled users have no rights';
    ($err, $out) = run_cmd('', 'enable', 'dave');
    ok !$app->users->find($dave->{'id'})->{'disabled'}, 'enabled again';

    my $entries = $app->audit_log->list;
    ok((grep { $_->{'action'} eq 'admin.user_disable' } @{$entries}), 'changes are audited');
};

subtest 'sessions end' => sub {
    my $login = sub ($password) {
        my $client = Test::Mojo->new($app);
        $client->post_ok('/api/login' => 'json' => {'username' => 'gina', 'password' => $password})->status_is(200);
        return $client;
    };
    run_cmd("gina-password-12\n", 'add', 'gina', '--password-stdin');
    my $client = $login->('gina-password-12');
    run_cmd("gina-password-34\n", 'passwd', 'gina', '--password-stdin');
    $client->get_ok('/api/me')->status_is(401, 'password changed');

    $client = $login->('gina-password-34');
    run_cmd('', 'disable', 'gina');
    run_cmd('', 'enable',  'gina');
    $client->get_ok('/api/me')->status_is(401, 'disabled, also when enabled again');

    $client = $login->('gina-password-34');
    run_cmd('', 'delete', 'gina');
    $client->get_ok('/api/me')->status_is(401, 'deleted');
    is $app->sqlite->db->query('SELECT count(*) FROM login_sessions')->array->[0], 0, 'nothing left';
};

subtest 'default group' => sub {
    local $app->config->{'permissions'} = {'default_group' => 'Viewer'};
    ($err, $out) = run_cmd("erin-password-12\n", 'add', 'erin', '--password-stdin');
    like $out, qr/Groups:\ Viewer/x, 'configured default group';
    ($err, $out) = run_cmd("fred-password-12\n", 'add', 'fred', '--group', 'DBA', '--password-stdin');
    like $out, qr/Groups:\ DBA$/mx, '--group replaces the default';
};

subtest 'group command' => sub {
    require Gagnastjori::Command::group;
    my $group = sub (@args) {
        my $cmd     = Gagnastjori::Command::group->new('app' => $app);
        my $printed = '';
        open(my $output_fh, '>', \$printed) or croak "Cannot capture output: $!";
        my $old = select $output_fh;           ## no critic (ProhibitOneArgSelect) - the command prints to the selected handle
        my $ok  = eval { $cmd->run(@args); 1 };
        select $old;                           ## no critic (ProhibitOneArgSelect)
        close $output_fh;
        return ($ok ? undef : $@, $printed);
    };

    ($err, $out) = $group->('list');
    like $out, qr/\tViewer\t/x, 'predefined groups';
    ($err, $out) = $group->('add', 'Support', '--description', 'First level');
    like $out, qr/Created\ group\ "Support"/x, 'added';
    ($err) = $group->('add', 'support');
    like $err, qr/already\ exists/x, 'names are case-insensitive';

    ($err, $out) = $group->('grant', 'Support', 'tree.browse', 'monitor.view');
    like $out, qr/Allow\ for\ "Support":\ tree.browse\ monitor.view/x, 'granted';
    ($err) = $group->('grant', 'Support', 'root.shell');
    like $err, qr/Unknown\ permission:\ root.shell/x, 'unknown permission rejected';
    ($err, $out) = $group->('join', 'Support', 'erin');
    like $out, qr/Added\ to\ "Support":\ erin/x, 'member added';

    ($err, $out) = run_cmd('', 'can', 'erin', 'monitor.view');
    is $out, "yes\n", 'right through the new group';

    ($err, $out) = $group->('deny', 'Support', 'monitor.view');
    ($err, $out) = run_cmd('', 'can', 'erin', 'monitor.view');
    is $out, "no\n", 'deny replaces the allow of the same group';
    ($err, $out) = $group->('grant', 'Support', 'tree.browse');
    $group->('deny', 'Viewer', 'tree.browse');
    ($err, $out) = run_cmd('', 'can', 'erin', 'tree.browse');
    is $out, "no\n", 'deny of another group wins';
    $group->('grant', 'Viewer', 'tree.browse');

    ($err, $out) = $group->('show', 'Support');
    like $out, qr/deny\ monitor.view/x, 'rules shown';
    like $out, qr/^\ \ erin$/mx,        'members shown';

    ($err, $out) = $group->('revoke', 'Support', 'monitor.view');
    like $out, qr/Removed\ monitor.view/x, 'revoked';
    ($err, $out) = run_cmd('', 'can', 'erin', 'monitor.view');
    is $out, "yes\n", 'Viewer right counts again';
    ($err, $out) = $group->('leave', 'Support', 'erin');
    ($err, $out) = run_cmd('', 'can', 'erin', 'tree.browse');
    is $out, "yes\n", 'still a Viewer';
    ($err, $out) = $group->('delete', 'Support');
    like $out, qr/Deleted\ group/x, 'deleted';
    ($err) = $group->('show', 'Support');
    like $err, qr/not\ found/x, 'gone';
    ($err) = $group->('frobnicate');
    like $err, qr/Usage:/x, 'usage';

    # Rules per server profile and database
    my $prod = $app->add_server({'name' => 'Prod', 'host' => 'h'}, {'username' => 'u'});
    $group->('add', 'Shop');
    $group->('join', 'Shop', 'erin');
    $app->servers->assign($prod, $app->groups->find_by_name('Shop')->{'id'}, $app->server_credentials->default_of($prod)->{'id'});
    ($err, $out) = $group->('grant', 'Shop', 'data.read', '--server', 'Prod', '--db', 'shop');
    is $out, qq{Allow for "Shop": data.read on server "Prod", database "shop"\n}, 'granted on a database';
    ($err, $out) = $group->('deny', 'Shop', 'tree.browse', '--server', $prod, '--db', 'hr');
    is $err, undef, 'server by id';
    ($err) = $group->('grant', 'Shop', 'terminal.use', '--server', 'Prod', '--db', 'shop');
    like $err, qr/only\ be\ granted\ per\ server.*REVOKE\ CONNECT/x, 'terminal only per server';
    ($err) = $group->('grant', 'Shop', 'app.admin', '--server', 'Prod');
    like $err, qr/only\ be\ granted\ globally/x, 'app.admin only globally';
    ($err) = $group->('grant', 'Shop', 'data.read', '--db', 'shop');
    like $err, qr/--db\ needs\ --server/x, 'database without server';
    ($err) = $group->('grant', 'Shop', 'data.read', '--server', 'Nope');
    like $err, qr/Server\ "Nope"\ not\ found/x, 'unknown server';
    ($err, $out) = $group->('show', 'Shop');
    like $out, qr/allow\ data.read\ on\ server\ "Prod",\ database\ "shop"/x, 'scoped rule shown';

    ($err, $out) = run_cmd('', 'can', 'erin', 'data.read', '--server', 'Prod', '--db', 'shop');
    is $out, "yes\n", 'allowed on the database';
    ($err, $out) = run_cmd('', 'can', 'erin', 'data.read', '--server', 'Prod', '--db', 'stock');
    is $out, "no\n", 'not on another one';
    ($err, $out) = run_cmd('', 'can', 'erin', 'tree.browse', '--server', 'Prod', '--db', 'hr');
    like $out, qr/\Ano\b/x, 'denied on hr';
    $group->('grant', 'Shop', 'data.read', '--server', 'Prod', '--db', 'hr');
    ($err, $out) = run_cmd('', 'can', 'erin', 'data.read', '--server', 'Prod', '--db', 'hr');
    is $out, "no (database hidden: no tree.browse)\n", 'hidden database';
    my $other = $app->add_server({'name' => 'Other', 'host' => 'h'}, {'username' => 'u'});
    ($err, $out) = run_cmd('', 'can', 'erin', 'tree.browse', '--server', 'Other');
    like $out, qr/\Ano\ \(server\ not\ assigned/x, 'unassigned profile';

    ($err, $out) = $group->('revoke', 'Shop', 'data.read');
    like $out, qr/data.read\ was\ not\ set/x, 'revoke without scope keeps the scoped rule';
    ($err, $out) = $group->('revoke', 'Shop', 'data.read', '--server', 'Prod', '--db', 'shop');
    like $out, qr/Removed\ data.read\ on\ server\ "Prod",\ database\ "shop"/x, 'scoped rule revoked';
    ($err, $out) = run_cmd('', 'can', 'erin', 'data.read', '--server', 'Prod', '--db', 'shop');
    is $out, "no\n", 'gone';
    $app->servers->remove($_) for $prod, $other;
};

done_testing;

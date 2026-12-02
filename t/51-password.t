# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Gagnastjori::Service::Password;

my $passwords = Gagnastjori::Service::Password->new('t_cost' => 1, 'm_cost' => '1M');

my $hash = $passwords->hash('correct horse battery');
like $hash, qr/\A\$argon2id\$v=19\$m=1024,t=1,p=1\$/x, 'argon2id PHC string';
isnt $passwords->hash('correct horse battery'), $hash, 'random salt';
ok $passwords->verify($hash,  'correct horse battery'), 'verifies';
ok !$passwords->verify($hash, 'correct horse batterY'), 'wrong password';
ok !$passwords->verify(undef, 'x'),                     'no hash';
ok !$passwords->verify_dummy('x'), 'dummy verify fails';

my $uni = $passwords->hash('pässwörd-秘密-123');
ok $passwords->verify($uni, 'pässwörd-秘密-123'), 'unicode password';

ok !$passwords->needs_rehash($hash), 'current parameters';
ok(Gagnastjori::Service::Password->new->needs_rehash($hash), 'stronger defaults need rehash');

is $passwords->check_policy('short'),        'Password must be at least 12 characters long', 'too short';
is $passwords->check_policy(''),             'Password is required',                         'empty';
is $passwords->check_policy('twelve chars'), undef,                                          'ok';

done_testing;

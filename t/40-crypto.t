# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later

use v5.40;
use utf8;
use feature 'signatures';

use Test::More;
use Test::Mojo;
use Crypt::Misc qw(encode_b64u decode_b64u);
use Gagnastjori::Service::Crypto;

my $KEY    = 'a' x 32;
my $crypto = Gagnastjori::Service::Crypto->new('master_key' => $KEY);

# Raw bytes of a "v1:..." blob (copy first: decode_b64u ignores substr magic)
sub raw_bytes ($blob) { my $payload = substr $blob, 3; return decode_b64u($payload); }

subtest 'roundtrip' => sub {
    for my $plain ('s3cret', '', 'pässwörd ✓ 秘密', "multi\nline\0nul", 'x' x 10_000) {
        my $blob = $crypto->encrypt($plain);
        is $crypto->decrypt($blob), $plain, 'roundtrip (' . length($plain) . ' chars)';
    }
    ok utf8::is_utf8($crypto->decrypt($crypto->encrypt('ä'))), 'returns character string';
};

subtest 'format' => sub {
    my $blob = $crypto->encrypt('s3cret');
    like $blob,   qr/\Av1:[A-Za-z0-9_-]+\z/x, 'v1 prefix + base64url';
    unlike $blob, qr/s3cret/,                 'no plaintext in blob';
    is length(raw_bytes($blob)), 12 + 16 + 6, 'nonce + tag + ciphertext';
};

subtest 'random nonce per encryption' => sub {
    my %seen;
    $seen{$crypto->encrypt('same')}++ for 1 .. 50;
    is scalar keys %seen, 50, 'all ciphertexts differ';
    my %nonces = map { substr(raw_bytes($_), 0, 12) => 1 } keys %seen;
    is scalar keys %nonces, 50, 'all nonces differ';
};

subtest 'undef passes through' => sub {
    is $crypto->encrypt(undef), undef, 'encrypt undef';
    is $crypto->decrypt(undef), undef, 'decrypt undef';
};

subtest 'wrong key fails' => sub {
    my $blob  = $crypto->encrypt('s3cret');
    my $other = Gagnastjori::Service::Crypto->new('master_key' => 'b' x 32);
    ok !(eval { $other->decrypt($blob); 1 } // 0), 'dies';
    like $@,   qr/\ADecryption\ failed:\ authentication\ failed/x, 'dies';
    unlike $@, qr/s3cret|aaaa/x,                                   'no secrets in error';
};

subtest 'associated data' => sub {
    my $blob = $crypto->encrypt('s3cret', 'user:1');
    is $crypto->decrypt($blob, 'user:1'), 's3cret', 'matching context';
    ok !(eval { $crypto->decrypt($blob, 'user:2'); 1 } // 0), 'dies';
    like $@, qr/authentication failed/, 'other context fails';
    ok !(eval { $crypto->decrypt($blob); 1 } // 0), 'dies';
    like $@, qr/authentication failed/, 'missing context fails';
};

subtest 'tampering fails' => sub {
    my $raw = raw_bytes($crypto->encrypt('s3cret'));
    for my $pos (0, 12, 28, length($raw) - 1) { # nonce, tag, ciphertext start, end
        my $bad = $raw;
        substr $bad, $pos, 1, chr(ord(substr $bad, $pos, 1) ^ 0x01);
        ok !(eval { $crypto->decrypt('v1:' . encode_b64u($bad)); 1 } // 0), 'dies';
        like $@, qr/authentication failed/, "bit flip at byte $pos detected";
    }
    ok !(eval { $crypto->decrypt('v1:' . encode_b64u(substr($raw, 0, -1) . '')); 1 } // 0), 'dies';
    like $@, qr/authentication failed/, 'truncated ciphertext detected';
};

subtest 'malformed input' => sub {
    ok !(eval { $crypto->decrypt('plaintext-password'); 1 } // 0), 'dies';
    like $@, qr/unsupported format/, 'no prefix';
    ok !(eval { $crypto->decrypt('v2:' . encode_b64u('x' x 40)); 1 } // 0), 'dies';
    like $@, qr/unsupported format/, 'unknown version';
    ok !(eval { $crypto->decrypt('v1:' . encode_b64u('short')); 1 } // 0), 'dies';
    like $@, qr/malformed ciphertext/, 'too short';
    ok !(eval { $crypto->decrypt('v1:!!!'); 1 } // 0), 'dies';
    like $@, qr/Decryption failed/, 'invalid base64';
};

subtest 'master key required' => sub {
    ok !(eval { Gagnastjori::Service::Crypto->new->encrypt('x'); 1 } // 0), 'dies';
    like $@, qr/master_key is required/, 'dies without key';
};

subtest 'app helper' => sub {
    local $ENV{'GAGNASTJORI_MASTER_KEY'} = $KEY;
    my $app  = Test::Mojo->new('Gagnastjori', {'app_db' => ':temp:'})->app;
    my $blob = $app->crypto->encrypt('s3cret', 'user:7');
    is $crypto->decrypt($blob, 'user:7'), 's3cret', 'helper uses master key from environment';

    my $id         = $app->servers->add({'name' => 'p', 'host' => 'h'});
    my $credential = $app->server_credentials->add($id, {'name' => 'default', 'username' => 'u'});
    $app->server_credentials->set_password($credential, $blob);
    my $row = $app->server_credentials->find_with_secret($id, $credential);
    is $app->crypto->decrypt($row->{'encrypted_password'}, 'user:7'), 's3cret', 'stored ciphertext decrypts';
};

done_testing;

package Gagnastjori::Service::Crypto;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;
use Carp                 qw(croak);
use Crypt::AuthEnc::GCM  qw(gcm_encrypt_authenticate gcm_decrypt_verify);
use Crypt::KeyDerivation qw(hkdf);
use Crypt::Misc          qw(encode_b64u decode_b64u);
use Crypt::PRNG          qw(random_bytes);
use Encode               qw(encode decode);

my $VERSION_PREFIX = 'v1';
my $NONCE_LENGTH   = 12;                          # 96 bit, recommended for GCM
my $TAG_LENGTH     = 16;                          # 128 bit
my $KEY_LENGTH     = 32;                          # AES-256
my $HKDF_SALT      = 'gagnastjori';
my $HKDF_INFO      = 'gagnastjori/credentials/v1';

# Raw master key (GAGNASTJORI_MASTER_KEY). Never log or render it.
has 'master_key' => sub { croak 'master_key is required'; };

# AES-256 key derived from the master key via HKDF-SHA256, so the raw
# environment value is never used directly as cipher key.
has '_key' => sub ($self) {
    my $master = $self->master_key;
    croak 'master_key is required' unless defined $master && length $master;
    return hkdf(encode('UTF-8', $master), $HKDF_SALT, 'SHA256', $KEY_LENGTH, $HKDF_INFO);
};

# Encrypt a (character) string. $aad binds the ciphertext to a context, e.g.
# the owning user, so it cannot be moved to another record unnoticed.
# Returns "v1:" . base64url(nonce || tag || ciphertext); undef stays undef.
sub encrypt ($self, $plaintext, $aad = '') {
    return unless defined $plaintext;

    my $nonce = random_bytes($NONCE_LENGTH);
    my ($ciphertext, $tag) = gcm_encrypt_authenticate('AES', $self->_key, $nonce, encode('UTF-8', $aad), encode('UTF-8', $plaintext));

    return "$VERSION_PREFIX:" . encode_b64u($nonce . $tag . $ciphertext);
}

# Decrypt a value produced by encrypt with the same $aad. Dies with
# "Decryption failed" on wrong key, wrong context, tampering or bad format.
sub decrypt ($self, $blob, $aad = '') {
    return unless defined $blob;

    my ($version, $payload) = split m/:/x, $blob, 2;
    croak "Decryption failed: unsupported format\n"
        unless defined $payload && $version eq $VERSION_PREFIX;

    my $raw = decode_b64u($payload);
    croak "Decryption failed: malformed ciphertext\n"
        if !defined $raw || length $raw < $NONCE_LENGTH + $TAG_LENGTH;

    my $nonce      = substr $raw, 0, $NONCE_LENGTH;
    my $tag        = substr $raw, $NONCE_LENGTH, $TAG_LENGTH;
    my $ciphertext = substr $raw, $NONCE_LENGTH + $TAG_LENGTH;

    my $plaintext = gcm_decrypt_verify('AES', $self->_key, $nonce, encode('UTF-8', $aad), $ciphertext, $tag);
    croak "Decryption failed: authentication failed\n" unless defined $plaintext;

    return decode('UTF-8', $plaintext);
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Crypto - AES-256-GCM encryption for stored credentials

=head1 SYNOPSIS

  my $crypto = Gagnastjori::Service::Crypto->new(master_key => $ENV{GAGNASTJORI_MASTER_KEY});

  my $blob     = $crypto->encrypt('s3cret', "user:$user_id");
  my $password = $crypto->decrypt($blob, "user:$user_id");

In the application use the C<crypto> helper: C<< $c->crypto->encrypt(...) >>.

=head1 DESCRIPTION

=over

=item * Cipher: AES-256-GCM (L<CryptX>) with a random 96-bit nonce per call
and a 128-bit authentication tag.

=item * Key: derived from the master key with HKDF-SHA256 (fixed salt and
context info), never the raw environment value.

=item * Format: C<v1:> followed by base64url(nonce || tag || ciphertext). The
version prefix allows future key or algorithm rotation.

=item * Associated data: an optional context string (e.g. C<user:42>) that
must match on decryption, preventing ciphertexts from being copied between
records.

=back

Decryption failures (wrong key, wrong context, manipulated or malformed data)
die with a message starting with C<Decryption failed>. Error messages never
contain key material or plaintext.

=cut

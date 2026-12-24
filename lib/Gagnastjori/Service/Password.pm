package Gagnastjori::Service::Password;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;
use Crypt::Argon2 qw(argon2id_pass argon2_verify argon2_needs_rehash);
use Crypt::PRNG   qw(random_bytes);
use Encode        qw(encode);
use Mojo::IOLoop;
use Mojo::Promise;

# Argon2id parameters (OWASP recommendation: m >= 19 MiB, t >= 2, p = 1).
has 't_cost'      => 3;
has 'm_cost'      => '64M';
has 'parallelism' => 1;
has 'tag_length'  => 32;
has 'salt_length' => 16;
has 'min_length'  => 12;

# Checks at the same time (each needs m_cost of memory) and those waiting
has 'max_parallel' => 2;
has 'max_waiting'  => 50;

has '_running' => 0;
has '_waiting' => sub { []; };

# Hash of a random password, used to spend the same time on unknown
# usernames as on known ones (prevents user enumeration via timing).
has '_dummy_hash' => sub ($self) { $self->hash(random_bytes(16)); };

# Returns an encoded Argon2id PHC string ($argon2id$v=19$m=...,t=...,p=...$salt$tag)
sub hash ($self, $password) {
    return argon2id_pass(
        _bytes($password), random_bytes($self->salt_length),
        $self->t_cost,     $self->m_cost, $self->parallelism, $self->tag_length,
    );
}

sub verify ($self, $encoded, $password) {
    return !!argon2_verify($encoded // $self->_dummy_hash, _bytes($password // ''));
}

# Perform a verification that always fails, taking the same time as verify().
sub verify_dummy ($self, $password) {
    argon2_verify($self->_dummy_hash, _bytes($password // ''));
    return 0;
}

# Checks a password in a subprocess, so that the only worker goes on meanwhile.
# Promise of (true if correct, new hash if $encoded has outdated parameters);
# rejected if too many are waiting. $encoded undef (unknown user): never correct.
sub check_p ($self, $encoded, $password) {
    if ($self->_running >= $self->max_parallel) {
        return Mojo::Promise->reject('Too many password checks at the same time') if @{$self->_waiting} >= $self->max_waiting;
        push @{$self->_waiting}, my $turn = Mojo::Promise->new;
        return $turn->then(sub { return $self->_check_p($encoded, $password); });
    }
    $self->_running($self->_running + 1);
    return $self->_check_p($encoded, $password);
}

sub _check_p ($self, $encoded, $password) {
    my $hash = $encoded // $self->_dummy_hash; # created here, not in every subprocess
    return Mojo::IOLoop->subprocess->run_p(sub (@ignored) {
        my $is_correct = $self->verify($hash, $password) && defined $encoded;
        return ($is_correct ? 1 : 0, $is_correct && $self->needs_rehash($hash) ? $self->hash($password) : undef);
    })->finally(sub {

        # The next one takes over the place
        my $next = shift @{$self->_waiting};
        $next ? $next->resolve : $self->_running($self->_running - 1);
    });
}

# True if $encoded was created with weaker or different parameters.
sub needs_rehash ($self, $encoded) {
    return !!argon2_needs_rehash(
        $encoded,          'argon2id', $self->t_cost, $self->m_cost, $self->parallelism,
        $self->tag_length, $self->salt_length,
    );
}

# Returns an error message, or undef if the password is acceptable.
sub check_policy ($self, $password) {
    return 'Password is required' unless defined $password && length $password;
    return 'Password must be at least ' . $self->min_length . ' characters long'
        if length $password < $self->min_length;
    return;
}

sub _bytes ($str) { return utf8::is_utf8($str) ? encode('UTF-8', $str) : $str; }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Password - Argon2id password hashing for app users

=head1 SYNOPSIS

  my $pw   = Gagnastjori::Service::Password->new;
  my $hash = $pw->hash('correct horse battery');
  say 'ok' if $pw->verify($hash, 'correct horse battery');

=cut

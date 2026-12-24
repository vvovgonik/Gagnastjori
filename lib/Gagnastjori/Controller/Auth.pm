package Gagnastjori::Controller::Auth;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Crypt::Misc qw(encode_b64u);
use Crypt::PRNG qw(random_bytes);
use Mojo::Util  qw(secure_compare);
use Gagnastjori::Service::Authz;

# Warned once per process that the client address is the proxy's
my $proxy_warned = 0;

# Cookie of a browser that has logged in, with the id of the user, only sent to
# the login: attacks on the account from elsewhere do not lock it out
my $KNOWN_COOKIE  = 'gagnastjori_known';
my $KNOWN_SECONDS = 90 * 24 * 3600;

my %SAFE_METHODS = map { $_ => 1 } qw(GET HEAD OPTIONS);

# POST /api/login  { "username": "...", "password": "..." }
sub login ($self) {

    # JSON only: blocks cross-site form posts (login CSRF) without a token
    return $self->reply->json_error(415, 'Content-Type must be application/json')
        unless ($self->req->headers->content_type // '') =~ m{\Aapplication/json\b}ix;

    my $json     = $self->req->json;
    my $username = ref $json eq 'HASH' ? $json->{'username'} : undef;
    my $password = ref $json eq 'HASH' ? $json->{'password'} : undef;

    return $self->reply->json_error(400, 'Username and password are required')
        unless _is_nonempty_string($username) && _is_nonempty_string($password);

    # Brute-force protection (Model::LoginFailures): per user name and
    # client address, per client address, and per user name
    my $address  = $self->_client_address;
    my $failures = $self->login_failures;
    my $user     = $self->users->find_by_username($username);
    my $is_known = $user && ($self->signed_cookie($KNOWN_COOKIE) // q{}) eq $user->{'id'};
    if (my $retry_after = $failures->retry_after($username, $address, time, $is_known)) {
        $self->res->headers->header('Retry-After' => $retry_after);
        return $self->reply->json_error(429, 'Too many failed login attempts', 'detail' => 'Try again later');
    }

    # Counted before the check, as others can arrive while it runs
    my $attempt = $failures->add($username, $address);
    $self->render_later;
    return $self->passwords->check_p($user ? $user->{'password_hash'} : undef, $password)->then(
        sub ($is_correct, $new_hash) {
            if (!$is_correct) {
                $self->app->log->info('Failed login for "' . _printable($username) . qq{" from $address});
                return $self->reply->json_error(401, 'Invalid username or password');
            }
            $failures->forget($username, $address);
            return $self->_start_session($user, $new_hash);
        },
        sub ($err) {
            $failures->remove($attempt);
            $self->app->log->warn("Password not checked: $err");
            $self->res->headers->header('Retry-After' => 5);
            return $self->reply->json_error(503, 'Too many logins at the moment', 'detail' => 'Try again later');
        },
    );
}

# The password was correct; $new_hash: replaces one with outdated parameters
sub _start_session ($self, $user, $new_hash) {
    if ($user->{'disabled'}) {
        $self->app->log->info(qq{Login of disabled user "$user->{'username'}" rejected});
        return $self->reply->json_error(403, 'Account disabled', 'detail' => 'Ask an administrator to enable it');
    }

    # Fresh session: new id and CSRF token on every login
    my $session_id = encode_b64u(random_bytes(32));
    return $self->reply->json_error(401, 'Invalid username or password') # changed since it was checked
        unless $self->login_sessions->start($session_id, $user);
    $self->users->set_password_hash($user->{'id'}, $new_hash) if defined $new_hash;
    $self->signed_cookie(
        $KNOWN_COOKIE => $user->{'id'}, {
            'path'     => $self->url_for('login')->path->to_string,
            'max_age'  => $KNOWN_SECONDS,
            'httponly' => 1,
            'samesite' => 'Strict',
            'secure'   => $self->app->sessions->secure_for($self),
        },
    );

    my $session = $self->session;
    %{$session} = ();
    $session->{'user_id'}    = $user->{'id'};
    $session->{'session_id'} = $session_id;
    $session->{'csrf_token'} = encode_b64u(random_bytes(32));
    $session->{'login_at'}   = time;

    $self->app->log->info("User \"$user->{'username'}\" logged in");
    return $self->render('json' => $self->_me_json($user));
}

# POST /api/logout
sub logout ($self) {
    my $session_id = $self->session('session_id');
    $self->login_sessions->end($session_id);
    $self->app->plugins->emit_hook('after_logout' => $self, $session_id);
    $self->session('expires' => 1);
    return $self->rendered(204);
}

# GET /api/me
sub current ($self) {
    return $self->render('json' => $self->_me_json($self->current_user));
}

# under: requires an enabled user with an open login session (the cookie alone
# is not enough, see Model::LoginSessions), for state-changing requests a
# matching X-CSRF-Token header, and the permission the matched route names
# in its "perm" default (routes without one are denied).
sub require_login ($self) {
    my $user_id    = $self->session('user_id');
    my $session_id = $self->session('session_id');
    my $user       = defined $user_id ? $self->users->find($user_id) : undef;
    my $is_open    = $user && !$user->{'disabled'} && $self->login_sessions->is_open($session_id, $user_id);

    unless ($is_open) {

        # Ended elsewhere (logout, new password, user disabled or deleted, also
        # by another process): release what this one still holds
        $self->app->plugins->emit_hook('after_logout' => $self, $session_id) if defined $session_id;
        $self->session('expires' => 1)                                       if defined $user_id;
        $self->reply->json_error(401, 'Authentication required');
        return;
    }

    unless ($SAFE_METHODS{$self->req->method}) {
        my $token = $self->req->headers->header('X-CSRF-Token') // '';
        unless (secure_compare($token, $self->session('csrf_token') // '') && length $token) {
            $self->reply->json_error(403, 'Invalid or missing CSRF token', 'detail' => 'Send the X-CSRF-Token header');
            return;
        }
    }

    $self->stash('current_user' => $user);
    return $self->_check_route_permission;
}

sub _check_route_permission ($self) {
    my $perm = ($self->match->stack->[-1] // {})->{'perm'};
    unless (defined $perm) {
        $self->app->log->error('Route without permission: ' . $self->req->method . q{ } . $self->req->url->path);
        $self->reply->json_error(403, 'Permission denied', 'detail' => 'This route declares no permission');
        return;
    }
    return 1 if $perm eq $Gagnastjori::Service::Authz::AUTHENTICATED;

    # Objects the user may not see do not exist for the user (404, not 403).
    # This depends on the rules only, never on the server. Capabilities of
    # the whole server (psql terminal, monitor) or global ones only use the
    # database to connect: psql reaches every database with \c anyway;
    # those of a database (query tool) do not look into schemas.
    my $scope  = $self->authz->narrowest_scope($perm);
    my %target = %{$self->permission_target};
    delete $target{'kind'};
    delete @target{qw(schema object)} if $scope eq 'database';
    return if $scope ne 'global' && $scope ne 'server' && defined $target{'dbname'} && !$self->require_visible(\%target);

    # Roles are objects of the whole server: their own capability
    my $kind = $self->match->stack->[-1]{'kind'} // q{};
    $perm = 'role.manage' if $kind eq 'role' && $perm =~ m/\Addl\./x;

    # Object capabilities: the controllers check the objects of the body
    # (DDL targets, tables to maintain) themselves
    return $self->require_permission($perm, {}, 'within' => $scope eq 'object') ? 1 : undef;
}

# PUT /api/me/locale  { "locale": "de" }  (null: follow the browser)
sub set_locale ($self) {
    my $json = $self->req->json;
    return $self->reply->json_error(400, 'JSON object with "locale" expected')
        if ref $json ne 'HASH' || !exists $json->{'locale'};
    my $locale = $json->{'locale'};
    return $self->reply->json_error(422, 'Unsupported language', 'detail' => 'Supported: ' . join(', ', $self->i18n->codes))
        if defined $locale && !$self->i18n->is_supported($locale);

    my $user = $self->current_user;
    $self->users->set_locale($user->{'id'}, $locale);
    delete $self->stash->{'gagnastjori.language'};
    $self->stash('current_user' => $self->users->find($user->{'id'}));
    return $self->render('json' => $self->_me_json($self->current_user));
}

# PUT /api/me/theme  { "theme": "light" | "dark" | null }  (null: follow the system)
sub set_theme ($self) {
    my $json = $self->req->json;
    return $self->reply->json_error(400, 'JSON object with "theme" expected')
        if ref $json ne 'HASH' || !exists $json->{'theme'};
    my $theme = $json->{'theme'};
    return $self->reply->json_error(
        422, 'Invalid input', 'detail' => 'theme: must be light, dark or null',
        'fields' => {'theme' => 'must be light, dark or null'},
    ) if defined $theme && (ref $theme || $theme !~ m/\A(?:light|dark)\z/x);

    my $user = $self->current_user;
    $self->users->set_theme($user->{'id'}, $theme);
    $self->stash('current_user' => $self->users->find($user->{'id'}));
    return $self->render('json' => $self->_me_json($self->current_user));
}

# language: the effective UI language; locale: the stored preference (or null);
# theme: "light", "dark" or null (system); permissions: capabilities the user
# has somewhere (all for administrators), capped by the configuration;
# ai, server_log, terminal: whether these features can be used at all
sub _me_json ($self, $user) {
    $self->stash('current_user' => $user);
    my %available = map { $_ => 1 } @{$self->available_permissions};
    return {
        'is_admin'    => $user->{'is_admin'} ? \1 : \0,
        'permissions' => [grep { $available{$_} } Gagnastjori::Service::Authz->capabilities],
        'id'          => $user->{'id'},
        'username'    => $user->{'username'},
        'version'     => $self->app->VERSION,
        'csrf_token'  => $self->session('csrf_token'),
        'locale'      => $user->{'locale'},
        'theme'       => $user->{'theme'},
        'language'    => $self->language,
        'languages'   => $self->i18n->languages,
        'ai'          => $available{'ai.use'}         ? \1 : \0,
        'server_log'  => $available{'serverlog.view'} ? \1 : \0,
        'terminal'    => $available{'terminal.use'}   ? \1 : \0,
    };
}

sub _is_nonempty_string ($value) {
    return defined $value && !ref $value && length $value && length $value <= 1024;
}

sub _printable ($str) {
    return substr($str =~ s/[^[:print:]]/?/gxr, 0, 64);
}

# Address of the client. Behind a reverse proxy without proxy support every
# request seems to come from the proxy, and failed logins of one user would
# lock that user out for everyone: say so once.
sub _client_address ($self) {
    my $req = $self->req;
    if (!$proxy_warned && !$req->reverse_proxy && defined $req->headers->header('X-Forwarded-For')) {
        $proxy_warned = 1;
        $self->app->log->warn('Request with X-Forwarded-For, but reverse proxy support is off: all clients share the ' .
                'address ' .
                $self->tx->remote_address .
                ' for the login throttle. Set hypnotoad proxy: 1 or MOJO_REVERSE_PROXY=1.');
    }
    return $self->tx->remote_address // q{};
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::Auth - Login, logout and API authentication

=head1 DESCRIPTION

Sessions are encrypted, signed cookies (C<SameSite=Strict>, C<HttpOnly>)
holding C<user_id>, a random C<session_id> (key for per-session database
connections) and a C<csrf_token>. A cookie is valid only as long as its session
is listed in L<Gagnastjori::Model::LoginSessions>.

State-changing API requests (anything but GET/HEAD/OPTIONS) must send
C<X-CSRF-Token> with the token returned by C</api/login> and C</api/me>.

On logout the hook C<after_logout> is emitted with the controller and the
session id, so per-session resources (database pools) can be released:

  $app->hook(after_logout => sub ($c, $session_id) { ... });

=cut

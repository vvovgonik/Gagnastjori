package Gagnastjori;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious';
use Crypt::Mac::HMAC qw(hmac_b64u);
use Crypt::Misc      qw(encode_b64u);
use Crypt::PRNG      qw(random_bytes);
use Mojo::File       qw(path);
use Mojo::SQLite;

use Gagnastjori::Model::AiSettings;
use Gagnastjori::Model::AuditLog;
use Gagnastjori::Model::ErdLayouts;
use Gagnastjori::Model::Groups;
use Gagnastjori::Model::LoginFailures;
use Gagnastjori::Model::LoginSessions;
use Gagnastjori::Model::QueryHistory;
use Gagnastjori::Model::ServerCredentials;
use Gagnastjori::Model::Servers;
use Gagnastjori::Model::Users;
use Gagnastjori::Service::AI;
use Gagnastjori::Service::Authz;
use Gagnastjori::Service::ConnMgr;
use Gagnastjori::Service::Crypto;
use Gagnastjori::Service::I18N;
use Gagnastjori::Service::Inspector;
use Gagnastjori::Service::Password;
use Gagnastjori::Service::Terminal;
use Gagnastjori::Sessions;

our $VERSION = '1.0.0';

my $MIN_MASTER_KEY_LENGTH = 32;

# Raw master key from the environment, used by Service::Crypto to derive
# encryption keys. Never log or render this value.
has 'master_key';

my %CONFIG_DEFAULTS = (
    'app_db'             => 'data/gagnastjori.db',
    'row_limit'          => 1000,
    'session_expiration' => 8 * 3600,
    'secure_cookies'     => 'auto',
    'hsts'               => 1,
    'argon2'             => {},
    'connections'        => {},
    'query'              => {},
    'ai'                 => {},
    'server_log'         => {},
    'terminal'           => {},
    'permissions'        => {},
);

sub startup ($self) {
    my $config = $self->plugin('NotYAMLConfig' => {'default' => {%CONFIG_DEFAULTS}});

    # Test::Mojo config overrides bypass the plugin defaults
    $config->{$_} //= $CONFIG_DEFAULTS{$_} for keys %CONFIG_DEFAULTS;

    $self->master_key($self->_load_master_key);
    $self->secrets($self->_session_secrets($config));

    $self->_setup_sessions($config);

    my $crypto = Gagnastjori::Service::Crypto->new('master_key' => $self->master_key);
    $self->helper('crypto' => sub ($c) { return $crypto; });

    my $passwords = Gagnastjori::Service::Password->new(%{$config->{'argon2'}});
    $self->helper('passwords' => sub ($c) { return $passwords; });

    $self->helper('current_user' => sub ($c) { return $c->stash('current_user'); });
    $self->helper('session_id'   => sub ($c) { return $c->stash('current_user') && $c->session('session_id'); });

    push @{$self->commands->namespaces}, 'Gagnastjori::Command';

    $self->plugin('Gagnastjori::Plugin::Errors');
    $self->_setup_app_db($config->{'app_db'});
    $self->_setup_connmgr($config->{'connections'});
    $self->_setup_terminals($config->{'terminal'});

    my $inspector = Gagnastjori::Service::Inspector->new;
    $self->helper('inspector' => sub ($c) { return $inspector; });

    # AI assistant; "ai": {"enabled": false} switches it off completely
    my $assistant = Gagnastjori::Service::AI->new('options' => $config->{'ai'}, 'log' => $self->log);
    $self->helper('ai'                 => sub ($c) { return $assistant; });
    $self->helper('ai_enabled'         => sub ($c) { return $config->{'ai'}{'enabled'}                   // 1; });
    $self->helper('server_log_enabled' => sub ($c) { return ($config->{'server_log'} // {})->{'enabled'} // 1; });

    $self->_setup_i18n;

    # Per-response nonce for <style> elements created by CodeMirror; exposed to
    # the frontend via <meta name="csp-nonce">.
    $self->helper('csp_nonce' => sub ($c) { return $c->stash->{'gagnastjori.csp_nonce'} //= encode_b64u(random_bytes(18)); });
    $self->hook('after_dispatch' => \&_security_headers);

    $self->_routes;
    $self->_warn_psgi if defined $ENV{'PLACK_ENV'};
    return;
}

# Under PSGI (plackup, Starman, ...) the server takes the response as soon as
# a route returns. Routes answering asynchronously via render_later and
# Mojo::Pg promises are then sent as an empty 404, so say so loudly.
sub _warn_psgi ($self) {
    $self->log->warn(
        'Running as PSGI app (PLACK_ENV is set): non-blocking routes (connection test, object tree, ' .
            'query tool, table data, monitoring) will answer 404 without a body. ' .
            q{Use Mojolicious' own servers instead: morbo, prefork or hypnotoad.},
    );
    return;
}

# Strict CSP: scripts only from our own origin, no inline code. Styles from
# our origin plus <style> elements carrying the per-response nonce
# (CodeMirror injects its theme that way; see EditorView.cspNonce).
my $CSP = join '; ',
    q{default-src 'self'},
    q{script-src 'self'},
    q{style-src 'self' 'nonce-%s'},
    q{img-src 'self' data:},
    q{font-src 'self'},
    q{connect-src 'self'},
    q{object-src 'none'},
    q{base-uri 'none'},
    q{form-action 'self'},
    q{frame-ancestors 'none'};

my $HSTS_MAX_AGE = 365 * 24 * 3600;

sub _security_headers ($c) {
    my $headers = $c->res->headers;
    $headers->header('Content-Security-Policy' => sprintf $CSP, $c->csp_nonce);
    $headers->header('X-Content-Type-Options'  => 'nosniff');
    $headers->header('Referrer-Policy'         => 'no-referrer');
    $headers->header('X-Frame-Options'         => 'DENY');

    # API answers are never stored; the page and its modules are revalidated
    # (ETag/Last-Modified, 304) so an update never mixes old and new modules
    $headers->cache_control($c->req->url->path->to_route =~ m{\A/api(?:/|\z)}x ? 'no-store' : 'no-cache');

    # Browsers that came over HTTPS once stay on it (hsts: 0 switches it off)
    $headers->header('Strict-Transport-Security' => "max-age=$HSTS_MAX_AGE") if $c->req->is_secure && $c->config->{'hsts'};
    return;
}

sub _load_master_key ($self) {
    my $key = $ENV{'GAGNASTJORI_MASTER_KEY'} // '';
    if (length $key < $MIN_MASTER_KEY_LENGTH) {
        die 'GAGNASTJORI_MASTER_KEY must be set to a random value of at least ' .
            $MIN_MASTER_KEY_LENGTH . " characters (e.g. `openssl rand -base64 48`)\n";
    }
    return $key;
}

# Session secrets come from GAGNASTJORI_SECRETS (comma separated, newest
# first) or the config file; otherwise they are derived from the master key so
# that no default secret is ever used.
sub _session_secrets ($self, $config) {
    if (my $env = $ENV{'GAGNASTJORI_SECRETS'}) {
        return [grep { length } split m/\s*,\s*/x, $env];
    }
    if (ref $config->{'secrets'} eq 'ARRAY' && @{$config->{'secrets'}}) {
        return $config->{'secrets'};
    }
    return [hmac_b64u('SHA256', $self->master_key, 'gagnastjori-session-secret')];
}

# Local application database: profiles, users, history. Migrations run on
# startup so a fresh installation creates the schema automatically.
# app_db may be a file path (relative to the application home) or ":temp:"
# for a throwaway database (tests).
sub _setup_app_db ($self, $app_db) {
    my $sqlite = Mojo::SQLite->new;
    $sqlite->on('connection' => sub ($sql, $dbh) { $dbh->do('PRAGMA foreign_keys = ON'); return; });

    if ($app_db eq ':temp:') {
        $sqlite->from_filename(':temp:');
    } else {
        my $file = path($app_db);
        $file = $self->home->child($app_db) unless $file->is_abs;
        $file->dirname->make_path({'mode' => oct 700});
        my $is_new = !-e $file;
        $sqlite->from_filename($file->to_string);
        $sqlite->db->ping;
        chmod oct 600, $file->to_string if $is_new; # holds encrypted credentials
    }

    $sqlite->migrations->name('gagnastjori')->from_file($self->home->child('migrations', 'gagnastjori.sql'))->migrate;

    my $users       = Gagnastjori::Model::Users->new('sqlite' => $sqlite);
    my $servers     = Gagnastjori::Model::Servers->new('sqlite' => $sqlite);
    my $credentials = Gagnastjori::Model::ServerCredentials->new('sqlite' => $sqlite);
    my $history     = Gagnastjori::Model::QueryHistory->new('sqlite' => $sqlite);
    my $layouts     = Gagnastjori::Model::ErdLayouts->new('sqlite' => $sqlite);
    my $ai_settings = Gagnastjori::Model::AiSettings->new('sqlite' => $sqlite);
    my $groups      = Gagnastjori::Model::Groups->new('sqlite' => $sqlite);
    my $audit_log   = Gagnastjori::Model::AuditLog->new('sqlite' => $sqlite);
    my $failures    = Gagnastjori::Model::LoginFailures->new('sqlite' => $sqlite);
    my $sessions    = Gagnastjori::Model::LoginSessions->new('sqlite' => $sqlite, 'expiration' => $self->config->{'session_expiration'});
    my $authz       = Gagnastjori::Service::Authz->new('groups' => $groups);

    $self->helper('sqlite'             => sub ($c) { return $sqlite; });
    $self->helper('users'              => sub ($c) { return $users; });
    $self->helper('servers'            => sub ($c) { return $servers; });
    $self->helper('server_credentials' => sub ($c) { return $credentials; });
    $self->helper('query_history'      => sub ($c) { return $history; });
    $self->helper('erd_layouts'        => sub ($c) { return $layouts; });
    $self->helper('ai_settings'        => sub ($c) { return $ai_settings; });
    $self->helper('groups'             => sub ($c) { return $groups; });
    $self->helper('audit_log'          => sub ($c) { return $audit_log; });
    $self->helper('login_failures'     => sub ($c) { return $failures; });
    $self->helper('login_sessions'     => sub ($c) { return $sessions; });
    $self->helper('authz'              => sub ($c) { return $authz; });
    $self->_setup_permission_helpers;
    $self->_setup_server_helpers;
    $self->_reencrypt_legacy_credentials;
    return;
}

# Server profiles with their credentials:
#   $c->add_server({name, host, ...}, {username, password?}) → id; the login
#     becomes the default credential "default"
#   $c->set_credential_password($credential_id, $password) encrypts it
#     (undef or '' removes it)
sub _setup_server_helpers ($self) {
    $self->helper(
        'set_credential_password' => sub ($c, $credential_id, $password) {
            my $context = Gagnastjori::Model::ServerCredentials->key_context($credential_id);
            return $c->server_credentials->set_password(
                $credential_id, defined $password && length $password ? $c->crypto->encrypt($password, $context) : undef,
            );
        },
    );
    $self->helper(
        'add_server' => sub ($c, $fields, $login) {
            my $id = $c->servers->add($fields);
            my $credential =
                $c->server_credentials->add($id, {'name' => $login->{'name'} // 'default', 'username' => $login->{'username'}});
            $c->set_credential_password($credential, $login->{'password'});
            return $id;
        },
    );
    return;
}

# Migration 10 turned the logins of the former personal profiles into
# credentials; their passwords are still encrypted for the former owner and
# get the credential's key context now. A password that cannot be decrypted
# (master key changed) is removed and has to be entered again.
sub _reencrypt_legacy_credentials ($self) {
    my $credentials = $self->server_credentials;
    for my $legacy (@{$credentials->legacy}) {
        my $password = eval { $self->crypto->decrypt($legacy->{'encrypted_password'}, "user:$legacy->{'legacy_user_id'}") };
        if (!defined $password) {
            $self->log->warn("Password of server credential $legacy->{'id'} cannot be decrypted and was removed");
            $credentials->set_password($legacy->{'id'}, undef);
            next;
        }
        my $context = Gagnastjori::Model::ServerCredentials->key_context($legacy->{'id'});
        $credentials->set_password($legacy->{'id'}, $self->crypto->encrypt($password, $context));
    }
    return;
}

# Permissions of the logged-in user (Gagnastjori::Service::Authz). The
# rules are read once per request.
#   $c->permitted('maintenance.run')                 target from the route
#   $c->permitted('ddl.drop', {schema => 'x', ...})  merged into it
#   $c->require_permission(...) renders 403 and returns false when denied
sub _setup_permission_helpers ($self) {
    $self->helper(
        'permission_rules' => sub ($c) {
            return $c->stash->{'gagnastjori.permission_rules'} //= $c->authz->rules($c->current_user);
        },
    );
    $self->helper(
        'permission_target' => sub ($c, $extra = {}) {

            # Placeholders of the matched route only: query or body
            # parameters of the same name must not change the target
            my $captures = $c->match->stack->[-1] // {};
            my %target   = (
                'server_id' => $captures->{'conn_id'},
                'dbname'    => $captures->{'dbname'},
                'schema'    => $captures->{'schema'},
                'object'    => $captures->{'table'},
                'kind'      => $captures->{'kind'},
                %{$extra},
            );
            return {map { $_ => $target{$_} } grep { defined $target{$_} } keys %target};
        },
    );

    #   within => 1: also allowed if allowed for something inside the target
    #   (routes whose objects the controller checks itself)
    #   throughout => 1: only if nothing inside the target is denied
    $self->helper(
        'permitted' => sub ($c, $capability, $extra = {}, %options) {
            my $target = $c->permission_target($extra);

            # Routes outside a server profile (e.g. the AI settings) are
            # usable if the capability is allowed anywhere
            return scalar grep { $_ eq $capability } @{$c->authz->available($c->current_user, $c->permission_rules)}
                if !defined $target->{'server_id'} && $c->authz->narrowest_scope($capability) ne 'global';
            my $check = $options{'within'} ? 'allowed_within' : $options{'throughout'} ? 'allowed_throughout' : 'allowed';
            return $c->authz->$check($c->current_user, $c->permission_rules, $capability, $target);
        },
    );

    # Whether the target (route target with $extra, e.g. {dbname => 'x'} or
    # {object => 'orders'}) is visible: tree.browse on it or inside it
    $self->helper(
        'visible' => sub ($c, $extra = {}) {
            return !$c->authz->hidden($c->current_user, $c->permission_rules, $c->permission_target($extra));
        },
    );

    # The same as a function for names from the catalog (lists, dependencies):
    # {schema}, {schema, object} or {dbname} => whether it is visible. What has
    # no known place (a part is undef, e.g. a cast) only administrators see.
    $self->helper(
        'visible_places' => sub ($c) {
            my %visible;
            return sub ($place) {
                return $c->current_user->{'is_admin'} if grep { !defined } values %{$place};
                my $key = join "\0", map { ($_, $place->{$_}) } sort keys %{$place};
                return $visible{$key} //= $c->visible($place) ? 1 : 0;
            };
        },
    );

    # Renders 404 for a target the user may not see (it does not exist for
    # the user) and returns false; $target is complete (permission_target)
    $self->helper(
        'require_visible' => sub ($c, $target) {
            my $error = $c->authz->hidden($c->current_user, $c->permission_rules, $target) // return 1;
            my $name  = join q{.}, grep { defined } @{$target}{qw(dbname schema object)};
            $c->reply->json_error(404, $error, 'detail' => qq{"$name" does not exist or is not visible});
            return 0;
        },
    );

    # Capability on an object named in the request body: 404 if the user may
    # not see it ($visible: other extra for the visibility check, e.g. the
    # schema of an object to be created), 403 without the capability
    $self->helper(
        'require_object' => sub ($c, $capability, $extra, $visible = $extra) {
            return $c->require_visible($c->permission_target($visible)) && $c->require_permission($capability, $extra);
        },
    );

    # reason => '...': added to the message, e.g. what the permission is needed on
    $self->helper(
        'require_permission' => sub ($c, $capability, $extra = {}, %options) {
            return 1 if $c->permitted($capability, $extra, %options);
            $c->log_denied($capability, $extra);
            $c->reply->json_error(
                403, 'Permission denied',
                'detail'     => join(q{ }, "Your account lacks the permission $capability", $options{'reason'} // ()),
                'permission' => $capability,
            );
            return 0;
        },
    );

    # Records a denied capability (audit log "denied", application log)
    $self->helper(
        'log_denied' => sub ($c, $capability, $extra = {}) {
            my $target = $c->permission_target($extra);
            $c->audit_log->add({
                    'user_id'    => $c->current_user->{'id'},
                    'action'     => 'denied',
                    'capability' => $capability,
                    'target'     => {%{$target}, 'method' => $c->req->method, 'path' => $c->req->url->path->to_string},
                },
            );
            $c->app->log->info(sprintf 'Permission %s denied for user "%s"', $capability, $c->current_user->{'username'});
            return;
        },
    );

    # Server profile the user may use (administrators: every profile;
    # others: assigned to one of their groups), undef otherwise
    $self->helper(
        'accessible_server' => sub ($c, $server_id) {
            my $user = $c->current_user or return;
            return if !defined $server_id || $server_id !~ m/\A\d+\z/x;
            return if !$user->{'is_admin'} && !$c->servers->assigned($user->{'id'}, $server_id);
            return $c->servers->find($server_id);
        },
    );

    # Audit log entry of the logged-in user (docs/berechtigungskonzept.md
    # section 12): privileged actions and administrative changes
    $self->helper(
        'audit' => sub ($c, $action, $target = {}, $capability = undef) {
            my $user = $c->current_user;
            $c->audit_log->add({
                    'user_id' => $user && $user->{'id'}, 'action' => $action, 'capability' => $capability, 'target' => $target,
                },
            );
            $c->app->log->info(sprintf 'Audit: %s by "%s"', $action, $user ? $user->{'username'} : q{-});
            return;
        },
    );

    # Groups, rights or role of users changed: their connections and psql
    # terminals end (they reconnect with what they may use now)
    $self->helper(
        'rights_changed' => sub ($c, @user_ids) {
            for my $user_id (@user_ids) {
                $c->connmgr->invalidate_user($user_id);
                $c->terminals->close_user($user_id);
            }
            return;
        },
    );

    # Capabilities switched off in the configuration (section 4.2)
    $self->helper(
        'switched_off' => sub ($c) {
            return {
                'terminal.use'     => !$c->terminal_enabled,
                'ai.use'           => !$c->ai_enabled,
                'ai.sample_rows'   => !$c->ai_enabled,
                'serverlog.view'   => !$c->server_log_enabled,
                'serverlog.rotate' => !$c->server_log_enabled,
            };
        },
    );

    # Capabilities the user has anywhere, capped by the configuration
    $self->helper(
        'available_permissions' => sub ($c) {
            my $off = $c->switched_off;
            return [grep { !$off->{$_} } @{$c->authz->available($c->current_user, $c->permission_rules)}];
        },
    );
    return;
}

# User interface languages from po/*.po. The language of a request is the
# logged-in user's preference, else the best match for Accept-Language.
sub _setup_i18n ($self) {
    my $i18n = Gagnastjori::Service::I18N->new('dir' => $self->home->child('po')->to_string);
    $self->helper('i18n' => sub ($c) { return $i18n; });
    $self->helper(
        'language' => sub ($c) {
            return $c->stash->{'gagnastjori.language'} //= do {
                my $user_id = $c->session('user_id');
                my $user    = $c->stash('current_user') // (defined $user_id ? $c->users->find($user_id) : undef);
                my $stored  = $user ? $user->{'locale'} : undef;
                return $i18n->is_supported($stored) ? $stored : $i18n->negotiate($c->req->headers->accept_language);
            };
        },
    );
    $self->helper('text_direction' => sub ($c) { return $i18n->direction($c->language); });

    # Colour theme of the page: "light", "dark" or "auto" (the user's choice
    # is rendered into <html data-theme>, so the page loads without flashing)
    $self->helper(
        'theme' => sub ($c) {
            my $user_id = $c->session('user_id');
            my $user    = $c->stash('current_user') // (defined $user_id ? $c->users->find($user_id) : undef);
            return $user && $user->{'theme'} ? $user->{'theme'} : 'auto';
        },
    );
    $self->helper('l' => sub ($c, $msgid) { return $i18n->translate($c->language, $msgid); });
    return;
}

# Pools for target PostgreSQL servers, per login session. Options from the
# "connections" config section (see Gagnastjori::Service::ConnMgr).
sub _setup_connmgr ($self, $options) {
    my $connmgr = Gagnastjori::Service::ConnMgr->new(
        %{$options},
        'servers' => $self->servers,
        'users'   => $self->users,
        'crypto'  => $self->crypto,
        'log'     => $self->log,
    );
    $self->helper('connmgr' => sub ($c) { return $connmgr; });
    $self->hook('after_logout' => sub ($c, $session_id) { $connmgr->release_session($session_id); return; });
    return;
}

# psql in the browser (Gagnastjori::Service::Terminal), configured in the
# "terminal" section; switched off unless terminal.enabled is set. The
# helper exists either way, so profile changes and logouts can end
# terminals without asking.
sub _setup_terminals ($self, $options) {
    my %options = %{$options};
    my $enabled = delete $options{'enabled'} ? 1 : 0;
    for my $name (qw(history_dir psqlrc)) {
        next unless defined $options{$name} && length $options{$name};
        my $file = path($options{$name});
        $options{$name} = ($file->is_abs ? $file : $self->home->child($options{$name}))->to_string;
    }
    my ($sessions, $users, $authz) = ($self->login_sessions, $self->users, $self->authz);
    my $terminals = Gagnastjori::Service::Terminal->new(
        %options,
        'enabled'      => $enabled,
        'connmgr'      => $self->connmgr,
        'log'          => $self->log,
        'session_open' => sub ($session_id, $user_id) { $sessions->is_open($session_id, $user_id); },
        'permitted'    => sub ($user_id, $server_id) {
            my $user = $users->find($user_id);
            return $authz->allowed($user, $authz->rules($user), 'terminal.use', {'server_id' => $server_id});
        },
    )->validate;
    $self->helper('terminals'        => sub ($c) { return $terminals; });
    $self->helper('terminal_enabled' => sub ($c) { return $enabled; });
    $self->hook('after_logout' => sub ($c, $session_id) { $terminals->close_session($session_id); return; });
    return;
}

# Encrypted, signed cookie sessions. SameSite=Strict keeps the cookie off
# cross-site requests; secure_cookies: auto (Secure over HTTPS), 1 or 0.
sub _setup_sessions ($self, $config) {
    my $mode = $config->{'secure_cookies'} // 'auto';
    $mode = $mode eq 'auto' ? 'auto' : $mode ? 1 : 0;
    my $sessions = Gagnastjori::Sessions->new('secure_mode' => $mode);
    $self->sessions($sessions);
    $sessions->cookie_name('gagnastjori');
    $sessions->encrypted(1);
    $sessions->samesite('Strict');
    $sessions->secure($mode eq 'auto' ? 0 : $mode);
    $sessions->default_expiration($config->{'session_expiration'});
    return;
}

sub _routes ($self) {
    my $r = $self->routes;

    # Single-page shell; login state is handled client-side via /api/me
    $r->get('/')->to('template' => 'index')->name('index');

    # Translations for the frontend (public: the login page needs them too)
    $r->get('/i18n/<language>.json' => ['language' => qr/[a-z]{2,3}(?:_[A-Z]{2})?/x])->to('I18N#catalog')->name('i18n_catalog');

    my $api = $r->any('/api');

    $api->get(
        '/health' => sub ($c) {
            return $c->render('json' => {'status' => 'ok', 'version' => $VERSION});
        },
    )->name('health');

    $api->post('/login')->to('Auth#login')->name('login');

    # Everything below requires a logged-in user (and a CSRF token for writes)
    my $auth = $api->under('/')->to('Auth#require_login')->name('authenticated');
    my $all  = $Gagnastjori::Service::Authz::AUTHENTICATED;
    $auth->post('/logout')->to('Auth#logout', 'perm' => $all)->name('logout');
    $auth->get('/me')->to('Auth#current', 'perm' => $all)->name('me');
    $auth->put('/me/locale')->to('Auth#set_locale', 'perm' => $all)->name('me_locale');
    $auth->put('/me/theme')->to('Auth#set_theme', 'perm' => $all)->name('me_theme');

    # AI assistant (Gagnastjori::Controller::AI); not routed when disabled
    my $ai_enabled = $self->config('ai')->{'enabled'} // 1;
    if ($ai_enabled) {
        $auth->get('/ai/settings')->to('AI#settings',      'perm' => 'ai.use')->name('ai_settings');
        $auth->put('/ai/settings')->to('AI#save_settings', 'perm' => 'ai.use')->name('ai_settings_save');
        $auth->post('/ai/test')->to('AI#test', 'perm' => 'ai.use')->name('ai_test');
    }

    # Server profiles the user may use
    my $id = ['conn_id' => qr/\d+/x];
    $auth->get('/connections')->to('Connection#list', 'perm' => $all)->name('connections');
    $auth->get('/connections/:conn_id'             => $id)->to('Connection#show',        'perm' => $all)->name('connection');
    $auth->get('/connections/:conn_id/permissions' => $id)->to('Connection#permissions', 'perm' => $all)->name('connection_permissions');

    # Management of the profiles, their credentials and assignments
    my $admin = $auth->any('/admin/servers');
    $admin->get('/')->to('Connection#admin_list', 'perm' => 'app.admin')->name('admin_servers');
    $admin->post('/')->to('Connection#create', 'perm' => 'app.admin')->name('admin_server_create');
    $admin->post('/test')->to('Connection#test', 'perm' => 'app.admin')->name('admin_server_test');
    my $admin_server = $admin->any('/:conn_id' => $id);
    $admin_server->get('/')->to('Connection#admin_show', 'perm' => 'app.admin')->name('admin_server');
    $admin_server->put('/')->to('Connection#update',     'perm' => 'app.admin')->name('admin_server_update');
    $admin_server->delete('/')->to('Connection#remove', 'perm' => 'app.admin')->name('admin_server_delete');
    $admin_server->put('/access')->to('Connection#set_access', 'perm' => 'app.admin')->name('admin_server_access');
    $admin_server->post('/credentials')->to('Connection#create_credential', 'perm' => 'app.admin')->name('admin_credential_create');
    my $credential = $admin_server->any('/credentials/:cred_id' => ['cred_id' => qr/\d+/x]);
    $credential->put('/')->to('Connection#update_credential', 'perm' => 'app.admin')->name('admin_credential_update');
    $credential->delete('/')->to('Connection#remove_credential', 'perm' => 'app.admin')->name('admin_credential_delete');

    # Users, groups, permissions and audit log (Gagnastjori::Controller::Admin)
    my $users = $auth->any('/admin/users');
    $users->get('/')->to('Admin#list_users', 'perm' => 'app.admin')->name('admin_users');
    $users->post('/')->to('Admin#create_user', 'perm' => 'app.admin')->name('admin_user_create');
    my $user = $users->any('/:user_id' => ['user_id' => qr/\d+/x]);
    $user->put('/')->to('Admin#update_user', 'perm' => 'app.admin')->name('admin_user_update');
    $user->delete('/')->to('Admin#remove_user', 'perm' => 'app.admin')->name('admin_user_delete');
    $user->put('/groups')->to('Admin#set_user_groups', 'perm' => 'app.admin')->name('admin_user_groups');
    my $groups = $auth->any('/admin/groups');
    $groups->get('/')->to('Admin#list_groups', 'perm' => 'app.admin')->name('admin_groups');
    $groups->post('/')->to('Admin#create_group', 'perm' => 'app.admin')->name('admin_group_create');
    my $group = $groups->any('/:group_id' => ['group_id' => qr/\d+/x]);
    $group->put('/')->to('Admin#update_group', 'perm' => 'app.admin')->name('admin_group_update');
    $group->delete('/')->to('Admin#remove_group', 'perm' => 'app.admin')->name('admin_group_delete');
    $group->get('/permissions')->to('Admin#group_permissions',     'perm' => 'app.admin')->name('admin_group_permissions');
    $group->put('/permissions')->to('Admin#set_group_permissions', 'perm' => 'app.admin')->name('admin_group_permissions_save');
    $auth->get('/admin/audit')->to('Admin#audit_entries', 'perm' => 'app.admin')->name('admin_audit');

    # Object tree (names may contain dots, spaces etc.; "/" is not supported)
    my $name = qr/[^\/]+/x;
    my $conn = $auth->any('/connections/:conn_id' => $id);
    $conn->get('/databases')->to('Tree#databases', 'perm' => 'tree.browse')->name('tree_databases');
    $conn->get('/tree/roles')->to('Tree#roles', 'perm' => 'tree.browse')->name('tree_roles');
    $conn->get('/stats')->to('Monitor#stats', 'perm' => 'monitor.view')->name('monitor_stats');

    # pg_terminate_backend ({"terminate": true}) needs monitor.terminate as well
    $conn->post('/pids/:pid/cancel')->to('Monitor#cancel', 'perm' => 'monitor.cancel')->name('monitor_cancel');
    $conn->get('/wraparound')->to('Monitor#wraparound', 'perm' => 'monitor.view')->name('monitor_wraparound');
    $conn->get('/settings/autovacuum')->to('Monitor#autovacuum_settings', 'perm' => 'monitor.view')->name('monitor_autovacuum_settings');

    # Server log (switched off with server_log.enabled = 0)
    $conn->get('/log')->to('ServerLog#info', 'perm' => 'serverlog.view')->name('server_log');
    $conn->get('/log/files')->to('ServerLog#files', 'perm' => 'serverlog.view')->name('server_log_files');
    $conn->get('/log/files/:name' => ['name' => qr/[^\/]+/x])->to('ServerLog#block', 'perm' => 'serverlog.view')->name('server_log_block');
    $conn->post('/log/rotate')->to('ServerLog#rotate', 'perm' => 'serverlog.rotate')->name('server_log_rotate');
    $conn->post('/replication-slots/drop')->to('Monitor#drop_slot', 'perm' => 'monitor.repair')->name('monitor_drop_slot');
    $conn->get('/roles')->to('DDL#roles', 'perm' => 'tree.browse')->name('server_roles');

    # DDL rights of the kind "role" are checked as role.manage
    my $server_ddl = $conn->any('/ddl/:kind' => ['kind' => qr/[a-z_]+/x]);
    $server_ddl->get('/')->to('DDL#properties', 'perm' => 'tree.browse')->name('server_ddl_properties');
    $server_ddl->get('/options')->to('DDL#options', 'perm' => 'tree.browse')->name('server_ddl_options');
    $server_ddl->post('/')->to('DDL#create', 'perm' => 'ddl.create')->name('server_ddl_create');
    $server_ddl->patch('/')->to('DDL#alter', 'perm' => 'ddl.alter')->name('server_ddl_alter');
    $server_ddl->delete('/')->to('DDL#drop', 'perm' => 'ddl.drop')->name('server_ddl_drop');
    $server_ddl->post('/action/:operation' => ['operation' => qr/[a-z_]+/x])
        ->to('DDL#action', 'perm' => 'ddl.action')
        ->name('server_ddl_action');
    my $dbr = $conn->any('/db/:dbname' => ['dbname' => $name]);
    $dbr->get('/schemas')->to('Tree#schemas', 'perm' => 'tree.browse')->name('tree_schemas');
    $dbr->get('/extensions')->to('Tree#extensions', 'perm' => 'tree.browse')->name('tree_extensions');
    $dbr->get('/schemas/:schema/relations' => ['schema' => $name])->to('Tree#relations', 'perm' => 'tree.browse')->name('tree_relations');
    $dbr->get('/schemas/:schema/functions' => ['schema' => $name])->to('Tree#functions', 'perm' => 'tree.browse')->name('tree_functions');
    $dbr->get('/schemas/:schema/types'     => ['schema' => $name])->to('Tree#types',     'perm' => 'tree.browse')->name('tree_types');
    my $tbl = $dbr->any('/tables/:schema/:table' => ['schema' => $name, 'table' => $name]);
    $tbl->get("/$_")->to("Tree#$_", 'perm' => 'tree.browse')->name("tree_$_")
        for qw(columns indexes constraints partitions triggers);
    $tbl->get('/data')->to('TableData#read', 'perm' => 'data.read')->name('table_data');
    $tbl->post('/data')->to('TableData#insert', 'perm' => 'data.write')->name('table_data_insert');
    $tbl->patch('/data')->to('TableData#update', 'perm' => 'data.write')->name('table_data_update');
    $tbl->delete('/data')->to('TableData#delete', 'perm' => 'data.write')->name('table_data_delete');

    # Create, change and drop objects (Gagnastjori::Service::DDL)
    $dbr->get('/roles')->to('DDL#roles', 'perm' => 'tree.browse')->name('roles');
    my $ddl = $dbr->any('/ddl/:kind' => ['kind' => qr/[a-z_]+/x]);
    $ddl->get('/')->to('DDL#properties', 'perm' => 'tree.browse')->name('ddl_properties');
    $ddl->get('/options')->to('DDL#options', 'perm' => 'tree.browse')->name('ddl_options');
    $ddl->post('/')->to('DDL#create', 'perm' => 'ddl.create')->name('ddl_create');
    $ddl->patch('/')->to('DDL#alter', 'perm' => 'ddl.alter')->name('ddl_alter');
    $ddl->delete('/')->to('DDL#drop', 'perm' => 'ddl.drop')->name('ddl_drop');
    $ddl->post('/action/:operation' => ['operation' => qr/[a-z_]+/x])->to('DDL#action', 'perm' => 'ddl.action')->name('ddl_action');

    # Entity-relationship diagrams (the script is only shown, not run)
    $dbr->get('/erd')->to('ERD#diagram', 'perm' => 'tree.browse')->name('erd');
    $dbr->get('/erd/script')->to('ERD#script',      'perm' => 'tree.browse')->name('erd_script');
    $dbr->get('/erd/layout')->to('ERD#layout',      'perm' => 'tree.browse')->name('erd_layout');
    $dbr->put('/erd/layout')->to('ERD#save_layout', 'perm' => 'tree.browse')->name('erd_layout_save');
    $dbr->delete('/erd/layout')->to('ERD#reset_layout', 'perm' => 'tree.browse')->name('erd_layout_reset');

    # Routine maintenance (VACUUM, ANALYZE, REINDEX)
    $dbr->get('/maintenance/options')->to('Maintenance#options', 'perm' => 'maintenance.view')->name('maintenance_options');
    $dbr->get('/maintenance/indexes')->to('Maintenance#indexes', 'perm' => 'maintenance.view')->name('maintenance_indexes');
    $dbr->get('/maintenance/status')->to('Maintenance#status',        'perm' => 'maintenance.view')->name('maintenance_status');
    $dbr->get('/maintenance/frozen')->to('Maintenance#frozen',        'perm' => 'maintenance.view')->name('maintenance_frozen');
    $dbr->post('/prepared/rollback')->to('Monitor#rollback_prepared', 'perm' => 'monitor.repair')->name('monitor_rollback_prepared');
    $dbr->post('/maintenance/:command' => ['command' => [qw(vacuum analyze reindex rewrite)]])
        ->to('Maintenance#run', 'perm' => 'maintenance.run')
        ->name('maintenance_run');

    # Query tool
    $dbr->post('/query')->to('Query#run', 'perm' => 'query.run')->name('query_run');
    $dbr->post('/query/cancel')->to('Query#cancel', 'perm' => 'query.run')->name('query_cancel');
    $dbr->get('/history')->to('Query#history', 'perm' => 'query.history')->name('query_history');

    # psql in the browser (switched off unless terminal.enabled is set)
    $dbr->websocket('/terminal')->to('Terminal#start', 'perm' => 'terminal.use')->name('terminal')
        if $self->terminal_enabled;

    $dbr->post('/ai/:task' => ['task' => [qw(sql explain fix optimize relations)]])->to('AI#ask', 'perm' => 'ai.use')->name('ai_ask')
        if $ai_enabled;

    return;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori - Web-based PostgreSQL administration

=head1 DESCRIPTION

Mojolicious application entry point: loads configuration, validates the
master key, installs plugins and defines routes.

=head1 COPYRIGHT AND LICENSE

Copyright (C) 2026 vvovgonik Softwareentwicklung

This program is free software: you can redistribute it and/or modify it
under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or (at your
option) any later version. See the file F<LICENSE> or
L<https://www.gnu.org/licenses/>.

=cut

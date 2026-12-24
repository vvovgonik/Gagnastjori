package Gagnastjori::Controller::Connection;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base 'Mojolicious::Controller';
use Mojo::Util   qw(steady_time);
use Scalar::Util qw(looks_like_number);
use Gagnastjori::Model::ServerCredentials;
use Gagnastjori::Service::ConnMgr ();

my %SSL_MODES = map { $_ => 1 } qw(disable allow prefer require verify-ca verify-full);

# Minimum supported target server version (catalog queries target 14+)
my $MIN_SERVER_VERSION = 140_000;

my $MAX_PRIORITY = 1_000_000;

# Fields every user sees: no logins, no passwords
my @USER_FIELDS = qw(id name host port maintenance_db ssl_mode);

# Fields of a profile itself (the login belongs to its credentials)
my @PROFILE_FIELDS = qw(name host port maintenance_db ssl_mode);

# Fields that decide where a password is sent to and how it is protected on
# the way: a stored password is not used after a change (#12)
my @TARGET_FIELDS = qw(host port ssl_mode);

my $PASSWORD_AGAIN = 'is required again when host, port or ssl_mode changes';
my $PASSWORD_RULE  = 'must be a string of at most 1024 characters';

# GET /api/connections - profiles the user may use
sub list ($self) {
    my $user    = $self->current_user;
    my $servers = $user->{'is_admin'} ? $self->servers->list : $self->servers->list_for_user($user->{'id'});
    return $self->render('json' => [map { _user_json($_) } @{$servers}]);
}

# GET /api/connections/:conn_id
sub show ($self) {
    my $server = $self->accessible_server($self->param('conn_id')) or
        return $self->reply->json_error(404, 'Server not found');
    return $self->render('json' => _user_json($server));
}

# GET /api/connections/:conn_id/permissions - effective capabilities on the
# profile for showing and hiding controls (the API checks every request):
#   { conn_id, server: [...], databases: { name: [...] } }
# "server": capabilities on the server itself, "databases": those within
# each visible database, both capped by the configuration.
sub permissions ($self) {
    my $conn_id = $self->param('conn_id');
    return $self->reply->json_error(404, 'Server not found') if !$self->accessible_server($conn_id);
    my $database = eval { $self->connmgr->database($self->session_id, $self->current_user->{'id'}, $conn_id, undef) } or
        return $self->reply->pg_error($@);

    $self->render_later;
    return $self->inspector->database_names_p($database)->then(sub ($names) {
        my $effective = $self->authz->effective($self->current_user, $self->permission_rules, $conn_id, $names);
        my $off       = $self->switched_off;
        my $usable    = sub ($capabilities) {
            return [grep { !$off->{$_} } @{$capabilities}];
        };
        $self->render(
            'json' => {
                'conn_id'   => $conn_id + 0,
                'server'    => $usable->($effective->{'server'}),
                'databases' => {map { $_ => $usable->($effective->{'databases'}{$_}) } keys %{$effective->{'databases'}}},
            },
        );
    })->catch(sub ($err) {
        $self->reply->pg_error($err, $database);
    });
}

# GET /api/admin/servers - every profile with credentials and assignments
sub admin_list ($self) {
    return $self->render('json' => [map { $self->_admin_json($_) } @{$self->servers->list}]);
}

# GET /api/admin/servers/:conn_id
sub admin_show ($self) {
    my $server = $self->_find or return;
    return $self->render('json' => $self->_admin_json($server));
}

# POST /api/admin/servers
#   Profile fields plus "username" (and "password") of its default credential.
sub create ($self) {
    my ($fields, $login) = $self->_validate($self->req->json, 0) or return;
    return unless $self->_check_unique_name($fields->{'name'});

    my $id = $self->add_server({%{$fields}, 'created_by' => $self->current_user->{'id'}}, $login);

    $self->_audit('admin.server_add', {'server' => $fields->{'name'}});
    $self->res->headers->location($self->url_for('admin_server', 'conn_id' => $id));
    return $self->render('status' => 201, 'json' => $self->_admin_json($self->servers->find($id)));
}

# PUT /api/admin/servers/:conn_id
#   Fields not present are kept. "username"/"password" change the default
#   credential ("password": null removes it, absent keeps it),
#   "credential_passwords": { id: password or null } those of the others.
#   Another host, port or ssl_mode needs every stored password again.
sub update ($self) {
    my $server = $self->_find or return;
    my ($fields, $login) = $self->_validate($self->req->json, 1) or return;
    return if defined $fields->{'name'} && !$self->_check_unique_name($fields->{'name'}, $server->{'id'});
    my $default = $self->server_credentials->default_of($server->{'id'});
    return $self->_invalid('username', 'is required') if %{$login} && !$default && !defined $login->{'username'};
    my $passwords = $self->_other_passwords($server, $fields, $login) or return;

    $self->set_credential_password($_, $passwords->{$_}) for keys %{$passwords};
    $self->_save_credential($server->{'id'}, $default, {'name' => 'default', %{$login}}) if %{$login};
    $self->servers->update($server->{'id'}, $fields)                                     if %{$fields};
    $self->_server_changed($server->{'id'}, 'admin.server_update');
    return $self->render('json' => $self->_admin_json($self->servers->find($server->{'id'})));
}

# DELETE /api/admin/servers/:conn_id
sub remove ($self) {
    my $server = $self->_find or return;
    $self->_server_changed($server->{'id'}, 'admin.server_delete');
    $self->servers->remove($server->{'id'});
    return $self->rendered(204);
}

# POST /api/admin/servers/test
#   Body: profile fields, "username", "password". With "id" the stored
#   profile is the base, with "credential_id" (default: the default
#   credential) its stored login; given fields replace stored ones. With
#   another host, port or ssl_mode the stored password is not used.
sub test ($self) {
    my $json = $self->req->json;
    return $self->reply->json_error(400, 'JSON object expected') unless ref $json eq 'HASH';

    my ($stored, $credential);
    if (defined $json->{'id'}) {
        $stored = $self->servers->find($json->{'id'}) or return $self->reply->json_error(404, 'Server not found');
        my $credentials = $self->server_credentials;
        $credential = defined $json->{'credential_id'} ? $credentials->find($stored->{'id'}, $json->{'credential_id'}) :
            $credentials->default_of($stored->{'id'});
        return $self->reply->json_error(404, 'Credential not found') if defined $json->{'credential_id'} && !$credential;
    }

    # The name is irrelevant for a test; everything else is validated as usual
    my %input = (%{$json}, 'name' => 'connection test');
    my ($fields, $login) = $self->_validate(\%input, defined $json->{'id'}) or return;
    my %profile = (%{$stored // {}}, %{$fields}, 'username' => $login->{'username'} // ($credential // {})->{'username'});
    return $self->_invalid('username', 'is required') if !defined $profile{'username'};

    my $password = $login->{'password'};
    if (!exists $login->{'password'} && $credential && $credential->{'has_password'}) {
        return $self->_invalid('password', $PASSWORD_AGAIN) if _target_changed($stored, $fields);
        $password = $self->_stored_password($stored->{'id'}, $credential->{'id'}) // return;
    }

    $self->render_later;
    my $started = steady_time();
    return $self->connmgr->test_connection_p(\%profile, $password)->then(sub ($info) {
        my %result = (
            'version'            => $info->{'version'},
            'server_version_num' => $info->{'server_version_num'},
            'duration_ms'        => sprintf('%.1f', (steady_time() - $started) * 1000) + 0,
        );
        $result{'warning'} = 'PostgreSQL 14 or newer is required for full functionality'
            if $info->{'server_version_num'} < $MIN_SERVER_VERSION;
        $self->render('json' => \%result);
    })->catch(sub ($err) {
        $self->reply->pg_error($err);
    });
}

# POST /api/admin/servers/:conn_id/credentials
#   { "name", "username", "password"?, "is_default"? }
sub create_credential ($self) {
    my $server = $self->_find                                  or return;
    my $input  = $self->_credential_input($self->req->json, 0) or return;
    return if !$self->_check_unique_credential($server->{'id'}, $input->{'name'});
    my $id = $self->_save_credential($server->{'id'}, undef, $input);
    $self->server_credentials->set_default($server->{'id'}, $id) if $input->{'is_default'};
    $self->_server_changed($server->{'id'}, 'admin.credential_add', {'credential' => $input->{'name'}});
    return $self->render('status' => 201, 'json' => $self->_admin_json($server));
}

# PUT /api/admin/servers/:conn_id/credentials/:cred_id
#   Fields not present are kept; "password": null removes it;
#   "is_default": true makes it the default credential.
sub update_credential ($self) {
    my $server     = $self->_find                                  or return;
    my $credential = $self->_find_credential($server)              or return;
    my $input      = $self->_credential_input($self->req->json, 1) or return;
    return if defined $input->{'name'} && !$self->_check_unique_credential($server->{'id'}, $input->{'name'}, $credential->{'id'});
    $self->_save_credential($server->{'id'}, $credential, $input);
    $self->server_credentials->set_default($server->{'id'}, $credential->{'id'}) if $input->{'is_default'};
    $self->_server_changed($server->{'id'}, 'admin.credential_update', {'credential' => $credential->{'name'}});
    return $self->render('json' => $self->_admin_json($server));
}

# DELETE /api/admin/servers/:conn_id/credentials/:cred_id (removes its
# assignments too)
sub remove_credential ($self) {
    my $server     = $self->_find                     or return;
    my $credential = $self->_find_credential($server) or return;
    $self->_server_changed($server->{'id'}, 'admin.credential_delete', {'credential' => $credential->{'name'}});
    $self->server_credentials->remove($server->{'id'}, $credential->{'id'});
    return $self->render('json' => $self->_admin_json($server));
}

# PUT /api/admin/servers/:conn_id/access
#   [{ "group_id", "credential_id", "priority"? }] replaces the assignments
sub set_access ($self) {
    my $server = $self->_find or return;
    my $json   = $self->req->json;
    return $self->reply->json_error(400, 'JSON array expected') if ref $json ne 'ARRAY';

    my (@entries, %seen);
    for my $index (0 .. $#{$json}) {
        my $entry = $json->[$index];
        my $field = "access[$index]";
        return $self->_invalid($field, 'must be an object') if ref $entry ne 'HASH';
        my ($group_id, $credential_id, $priority) = @{$entry}{qw(group_id credential_id priority)};
        return $self->_invalid("$field.group_id", 'is not a group')
            if !_id($group_id) || !$self->groups->find($group_id);
        return $self->_invalid("$field.group_id",      'is assigned twice') if $seen{$group_id}++;
        return $self->_invalid("$field.credential_id", 'is not a credential of this server')
            if !_id($credential_id) || !$self->server_credentials->find($server->{'id'}, $credential_id);
        return $self->_invalid("$field.priority", "must be an integer between -$MAX_PRIORITY and $MAX_PRIORITY")
            if defined $priority && ($priority !~ m/\A-?\d+\z/x || abs $priority > $MAX_PRIORITY);
        push @entries, {'group_id' => $group_id + 0, 'credential_id' => $credential_id + 0, 'priority' => ($priority // 0) + 0};
    }
    $self->servers->set_access($server->{'id'}, \@entries);
    $self->_server_changed($server->{'id'}, 'admin.server_access', {'access' => \@entries});
    return $self->render('json' => $self->_admin_json($server));
}

sub _find ($self) {
    my $server = $self->servers->find($self->param('conn_id'));
    return $server if $server;
    $self->reply->json_error(404, 'Server not found');
    return;
}

sub _find_credential ($self, $server) {
    my $credential = $self->server_credentials->find($server->{'id'}, $self->param('cred_id'));
    return $credential if $credential;
    $self->reply->json_error(404, 'Credential not found');
    return;
}

# Creates ($credential undef) or changes a credential; returns its id.
# $input: name?, username?, password? (exists with undef: remove it)
sub _save_credential ($self, $server_id, $credential, $input) {
    my $credentials = $self->server_credentials;
    my $id          = $credential ? $credential->{'id'} : $credentials->add($server_id, $input);
    $credentials->update($server_id, $id, $input)             if $credential;
    $self->set_credential_password($id, $input->{'password'}) if exists $input->{'password'};
    return $id;
}

sub _target_changed ($server, $fields) {
    return scalar grep { defined $fields->{$_} && $fields->{$_} ne $server->{$_} } @TARGET_FIELDS;
}

# "credential_passwords" of an update: { id => password or undef }. Renders 422
# and returns nothing if it is invalid, or if the target changes and a stored
# password (also that of the default credential in $login) is not given again.
sub _other_passwords ($self, $server, $fields, $login) {
    my $given = $self->req->json->{'credential_passwords'} // {};
    return $self->_invalid_fields({'credential_passwords' => 'must be an object'}) if ref $given ne 'HASH';

    my $credentials = $self->server_credentials->list($server->{'id'});
    my %others      = map { $_->{'id'} => 1 } grep { !$_->{'is_default'} } @{$credentials};
    my %errors;
    for my $id (keys %{$given}) {
        my $error = $others{$id} ? _password_error($given->{$id}) : 'is not a further credential of this server';
        $errors{"credential_passwords.$id"} = $error if defined $error;
    }
    if (_target_changed($server, $fields)) {
        for my $credential (grep { $_->{'has_password'} } @{$credentials}) {
            my $id = $credential->{'id'};
            next if $credential->{'is_default'} ? exists $login->{'password'} : exists $given->{$id};
            $errors{$credential->{'is_default'} ? 'password' : "credential_passwords.$id"} = $PASSWORD_AGAIN;
        }
    }
    return %errors ? $self->_invalid_fields(\%errors) : $given;
}

# Plain password of a stored credential, undef (after rendering 500) if it
# cannot be decrypted
sub _stored_password ($self, $server_id, $credential_id) {
    my $stored   = $self->server_credentials->find_with_secret($server_id, $credential_id);
    my $context  = Gagnastjori::Model::ServerCredentials->key_context($credential_id);
    my $password = eval { $self->crypto->decrypt($stored->{'encrypted_password'}, $context) };
    return $password if defined $password;
    $self->reply->json_error(
        500, 'Stored password cannot be decrypted',
        'detail' => 'Was GAGNASTJORI_MASTER_KEY changed? Enter the password again.',
    );
    return;
}

# Profile changed: its connections and terminals end, the change is audited
sub _server_changed ($self, $server_id, $action, $extra = {}) {
    $self->connmgr->invalidate_server($server_id);
    $self->terminals->close_server($server_id);
    my $server = $self->servers->find($server_id) // {};
    $self->_audit($action, {'server_id' => $server_id, 'server' => $server->{'name'}, %{$extra}});
    return;
}

sub _audit ($self, $action, $target) {
    return $self->audit($action, $target);
}

sub _check_unique_name ($self, $name, $except_id = 0) {
    my $clash = $self->servers->find_by_name($name);
    return 1 if !$clash || $clash->{'id'} == $except_id;
    $self->reply->json_error(
        422, 'Validation failed', 'detail' => "A server named \"$name\" already exists",
        'fields' => {'name' => 'already exists'},
    );
    return 0;
}

sub _check_unique_credential ($self, $server_id, $name, $except_id = 0) {
    my $clash = $self->server_credentials->find_by_name($server_id, $name);
    return 1 if !$clash || $clash->{'id'} == $except_id;
    $self->_invalid('name', 'already exists');
    return 0;
}

sub _invalid ($self, $field, $message) {
    return $self->reply->json_error(422, 'Validation failed', 'detail' => "$field $message", 'fields' => {$field => $message});
}

# Several invalid fields: { name => message }; returns nothing
sub _invalid_fields ($self, $errors) {
    my $detail = join '; ', map { "$_ $errors->{$_}" } sort keys %{$errors};
    $self->reply->json_error(422, 'Validation failed', 'detail' => $detail, 'fields' => $errors);
    return;
}

sub _password_error ($value) {
    return $PASSWORD_RULE if defined $value && (ref $value || length $value > 1024);
    return;
}

# Field rules: [name, required, default, validator]. Validators return an
# error message or nothing.
sub _rules ($self) {
    return (
        ['name',           1, undef,      _text(100)],
        ['host',           1, undef,      sub ($value) { _text(255)->($value) // $self->_host_error($value) // _rewrite_error($value); }],
        ['port',           0, 5432,       \&_port_error],
        ['maintenance_db', 0, 'postgres', sub ($value) { _text(63)->($value) // _rewrite_error($value); }],
        ['username',       1, undef,      _text(63)],
        ['ssl_mode',       0, 'require',  \&_ssl_mode_error],
    );
}

# Returns (\%profile_fields, \%login) or renders 400/422 and returns an
# empty list. %login: username, password (only keys present in the input).
# $partial: only validate fields that are present (update).
sub _validate ($self, $input, $partial) {
    unless (ref $input eq 'HASH') {
        $self->reply->json_error(400, 'JSON object expected');
        return;
    }

    my (%fields, %errors);
    for my $rule ($self->_rules) {
        my ($name, $error, $value) = _check_field($input, $partial, @{$rule});
        if    (defined $error) { $errors{$name} = $error; }
        elsif (defined $value) { $fields{$name} = $value; }
    }
    $fields{'port'} += 0 if defined $fields{'port'};

    my $password       = $input->{'password'};
    my $password_error = _password_error($password);
    $errors{'password'} = $password_error if defined $password_error;

    return $self->_invalid_fields(\%errors) if %errors;
    my %login;
    $login{'username'} = delete $fields{'username'} if exists $fields{'username'};
    $login{'password'} = $password                  if exists $input->{'password'};
    return ({map { $_ => $fields{$_} } grep { exists $fields{$_} } @PROFILE_FIELDS}, \%login);
}

# { name, username, password?, is_default? } of a credential
sub _credential_input ($self, $input, $partial) {
    unless (ref $input eq 'HASH') {
        $self->reply->json_error(400, 'JSON object expected');
        return;
    }
    my (%values, %errors);
    for my $rule (['name', 1, undef, _text(63)], ['username', 1, undef, _text(63)]) {
        my ($name, $error, $value) = _check_field($input, $partial, @{$rule});
        if    (defined $error) { $errors{$name} = $error; }
        elsif (defined $value) { $values{$name} = $value; }
    }
    if (exists $input->{'password'}) {
        my $password = $input->{'password'};
        my $error    = _password_error($password);
        $errors{'password'} = $error if defined $error;
        $values{'password'} = $password;
    }
    if (exists $input->{'is_default'}) {
        my $flag = $input->{'is_default'};
        $errors{'is_default'} = 'must be true or false'
            if !(ref $flag eq 'JSON::PP::Boolean' || (defined $flag && !ref $flag && $flag =~ m/\A[01]\z/x));
        $values{'is_default'} = $flag ? 1 : 0;
    }
    return $self->_invalid_fields(\%errors) if %errors;
    return \%values;
}

# Returns ($name, $error, $value)
sub _check_field ($input, $partial, $name, $required, $default, $validator) {
    my $value   = $input->{$name};
    my $missing = !exists $input->{$name} || (defined $value && !ref $value && $value eq '');
    if ($missing) {
        return ($name) if $partial;
        return ($name, undef, $default) if defined $default;
        return ($name, $required ? 'is required' : undef);
    }
    return ($name, 'must be a string') if !defined $value || ref $value;

    $value =~ s/\A\s+|\s+\z//gx;
    my $error = $validator->($value);
    return defined $error ? ($name, $error) : ($name, undef, $value);
}

sub _text ($max) {
    return sub ($value) {
        return 'must not be empty' unless length $value;
        return "must be at most $max characters long" if length $value > $max;
        return 'contains control characters'          if $value =~ m/[[:cntrl:]]/x;
        return;
    };
}

sub _host_error ($self, $value) {
    return 'must not contain whitespace' if $value =~ m/\s/x;
    return 'Unix socket connections are disabled on this server'
        if $value =~ m{\A/}x && !$self->connmgr->allow_unix_sockets;
    return;
}

# Text the connection layer would rewrite (see Gagnastjori::Service::ConnMgr::dbd_rewrites)
sub _rewrite_error ($value) {
    return 'must not contain "db=", "database=" or dbname="' if Gagnastjori::Service::ConnMgr::dbd_rewrites($value);
    return;
}

sub _port_error ($value) {
    return 'must be an integer between 1 and 65535'
        if !looks_like_number($value) || $value !~ m/\A\d+\z/x || $value < 1 || $value > 65_535;
    return;
}

sub _ssl_mode_error ($value) {
    return 'must be one of: ' . join(', ', sort keys %SSL_MODES) unless $SSL_MODES{$value};
    return;
}

sub _id ($value) {
    return defined $value && !ref $value && $value =~ m/\A[1-9]\d{0,17}\z/x;
}

sub _user_json ($server) {
    return {map { $_ => $server->{$_} } @USER_FIELDS};
}

sub _admin_json ($self, $server) {
    my $credentials = $self->server_credentials->list($server->{'id'});
    my ($default) = grep { $_->{'is_default'} } @{$credentials};
    return {
        (map { $_ => $server->{$_} } @USER_FIELDS, qw(created_at updated_at)),
        'username'     => $default                               ? $default->{'username'} : undef,
        'has_password' => $default && $default->{'has_password'} ? \1                     : \0,
        'credentials'  => [
            map { {
                'id'           => $_->{'id'},
                'name'         => $_->{'name'},
                'username'     => $_->{'username'},
                'has_password' => $_->{'has_password'} ? \1 : \0,
                'is_default'   => $_->{'is_default'}   ? \1 : \0,
            } } @{$credentials},
        ],
        'access' => [
            map { {
                'group_id'      => $_->{'group_id'},
                'group'         => $_->{'group_name'},
                'credential_id' => $_->{'credential_id'},
                'credential'    => $_->{'credential_name'},
                'priority'      => $_->{'priority'},
            } } @{$self->servers->access($server->{'id'})},
        ],
    };
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Controller::Connection - Server profiles: list for users, management for administrators

=head1 DESCRIPTION

Users list and read the profiles they may use (assigned to one of their
groups; administrators: all), without logins or passwords.

Administrators (C<app.admin>) manage profiles under C</api/admin/servers>:
the profile, its credentials (PostgreSQL logins; passwords AES-GCM encrypted
with the context C<credential:ID>, never returned - C<has_password>
instead) and the assignments to groups. Every change closes the profile's
pooled connections and terminals and is recorded in the audit log.

=cut

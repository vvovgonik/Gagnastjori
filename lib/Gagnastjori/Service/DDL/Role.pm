package Gagnastjori::Service::DDL::Role;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Crypt::Digest::SHA256 qw(sha256);
use Crypt::KeyDerivation  qw(pbkdf2);
use Crypt::Mac::HMAC      qw(hmac);
use Crypt::PRNG           qw(random_bytes);
use MIME::Base64          qw(encode_base64);
use Mojo::Promise;
use Mojo::Util qw(encode);

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util qw(check_name check_optional_name check_comment check_int check_bool literal invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);
use Gagnastjori::Service::SQLScript qw(redact_passwords);

# Roles: CREATE / ALTER / DROP ROLE, COMMENT ON ROLE and the actions grant,
# revoke (memberships of the role), add_member, remove_member (members of
# the role) and reassign_owned. Server level: the statements run on the
# connection to the maintenance database; REASSIGN OWNED and DROP OWNED
# only affect that database (and shared objects).
# Target: { "name": "..." }
#
# Passwords never show up in plain text: ASCII passwords are sent to
# PostgreSQL as SCRAM-SHA-256 verifier (computed here, so not even the
# server log sees them), and every statement shown, logged or stored in the
# query history goes through redact (PASSWORD '***').

# Role attributes: field => [keyword, negated keyword]
my @ATTRIBUTES = (
    ['login'       => 'LOGIN',       'NOLOGIN'],
    ['superuser'   => 'SUPERUSER',   'NOSUPERUSER'],
    ['createdb'    => 'CREATEDB',    'NOCREATEDB'],
    ['createrole'  => 'CREATEROLE',  'NOCREATEROLE'],
    ['inherit'     => 'INHERIT',     'NOINHERIT'],
    ['replication' => 'REPLICATION', 'NOREPLICATION'],
    ['bypassrls'   => 'BYPASSRLS',   'NOBYPASSRLS'],
);

my @FLAGS = ((map { $_->[0] } @ATTRIBUTES), 'is_current');

# Pieces of input formats
my $BASE64   = qr{[A-Za-z0-9+/=]+}x;
my $VERIFIER = qr{\ASCRAM-SHA-256\$\d{1,7}:$BASE64\$$BASE64:$BASE64\z}x;
my $DATE     = qr/\d{4}-\d{2}-\d{2}/x;
my $TIME     = qr/[ T]\d{2}:\d{2}(?::\d{2}(?:\.\d{1,6})?)?/x;
my $ZONE     = qr/\s?(?:Z|[+-]\d{2}(?::?\d{2})?)/x;

my $MAX_PASSWORD_CHARS = 1000;
my $MAX_MEMBERSHIPS    = 100;
my $SCRAM_ITERATIONS   = 4096;
my $SCRAM_SALT_BYTES   = 16;

my $SQL_PROPERTIES = <<~'SQL';
  SELECT r.oid, r.rolname AS name,
         r.rolcanlogin AS login, r.rolsuper AS superuser, r.rolcreatedb AS createdb,
         r.rolcreaterole AS createrole, r.rolinherit AS inherit, r.rolreplication AS replication,
         r.rolbypassrls AS bypassrls, r.rolconnlimit AS connection_limit,
         CASE WHEN r.rolvaliduntil = 'infinity' THEN NULL ELSE r.rolvaliduntil::text END AS valid_until,
         pg_catalog.shobj_description(r.oid, 'pg_authid') AS comment,
         r.rolname IN (current_user, session_user) AS is_current,
         (SELECT count(*) FROM pg_catalog.pg_stat_activity a WHERE a.usesysid = r.oid) AS connections
    FROM pg_catalog.pg_roles r
   WHERE r.rolname = $1
  SQL

# Memberships: groups the role belongs to (member_of) and its members
my $SQL_MEMBER_OF = <<~'SQL';
  SELECT DISTINCT g.rolname AS name, m.admin_option
    FROM pg_catalog.pg_auth_members m
    JOIN pg_catalog.pg_roles g ON g.oid = m.roleid
   WHERE m.member = $1
   ORDER BY 1
  SQL

my $SQL_MEMBERS = <<~'SQL';
  SELECT DISTINCT u.rolname AS name, m.admin_option
    FROM pg_catalog.pg_auth_members m
    JOIN pg_catalog.pg_roles u ON u.oid = m.member
   WHERE m.roleid = $1
   ORDER BY 1
  SQL

# Objects owned by the role and privileges granted to it, per database
# (pg_shdepend; database "" are shared objects such as databases)
my $SQL_DEPENDENCIES = <<~'SQL';
  SELECT coalesce(d.datname, '') AS database,
         count(*) FILTER (WHERE s.deptype = 'o') AS owned,
         count(*) FILTER (WHERE s.deptype <> 'o') AS privileges,
         coalesce(d.datname = pg_catalog.current_database(), false) AS is_current
    FROM pg_catalog.pg_shdepend s
    LEFT JOIN pg_catalog.pg_database d ON d.oid = s.dbid
   WHERE s.refclassid = 'pg_catalog.pg_authid'::pg_catalog.regclass AND s.refobjid = $1
   GROUP BY d.datname
   ORDER BY 1
  SQL

my $SQL_CURRENT = 'SELECT current_user AS current, session_user AS session';

sub transactional ($class, $request = undef) { return 1; }

sub level ($class) { return 'server'; }

sub label ($class, $target) { return $target->{'name'} // ''; }

sub actions ($class) { return qw(grant revoke add_member remove_member reassign_owned); }

# Statements as shown, logged and stored: password literals masked
sub redact ($class, $sql) {
    return (redact_passwords($sql))[0];
}

# The role of this connection can neither be dropped nor renamed nor lose
# SUPERUSER or LOGIN (PostgreSQL would lock Gagnastjori out).
sub validate_p ($class, $database, $action, $input, $target = undef) {
    return Mojo::Promise->resolve if $action eq 'create' || ref $target ne 'HASH';
    return query_checked_p($database, $SQL_CURRENT)->then(sub ($results) {
        my $row  = $results->hash;
        my $name = $target->{'name'} // '';
        return if $name ne $row->{'current'} && $name ne $row->{'session'};
        Gagnastjori::Exception->throw(
            422, 'The role of this connection cannot be dropped',
            'detail' => qq{Gagnastjori is connected as "$name"},
        ) if $action eq 'drop';
        return                                                           if $action ne 'alter';
        invalid('name', 'the role of this connection cannot be renamed') if exists $input->{'name'} && ($input->{'name'} // '') ne $name;
        for my $field (qw(superuser login)) {
            invalid($field, 'cannot be removed from the role of this connection') if exists $input->{$field} && _is_false($input->{$field});
        }
        return;
    });
}

# { name, password?, login?, superuser?, createdb?, createrole?, inherit?,
#   replication?, bypassrls?, connection_limit?, valid_until?,
#   member_of?: [name | {name, admin_option?}], comment? }
sub create ($class, $dbh, $values) {
    my $name    = check_name('name', $values->{'name'});
    my $comment = check_comment('comment', $values->{'comment'});
    invalid('name', 'the prefix pg_ is reserved for predefined roles') if $name =~ m/\Apg_/x;
    my @options = _options($dbh, $values, 1);
    my $quoted  = $dbh->quote_identifier($name);

    my @sql    = ("CREATE ROLE $quoted" . (@options ? ' WITH ' . join(q{ }, @options) : ''));
    my $groups = $values->{'member_of'} // [];
    invalid('member_of', 'must be a list')                                   if ref $groups ne 'ARRAY';
    invalid('member_of', "must not have more than $MAX_MEMBERSHIPS entries") if @{$groups} > $MAX_MEMBERSHIPS;
    for my $index (0 .. $#{$groups}) {
        my $group = ref $groups->[$index] eq 'HASH' ? $groups->[$index] : {'name' => $groups->[$index]};
        push @sql, _grant($dbh, $quoted, check_name("member_of.$index", $group->{'name'}), "member_of.$index.", $group);
    }
    push @sql, "COMMENT ON ROLE $quoted IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { name?, password? (null removes it), login?, ..., connection_limit?
#   (null: unlimited), valid_until? (null: forever), comment? }
sub alter ($class, $dbh, $target, $changes) {
    my $name   = check_name('name', ref $target eq 'HASH' ? $target->{'name'} : undef);
    my $quoted = $dbh->quote_identifier($name);
    my @sql;

    my @options = _options($dbh, $changes, 0);
    push @sql, "ALTER ROLE $quoted WITH " . join(q{ }, @options) if @options;
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON ROLE $quoted IS " . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        invalid('name', 'the prefix pg_ is reserved for predefined roles') if $new_name =~ m/\Apg_/x && $new_name ne $name;
        push @sql, "ALTER ROLE $quoted RENAME TO " . $dbh->quote_identifier($new_name) if $new_name ne $name;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

# options: { drop_owned: bool } - DROP OWNED BY first (objects and privileges
# of the role in the maintenance database)
sub drop ($class, $dbh, $target, $options) {
    my $quoted = $dbh->quote_identifier(check_name('name', ref $target eq 'HASH' ? $target->{'name'} : undef));
    return (($options->{'drop_owned'} ? ("DROP OWNED BY $quoted") : ()), "DROP ROLE $quoted");
}

# grant { role, admin_option? }        GRANT role TO target
# revoke { role, admin_option_only? }  REVOKE [ADMIN OPTION FOR] role FROM target
# add_member { member, admin_option? } GRANT target TO member
# remove_member { member }             REVOKE target FROM member
# reassign_owned { new_owner }         REASSIGN OWNED BY target TO new_owner
sub action ($class, $dbh, $action, $target, $options) {
    my $quoted = $dbh->quote_identifier(check_name('name', ref $target eq 'HASH' ? $target->{'name'} : undef));
    invalid('action', 'must be one of: ' . join(', ', $class->actions))                  if !grep { $_ eq $action } $class->actions;
    return (_grant($dbh, $quoted, check_name('role', $options->{'role'}), '', $options)) if $action eq 'grant';
    if ($action eq 'add_member') {
        my $member = $dbh->quote_identifier(check_name('member', $options->{'member'}));
        return ("GRANT $quoted TO $member" . (_flag('admin_option', $options) ? ' WITH ADMIN OPTION' : ''));
    }
    if ($action eq 'revoke') {
        my $role = $dbh->quote_identifier(check_name('role', $options->{'role'}));
        return ('REVOKE ' . (_flag('admin_option_only', $options) ? 'ADMIN OPTION FOR ' : '') . "$role FROM $quoted");
    }
    return ("REVOKE $quoted FROM " . $dbh->quote_identifier(check_name('member', $options->{'member'}))) if $action eq 'remove_member';
    return ("REASSIGN OWNED BY $quoted TO " . $dbh->quote_identifier(check_name('new_owner', $options->{'new_owner'})));
}

sub properties_p ($class, $database, $target, $visible) {
    my $name = check_name('name', $target->{'name'});
    my $properties;
    return query_checked_p($database, $SQL_PROPERTIES, $name)->then(sub ($results) {
        $properties       = $results->hash or Gagnastjori::Exception->throw(404, 'Role not found', 'detail' => qq{"$name" does not exist});
        $properties->{$_} = $properties->{$_} ? \1 : \0 for @FLAGS;
        $properties->{$_} += 0 for qw(connection_limit connections);
        return query_checked_p($database, $SQL_MEMBER_OF, $properties->{'oid'});
    })->then(sub ($results) {
        $properties->{'member_of'} = _memberships($results);
        return query_checked_p($database, $SQL_MEMBERS, $properties->{'oid'});
    })->then(sub ($results) {
        $properties->{'members'} = _memberships($results);
        return query_checked_p($database, $SQL_DEPENDENCIES, delete $properties->{'oid'});
    })->then(sub ($results) {
        my $dependencies = $results->hashes->to_array;
        for my $row (@{$dependencies}) {
            $row->{$_} += 0 for qw(owned privileges);
            $row->{'is_current'} = $row->{'is_current'} ? \1 : \0;

            # Counted, but not named: the objects keep the role from being dropped
            $row->{'database'} = undef if $row->{'database'} ne q{} && !$visible->({'dbname' => $row->{'database'}});
        }
        $properties->{'dependencies'} = $dependencies;
        return $properties;
    });
}

# Choices for the dialogs
sub options_p ($class, $database, $query, $visible) {
    return query_checked_p($database, q{SELECT pg_catalog.current_setting('server_version_num')::int AS version, current_user AS current})
        ->then(sub ($results) {
        my $row = $results->hash;
        return {'server_version_num' => $row->{'version'} + 0, 'current_role' => $row->{'current'}};
        });
}

# SCRAM-SHA-256 verifier of a password as PostgreSQL stores it
# (RFC 5802/7677; passwords are used as is, so only for ASCII passwords,
# for which SASLprep changes nothing)
sub scram_verifier ($class, $password, $salt = random_bytes($SCRAM_SALT_BYTES)) {
    my $salted     = pbkdf2($password, $salt, $SCRAM_ITERATIONS, 'SHA256', 32);
    my $stored_key = sha256(hmac('SHA256', $salted, 'Client Key'));
    my $server_key = hmac('SHA256', $salted, 'Server Key');
    return sprintf 'SCRAM-SHA-256$%d:%s$%s:%s', $SCRAM_ITERATIONS, map { encode_base64($_, '') } $salt, $stored_key, $server_key;
}

# WITH options of CREATE (all given) or ALTER ROLE (changed ones)
sub _options ($dbh, $values, $creating) {
    my @options;
    for my $attribute (@ATTRIBUTES) {
        my ($field, $keyword, $negated) = @{$attribute};
        next if !exists $values->{$field} || ($creating && !defined $values->{$field});
        push @options, check_bool($field, $values->{$field}) ? $keyword : $negated;
    }
    if (exists $values->{'connection_limit'} && (!$creating || _given($values->{'connection_limit'}))) {
        push @options, 'CONNECTION LIMIT ' .
            (_given($values->{'connection_limit'}) ? check_int('connection_limit', $values->{'connection_limit'}, -1, 1_000_000) : -1);
    }
    if (exists $values->{'valid_until'} && (!$creating || _given($values->{'valid_until'}))) {
        push @options, 'VALID UNTIL ' .
            $dbh->quote(_given($values->{'valid_until'}) ? _check_timestamp('valid_until', $values->{'valid_until'}) : 'infinity');
    }
    if (exists $values->{'password'} && (!$creating || _given($values->{'password'}))) {
        push @options, 'PASSWORD ' . (_given($values->{'password'}) ? $dbh->quote(_password($values->{'password'})) : 'NULL');
    }
    return @options;
}

# What PostgreSQL gets as password: a SCRAM verifier given by the client,
# one computed here for ASCII passwords, other passwords as they are
# (PostgreSQL applies SASLprep itself)
sub _password ($password) {
    invalid('password', 'must be text')                                           if ref $password;
    invalid('password', "must not be longer than $MAX_PASSWORD_CHARS characters") if length $password > $MAX_PASSWORD_CHARS;
    invalid('password', 'contains control characters')    if $password =~ m/[\x00-\x1f\x7f]/x;
    return $password                                      if $password =~ $VERIFIER;
    invalid('password', 'must not look like an MD5 hash') if $password =~ m/\Amd5[0-9a-f]{32}\z/x;
    return $password =~ m/[^\x20-\x7e]/x ? $password : __PACKAGE__->scram_verifier(encode('UTF-8', $password));
}

# Dates and times such as 2030-12-31, 2030-12-31 23:59:59+01, or infinity
sub _check_timestamp ($field, $value) {
    invalid($field, 'must be a date and time (YYYY-MM-DD HH:MM)')
        if ref $value || $value !~ m/\A(?:infinity|$DATE$TIME?$ZONE?)\z/x;
    return $value;
}

sub _grant ($dbh, $member, $group, $prefix, $options) {
    return 'GRANT ' .
        $dbh->quote_identifier($group) .
        " TO $member" .
        (_flag("${prefix}admin_option", $options, 'admin_option') ? ' WITH ADMIN OPTION' : '');
}

# Boolean option; $key is the name in $options when it differs from the field name
sub _flag ($field, $options, $key = $field) {
    return _given($options->{$key}) && check_bool($field, $options->{$key});
}

sub _memberships ($results) {
    my $rows = $results->hashes->to_array;
    $_->{'admin_option'} = $_->{'admin_option'} ? \1 : \0 for @{$rows};
    return $rows;
}

sub _is_false ($value) {
    my $flag = eval { check_bool('value', $value) };
    return defined $flag && !$flag;
}

sub _given ($value) { return defined $value && (ref $value || $value ne ''); }

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Role - Create, change and drop roles and their memberships

=head1 DESCRIPTION

Passwords are never logged: L</redact> masks password literals in every
statement the controller shows or stores, and ASCII passwords only reach
PostgreSQL as SCRAM-SHA-256 verifier (L</scram_verifier>).

=cut

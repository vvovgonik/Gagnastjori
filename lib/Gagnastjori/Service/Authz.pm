package Gagnastjori::Service::Authz;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Mojo::Base -base;
use Mojo::Util                qw(encode);
use Exporter                  qw(import);
use Gagnastjori::Service::DDL qw(ddl_kinds);

our @EXPORT_OK = qw(decide);

has 'groups'; # Gagnastjori::Model::Groups

# Pseudo capability of routes every logged-in user may call (own account,
# logout, list of the server profiles)
our $AUTHENTICATED = 'authenticated';

# Capabilities, see docs/berechtigungskonzept.md section 4
my @CAPABILITIES = qw(
    app.admin
    tree.browse
    data.read data.write
    query.run query.history
    ddl.create ddl.alter ddl.drop ddl.action
    role.manage
    maintenance.view maintenance.run
    monitor.view monitor.cancel monitor.terminate monitor.repair
    serverlog.view serverlog.rotate
    terminal.use
    ai.use ai.sample_rows
);
my %IS_CAPABILITY = map { $_ => 1 } @CAPABILITIES;

# Levels of a scope, from the widest to the narrowest
my @LEVELS = qw(server_id dbname schema object);

# Narrowest scope a capability can be granted for (section 4.1; default
# "object"): the number of scope levels a rule may set
# Command line options and error names of the levels
my %LEVEL_OPTIONS = ('server_id' => 'server', 'dbname' => 'db', 'schema' => 'schema', 'object' => 'object');
my %LEVEL_ERRORS  = ('dbname'    => 'Database not found', 'schema' => 'Schema not found', 'object' => 'Object not found');

my %SCOPE_NAMES = ('global' => 0, 'server' => 1, 'database' => 2, 'schema' => 3, 'object' => 4);
my %NARROWEST   = (
    (map { $_ => 'global' } qw(app.admin query.history)),
    (
        map { $_ => 'server' }
            qw(role.manage monitor.view monitor.cancel monitor.terminate monitor.repair
            serverlog.view serverlog.rotate terminal.use)
    ),
    (map { $_ => 'database' } qw(query.run maintenance.view ai.use ai.sample_rows)),
);

sub capabilities ($class) { return @CAPABILITIES; }

# "global", "server", "database" or "object"
sub narrowest_scope ($class, $capability) { return $NARROWEST{$capability} // 'object'; }

# Error message if a rule for $capability must not have this scope
# ({server_id, dbname, schema, object, kind}), otherwise undef
sub scope_error ($class, $capability, $scope) {
    my @missing = grep { defined $scope->{$LEVELS[$_]} && !defined $scope->{$LEVELS[$_ - 1]} } 1 .. $#LEVELS;
    return "--$LEVEL_OPTIONS{$LEVELS[$missing[0]]} needs --$LEVEL_OPTIONS{$LEVELS[$missing[0] - 1]}" if @missing;
    return "$capability cannot be limited to an object kind (only ddl.*)"
        if defined $scope->{'kind'} && $capability !~ m/\Addl[.]/x;
    my $levels     = grep { defined $scope->{$_} } @LEVELS;
    my $scope_name = $class->narrowest_scope($capability);
    return if $levels <= $SCOPE_NAMES{$scope_name};
    return "$capability can only be granted per server: psql connects to other databases with \\c." .
        ' Restrict the databases with REVOKE CONNECT in PostgreSQL'
        if $capability eq 'terminal.use';
    return "$capability can only be granted globally" if $scope_name eq 'global';
    return "$capability can be granted per $scope_name at most";
}

# Scope {server_id, dbname, schema, object, kind} from command line options
# (server: name or id, looked up in $servers, Gagnastjori::Model::Servers);
# dies with a message for the user on errors
sub scope_from_options ($class, $servers, $options) {
    my %scope = ('dbname' => $options->{'db'}, map { $_ => $options->{$_} } qw(schema object kind));
    if (defined $options->{'server'}) {
        my $server = $servers->lookup($options->{'server'}) // die qq{Server "$options->{'server'}" not found\n};
        $scope{'server_id'} = $server->{'id'};
    }
    my @missing = grep { defined $scope{$LEVELS[$_]} && !defined $scope{$LEVELS[$_ - 1]} } 1 .. $#LEVELS;
    die "--$LEVEL_OPTIONS{$LEVELS[$missing[0]]} needs --$LEVEL_OPTIONS{$LEVELS[$missing[0] - 1]}\n" if @missing;
    if (defined $scope{'kind'}) {
        my @kinds = grep { $_ ne 'role' } ddl_kinds();
        die "Unknown object kind $scope{'kind'}; known: @kinds\n" if !grep { $_ eq $scope{'kind'} } @kinds;
    }
    return {map { $_ => $scope{$_} } grep { defined $scope{$_} } keys %scope};
}

# Error message for a rule {capability, effect, server_id, dbname, schema,
# object, kind} (admin API), undef if it is valid; whether the server
# profile exists is up to the caller
sub rule_error ($class, $rule) {
    return 'unknown capability'                   if !$class->is_capability($rule->{'capability'});
    return 'effect must be allow or deny'         if ($rule->{'effect'} // q{})                           !~ m/\A(?:allow|deny)\z/x;
    return 'server_id must be a positive integer' if defined $rule->{'server_id'} && $rule->{'server_id'} !~ m/\A[1-9]\d{0,9}\z/x;
    for my $level (qw(dbname schema object kind)) {
        my $value = $rule->{$level} // next;
        return "$level must be a name of 1 to 63 bytes" if ref $value || !length $value || length(encode('UTF-8', $value)) > 63;
    }
    if (defined $rule->{'kind'}) {
        my @kinds = grep { $_ ne 'role' } ddl_kinds();
        return "unknown object kind; known: @kinds" if !grep { $_ eq $rule->{'kind'} } @kinds;
    }
    return $class->scope_error($rule->{'capability'}, $rule);
}

sub is_capability ($class, $name) { return defined $name && $IS_CAPABILITY{$name} ? 1 : 0; }

# Rules that apply to a user (none for administrators, who bypass them)
sub rules ($self, $user) {
    return [] if !$user || $user->{'is_admin'};
    return $self->groups->rules_of_user($user->{'id'});
}

# Whether $user may use $capability on $target ({server_id, dbname, schema,
# object, kind}; missing parts = not object-specific). $rules: from rules(),
# fetched once per request.
sub allowed ($self, $user, $rules, $capability, $target = {}) {
    return 0 if !$user || $user->{'disabled'};
    return 1 if $user->{'is_admin'};
    return decide($rules, $capability, $target);
}

# Like allowed(), but also true if an allow rule exists for something inside
# the target (e.g. a database whose schema "sales" may be browsed)
sub allowed_within ($self, $user, $rules, $capability, $target = {}) {
    return 1 if $self->allowed($user, $rules, $capability, $target);
    return 0 if !$user || $user->{'disabled'};
    return _rule_below($rules, $capability, 'allow', $target) ? 1 : 0;
}

# Like allowed(), but only true if no deny rule exists for something inside
# the target either: for what takes the target as a whole (e.g. a copy of a
# database). A narrower allow rule within the denied part does not help.
sub allowed_throughout ($self, $user, $rules, $capability, $target = {}) {
    return 0 if !$self->allowed($user, $rules, $capability, $target);
    return 1 if $user->{'is_admin'};
    return _rule_below($rules, $capability, 'deny', $target) ? 0 : 1;
}

# First capability the user would gain if what is at $from were at $to (targets
# of its present and its new name or place), on it or on something in it; undef
# if none.
sub gained ($self, $user, $rules, $from, $to) {
    return if !$user || $user->{'is_admin'};
    my @inner = grep { !defined $from->{$_} && !defined $to->{$_} } @LEVELS;
    for my $capability (@CAPABILITIES) {
        my @rules  = grep { $_->{'capability'} eq $capability } @{$rules};
        my %kinds  = map  { ($_->{'kind'} // q{}) => 1 } @rules, $from;
        my @inside = _places_inside(\@rules, @inner);
        for my $kind (keys %kinds) {
            for my $place (@inside) {
                my ($before, $after) = map { decide(\@rules, $capability, {%{$_}, %{$place}, 'kind' => $kind}) } $from, $to;
                return $capability if $after && !$before;
            }
        }
    }
    return;
}

# Whether the user may see the target in the object tree (section 5.2: what
# cannot be seen cannot be used in any other way either)
sub visible ($self, $user, $rules, $target) {
    return $self->allowed_within($user, $rules, 'tree.browse', $target);
}

# Error ("Database not found", "Schema not found", "Object not found") for
# the widest level of the target the user may not see, undef if visible
sub hidden ($self, $user, $rules, $target) {
    my %path = ('server_id' => $target->{'server_id'});
    for my $level (qw(dbname schema object)) {
        last if !defined $target->{$level};
        $path{$level} = $target->{$level};
        return $LEVEL_ERRORS{$level} if !$self->visible($user, $rules, \%path);
    }
    return;
}

# Effective capabilities on a server profile for the user interface:
#   { server => [capabilities on the server itself],
#     databases => { name => [capabilities within the database] } }
# Only the visible ones of the given databases are listed.
sub effective ($self, $user, $rules, $server_id, $dbnames = []) {
    my %databases;
    for my $dbname (@{$dbnames}) {
        my %target = ('server_id' => $server_id, 'dbname' => $dbname);
        next if !$self->visible($user, $rules, \%target);
        $databases{$dbname} = [grep { $self->allowed_within($user, $rules, $_, \%target) } @CAPABILITIES];
    }
    my %server = ('server_id' => $server_id);
    return {'server' => [grep { $self->allowed($user, $rules, $_, \%server) } @CAPABILITIES], 'databases' => \%databases};
}

# Capabilities the user has anywhere (for the user interface, which hides
# what cannot be used at all; the API decides per object)
sub available ($self, $user, $rules) {
    return []              if !$user || $user->{'disabled'};
    return [@CAPABILITIES] if $user->{'is_admin'};
    my %allowed = map { $_->{'capability'} => 1 } grep { $_->{'effect'} eq 'allow' } @{$rules};

    # A capability denied globally without narrower allows is not available
    return [grep { $allowed{$_} && !_denied_everywhere($rules, $_) } @CAPABILITIES];
}

# The most specific rule covering the target wins, deny wins between equally
# specific rules, no rule means no right.
sub decide ($rules, $capability, $target = {}) {
    my ($best, $effect) = (-1, 'deny');
    for my $rule (@{$rules}) {
        next if $rule->{'capability'} ne $capability;
        my $specificity = _specificity($rule, $target) // next;
        if ($specificity > $best) {
            ($best, $effect) = ($specificity, $rule->{'effect'});
        } elsif ($specificity == $best && $rule->{'effect'} eq 'deny') {
            $effect = 'deny';
        }
    }
    return $best >= 0 && $effect eq 'allow' ? 1 : 0;
}

# undef if the rule does not cover the target, otherwise how specific it is:
# two points per scope level, one for the object kind
sub _specificity ($rule, $target) {
    my $depth = 0;
    for my $level (@LEVELS) {
        my $want = $rule->{$level};
        last if !defined $want;
        my $have = $target->{$level};
        return if !defined $have || !_matches($level, $want, $have);
        $depth++;
    }
    my $specificity = $depth * 2;
    if (defined $rule->{'kind'}) {
        return if ($target->{'kind'} // q{}) ne $rule->{'kind'};
        $specificity++;
    }
    return $specificity;
}

# Names match exactly (case-sensitive like PostgreSQL identifiers) or by a
# prefix ending in "*"
sub _matches ($level, $want, $have) {
    return $want == $have                                              if $level eq 'server_id';
    return substr($have, 0, length($want) - 1) eq substr($want, 0, -1) if $want =~ m/\*\z/x;
    return $want eq $have;
}

# A rule for the capability with this effect that is narrower than the target
# and lies inside it
sub _rule_below ($rules, $capability, $effect, $target) {
    my @path = grep { defined $target->{$_} } @LEVELS;
    return 0 if @path == @LEVELS;
    my $next = $LEVELS[scalar @path];
    for my $rule (@{$rules}) {
        next     if $rule->{'capability'} ne $capability || $rule->{'effect'} ne $effect || !defined $rule->{$next};
        return 1 if !grep { !defined $rule->{$_} || !_matches($_, $rule->{$_}, $target->{$_}) } @path;
    }
    return 0;
}

# Places on these levels (the target itself, what is in it, ...) that stand for
# all there can be. The names that exist are not known here, but to the rules
# only these differ: the names they mention, one name per prefix (a name
# matches all shorter prefixes of its longest one too) and any other name.
sub _places_inside ($rules, @levels) {
    my $level  = shift @levels // return {};
    my %names  = ("\0" => 1, map { (s/[*]\z/\0/rx => 1) } map { $_->{$level} // () } @{$rules});
    my @places = ({});
    for my $name (keys %names) {
        my @matching = grep { defined $_->{$level} && _matches($level, $_->{$level}, $name) } @{$rules};
        push @places, map { +{$level => $name, %{$_}} } _places_inside(\@matching, @levels);
    }
    return @places;
}

sub _denied_everywhere ($rules, $capability) {
    my @rules        = grep { $_->{'capability'} eq $capability } @{$rules};
    my $global_deny  = grep { $_->{'effect'} eq 'deny'  && !defined $_->{'server_id'} && !defined $_->{'kind'} } @rules;
    my $narrow_allow = grep { $_->{'effect'} eq 'allow' && (defined $_->{'server_id'} || defined $_->{'kind'}) } @rules;
    return $global_deny && !$narrow_allow;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::Authz - Permissions of the application users

=head1 SYNOPSIS

  my $rules = $authz->rules($user);
  $authz->allowed($user, $rules, 'maintenance.run', {server_id => 3, dbname => 'shop'});

=head1 DESCRIPTION

Users get capabilities (C<terminal.use>, C<maintenance.run>, ...) through
the rules of their groups. A rule allows or denies one capability globally or
for a scope: server, database, schema, object (each level only below the
previous one) and optionally an object kind. For a request the most specific
covering rule wins; between equally specific rules deny wins; without a
covering rule the request is denied. Administrators bypass the rules,
disabled users have no rights at all.

These rights only narrow down what the PostgreSQL role of a server profile
may do, they never extend it. See F<docs/berechtigungskonzept.md>.

=cut

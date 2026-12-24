package Gagnastjori::Service::DDL::Database;

# SPDX-FileCopyrightText: 2026 vvovgonik Softwareentwicklung
# SPDX-License-Identifier: AGPL-3.0-or-later
use v5.40;
use utf8;
use feature 'signatures';

use Gagnastjori::Exception;
use Gagnastjori::Service::DDL::Util
    qw(check_name check_optional_name check_comment check_int check_bool check_choice check_locale literal invalid);
use Gagnastjori::Service::PgResults qw(query_checked_p);

# Databases: CREATE / ALTER / DROP DATABASE and COMMENT ON DATABASE.
# Server level: statements run on the connection to the maintenance
# database, one by one (CREATE/DROP DATABASE cannot run in a transaction).
# Target: { "name": "..." }

# Server encodings (PostgreSQL docs, "Character Set Support")
my @ENCODINGS = qw(
    UTF8 SQL_ASCII EUC_CN EUC_JP EUC_JIS_2004 EUC_KR EUC_TW ISO_8859_5 ISO_8859_6 ISO_8859_7 ISO_8859_8
    KOI8R KOI8U LATIN1 LATIN2 LATIN3 LATIN4 LATIN5 LATIN6 LATIN7 LATIN8 LATIN9 LATIN10 MULE_INTERNAL
    WIN866 WIN874 WIN1250 WIN1251 WIN1252 WIN1253 WIN1254 WIN1255 WIN1256 WIN1257 WIN1258
);
my @PROVIDERS = qw(libc icu);

# On every server: named to everyone and free to use as template
my %STANDARD_TEMPLATE = map { $_ => 1 } qw(template0 template1);

my $SQL_PROPERTIES = <<~'SQL';
  SELECT d.datname AS name,
         pg_catalog.pg_get_userbyid(d.datdba) AS owner,
         pg_catalog.pg_encoding_to_char(d.encoding) AS encoding,
         d.datcollate AS lc_collate,
         d.datctype AS lc_ctype,
         -- datlocprovider exists since PostgreSQL 15
         CASE pg_catalog.to_jsonb(d) ->> 'datlocprovider' WHEN 'i' THEN 'icu' WHEN 'b' THEN 'builtin' ELSE 'libc' END
           AS locale_provider,
         t.spcname AS tablespace,
         d.datconnlimit AS connection_limit,
         d.datallowconn AS allow_connections,
         d.datistemplate AS is_template,
         pg_catalog.shobj_description(d.oid, 'pg_database') AS comment,
         CASE WHEN pg_catalog.has_database_privilege(d.datname, 'CONNECT')
              THEN pg_catalog.pg_database_size(d.oid) END AS size_bytes,
         (SELECT count(*) FROM pg_catalog.pg_stat_activity a
           WHERE a.datid = d.oid AND a.pid <> pg_catalog.pg_backend_pid()) AS connections,
         d.datname = pg_catalog.current_database() AS is_current
    FROM pg_catalog.pg_database d
    LEFT JOIN pg_catalog.pg_tablespace t ON t.oid = d.dattablespace
   WHERE d.datname = $1
  SQL

my $SQL_OPTIONS = <<~'SQL';
  SELECT (SELECT array_agg(datname ORDER BY datname) FROM pg_catalog.pg_database WHERE datistemplate) AS templates,
         (SELECT array_agg(spcname ORDER BY spcname) FROM pg_catalog.pg_tablespace) AS tablespaces,
         (SELECT array_agg(DISTINCT collcollate ORDER BY collcollate) FROM pg_catalog.pg_collation
           WHERE collprovider = 'c' AND collcollate IS NOT NULL AND collencoding IN (-1, pg_catalog.pg_char_to_encoding('UTF8'))) AS locales,
         pg_catalog.current_setting('server_version_num')::int AS server_version_num,
         (SELECT pg_catalog.pg_encoding_to_char(encoding) FROM pg_catalog.pg_database WHERE datname = 'template1') AS default_encoding,
         (SELECT datcollate FROM pg_catalog.pg_database WHERE datname = 'template1') AS default_locale
  SQL

sub transactional ($class, $request = undef) { return 0; }

sub level ($class) { return 'server'; }

sub label ($class, $target) { return $target->{'name'} // ''; }

# The template of a new database, which is copied as a whole (a malformed one
# is refused by create)
sub references ($class, $action, $input, $target) {
    my $template = $input->{'template'} // q{};
    return if $action ne 'create' || ref $template || $template eq q{} || $STANDARD_TEMPLATE{$template};
    return {'name' => $template, 'type' => 'database'};
}

# { name, owner?, template?, encoding?, locale_provider?, lc_collate?, lc_ctype?,
#   icu_locale?, tablespace?, connection_limit?, comment? }
sub create ($class, $dbh, $values) {
    my $name = check_name('name', $values->{'name'});
    my @options;
    if (defined(my $owner = check_optional_name('owner', $values->{'owner'}))) {
        push @options, 'OWNER = ' . $dbh->quote_identifier($owner);
    }
    if (defined(my $template = check_optional_name('template', $values->{'template'}))) {
        push @options, 'TEMPLATE = ' . $dbh->quote_identifier($template);
    }
    if (_given($values->{'encoding'})) {
        push @options, 'ENCODING = ' . $dbh->quote(check_choice('encoding', $values->{'encoding'}, @ENCODINGS));
    }
    my $provider = _given($values->{'locale_provider'}) ? check_choice('locale_provider', $values->{'locale_provider'}, @PROVIDERS) : undef;
    push @options, "LOCALE_PROVIDER = $provider" if defined $provider;
    for my $field (qw(lc_collate lc_ctype)) {
        push @options, uc($field) . ' = ' . $dbh->quote(check_locale($field, $values->{$field})) if _given($values->{$field});
    }
    if (_given($values->{'icu_locale'})) {
        invalid('icu_locale', 'requires the locale provider icu') if ($provider // '') ne 'icu';
        push @options, 'ICU_LOCALE = ' . $dbh->quote(check_locale('icu_locale', $values->{'icu_locale'}));
    }
    invalid('icu_locale', 'is required for the locale provider icu') if ($provider // '') eq 'icu' && !_given($values->{'icu_locale'});
    if (defined(my $tablespace = check_optional_name('tablespace', $values->{'tablespace'}))) {
        push @options, 'TABLESPACE = ' . $dbh->quote_identifier($tablespace);
    }
    if (_given($values->{'connection_limit'})) {
        push @options, 'CONNECTION LIMIT = ' . check_int('connection_limit', $values->{'connection_limit'}, -1, 1_000_000);
    }
    my $comment = check_comment('comment', $values->{'comment'});

    my $quoted = $dbh->quote_identifier($name);
    my @sql    = ("CREATE DATABASE $quoted" . (@options ? ' WITH ' . join(' ', @options) : ''));
    push @sql, "COMMENT ON DATABASE $quoted IS " . $dbh->quote($comment) if defined $comment && $comment ne '';
    return @sql;
}

# changes: { name?, owner?, connection_limit?, allow_connections?, is_template?, tablespace?, comment? }
sub alter ($class, $dbh, $target, $changes) {
    my $name   = $class->_existing($dbh, $target, exists $changes->{'name'} || exists $changes->{'tablespace'});
    my $quoted = $dbh->quote_identifier($name);
    my (@sql, @with);

    if (exists $changes->{'owner'}) {
        push @sql, "ALTER DATABASE $quoted OWNER TO " . $dbh->quote_identifier(check_name('owner', $changes->{'owner'}));
    }
    if (exists $changes->{'allow_connections'}) {
        push @with, 'ALLOW_CONNECTIONS ' . (check_bool('allow_connections', $changes->{'allow_connections'}) ? 'true' : 'false');
    }
    if (exists $changes->{'connection_limit'}) {
        push @with, 'CONNECTION LIMIT ' . check_int('connection_limit', $changes->{'connection_limit'} // -1, -1, 1_000_000);
    }
    if (exists $changes->{'is_template'}) {
        push @with, 'IS_TEMPLATE ' . (check_bool('is_template', $changes->{'is_template'}) ? 'true' : 'false');
    }
    push @sql, "ALTER DATABASE $quoted WITH " . join(' ', @with) if @with;
    if (exists $changes->{'tablespace'}) {
        push @sql, "ALTER DATABASE $quoted SET TABLESPACE " . $dbh->quote_identifier(check_name('tablespace', $changes->{'tablespace'}));
    }
    if (exists $changes->{'comment'}) {
        my $comment = check_comment('comment', $changes->{'comment'});
        $comment = undef if defined $comment && $comment eq '';
        push @sql, "COMMENT ON DATABASE $quoted IS " . literal($dbh, $comment);
    }
    if (exists $changes->{'name'}) {
        my $new_name = check_name('name', $changes->{'name'});
        push @sql, "ALTER DATABASE $quoted RENAME TO " . $dbh->quote_identifier($new_name) if $new_name ne $name;
    }
    Gagnastjori::Exception->throw(422, 'Nothing to change') if !@sql;
    return @sql;
}

# options: { force: bool } - WITH (FORCE) terminates other connections first
sub drop ($class, $dbh, $target, $options) {
    my $name = $class->_existing($dbh, $target, 1);
    return ('DROP DATABASE ' . $dbh->quote_identifier($name) . ($options->{'force'} ? ' WITH (FORCE)' : ''));
}

# Before renaming, moving or dropping: close this user's own pooled
# connections to the database, PostgreSQL refuses while they exist.
sub prepare ($class, $context, $action, $target, $input) {
    my $releases = $action eq 'drop' || ($action eq 'alter' && (exists $input->{'name'} || exists $input->{'tablespace'}));
    $context->{'connmgr'}->release_database($context->{'user_id'}, $context->{'server_id'}, $target->{'name'}) if $releases;
    return;
}

sub properties_p ($class, $database, $target, $visible) {
    my $name = check_name('name', $target->{'name'});
    return query_checked_p($database, $SQL_PROPERTIES, $name)->then(sub ($results) {
        my $row = $results->hash or
            Gagnastjori::Exception->throw(404, 'Database not found', 'detail' => qq{"$name" does not exist});
        $row->{$_} = $row->{$_}         ? \1             : \0    for qw(allow_connections is_template is_current);
        $row->{$_} = defined $row->{$_} ? $row->{$_} + 0 : undef for qw(connection_limit size_bytes connections);
        return $row;
    });
}

# Choices for the create dialog
sub options_p ($class, $database, $query, $visible) {
    return query_checked_p($database, $SQL_OPTIONS)->then(sub ($results) {
        my $row = $results->hash;
        return {
            'templates'          => [grep { $STANDARD_TEMPLATE{$_} || $visible->({'dbname' => $_}) } @{$row->{'templates'} // []}],
            'tablespaces'        => $row->{'tablespaces'} // [],
            'locales'            => [_unique('C', 'POSIX', @{$row->{'locales'} // []})],
            'encodings'          => [@ENCODINGS],
            'locale_providers'   => [@PROVIDERS],
            'server_version_num' => $row->{'server_version_num'} + 0,
            'default_encoding'   => $row->{'default_encoding'},
            'default_locale'     => $row->{'default_locale'},
        };
    });
}

# The database the statements run on (maintenance database) cannot be
# renamed, moved or dropped through this connection.
sub _existing ($class, $dbh, $target, $not_current) {
    my $name = check_name('name', ref $target eq 'HASH' ? $target->{'name'} : undef);
    Gagnastjori::Exception->throw(
        422, 'The maintenance database cannot be renamed, moved or dropped',
        'detail' => qq{Gagnastjori is connected to "$name"; change the maintenance database of the server first},
    ) if $not_current && $name eq ($dbh->{'pg_db'} // '');
    return $name;
}

sub _given ($value) { return defined $value && (ref $value || $value ne ''); }

sub _unique (@values) {
    my %seen;
    return grep { !$seen{$_}++ } @values;
}

1;

__END__

=encoding utf8

=head1 NAME

Gagnastjori::Service::DDL::Database - Create, change and drop databases

=cut

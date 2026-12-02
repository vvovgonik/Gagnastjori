requires 'perl', 'v5.40.0';

requires 'Mojolicious',  '9.34';
requires 'Mojo::Pg',     '4.27';
requires 'DBD::Pg',      '3.16';
requires 'Mojo::SQLite', '3.009';
requires 'CryptX',       '0.080';
requires 'YAML::XS',     '0.88';
requires 'Crypt::Argon2', '0.019';
requires 'Term::ReadKey', '2.38';
requires 'Locale::PO',    '0.27';
requires 'IO::Pty',       '1.12';
requires 'List::MoreUtils';

on 'test' => sub {
  requires 'Test::More', '1.302';
};

on 'develop' => sub {
  requires 'Perl::Critic',       '1.152';
  requires 'Test::Perl::Critic', '1.04';
};

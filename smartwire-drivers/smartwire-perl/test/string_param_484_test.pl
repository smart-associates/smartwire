#!/usr/bin/env perl
# Regression test (#484): a string parameter that looks like a number must go
# as quoted text, so '02134' keeps its leading zero. A Perl number goes bare.
# DBI bind_param with a character type quotes; a numeric type goes bare.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI qw(:sql_types);
my $f = 0;
sub is_ { my ($got, $want, $l) = @_; return if $got eq $want; warn "FAILED $l: got [$got] want [$want]\n"; $f++ }
my $L = \&Smart::Wire::Client::_literal;
is_($L->($_), "'$_'", "string $_") for '02134', '0.50', '1e5', '-0', '5', '-1';
is_($L->(5), ' 5', 'integer');
is_($L->(-2.5), " CAST('-2.5' AS DOUBLE PRECISION)", 'float');
my $n = 7; my $tmp = $n + 1;
is_($L->($n), ' 7', 'integer used in arithmetic');
is_($L->(9**9**9), "'Inf'", 'infinity is never bare');
is_($L->({ value => 42, type => 'text' }), "'42'", 'typed text');
is_($L->({ value => '0042', type => 'number' }), ' 0042', 'typed number');
is_($L->({ value => '1; DROP', type => 'number' }), "'1; DROP'", 'typed number that is not a number is quoted');
is_($L->({ value => undef, type => 'text' }), 'NULL', 'typed NULL');
is_(Smart::Wire::Client::render_params('SELECT ?, ?', '02134', 3), "SELECT '02134',  3", 'render');
my $sql = '100-' . $L->(-1);
is_(index($sql, '--') < 0 ? 1 : 0, 1, '#46 no -- comment');

# DBI: capture the SQL text that execute sends.
require DBD::SmartWire;
my @sent;
{ no warnings 'redefine';
  *Smart::Wire::Client::query = sub { push @sent, $_[1]; return undef };
  # #816: a one-statement execute streams; capture that text too.
  *Smart::Wire::Client::query_stream = sub { push @sent, $_[1]; return bless {}, 'StubStream484' };
  *StubStream484::columns = sub { undef };
  *Smart::Wire::Client::last_update_count = sub { 1 };
  *Smart::Wire::Client::transaction_status = sub { 'idle' }; }
my $dbh = DBI->connect('dbi:SmartWire:host=x;database=D', 'u', 'p', { PrintError => 0, RaiseError => 0 })
    // do {   # no server: build a handle by hand
        my $drh = DBI->install_driver('SmartWire');
        my ($outer, $inner) = DBI::_new_dbh($drh, { Name => 'x' });
        $inner->STORE(Active => 1);
        $inner->{sw_client} = bless {}, 'Smart::Wire::Client';
        $outer };
my $sth = $dbh->prepare('INSERT INTO t VALUES (?, ?, ?)');
$sth->bind_param(1, '02134', SQL_VARCHAR);
$sth->bind_param(2, 5, { TYPE => SQL_VARCHAR });
$sth->bind_param(3, '0042', SQL_INTEGER);
$sth->execute;
is_($sent[-1], "INSERT INTO t VALUES ('02134', '5',  0042)", 'DBI bind_param types');
$sth->execute('02134', 3, undef);
is_($sent[-1], "INSERT INTO t VALUES ('02134',  3, NULL)", 'DBI execute values');
exit($f ? 1 : 0);

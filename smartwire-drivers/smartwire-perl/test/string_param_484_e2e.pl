#!/usr/bin/env perl
# Live #484: string parameters that look like numbers keep their text; Perl
# numbers and quoted numbers still work where NPS needs a number. It creates
# SW484_PL_T and drops it.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. perl string_param_484_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI qw(:sql_types);

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $user && defined $pass;
my ($passed, $failed) = (0, 0);
sub check { my ($ok, $l) = @_; if ($ok) { $passed++; print "  ok $l\n" } else { $failed++; print "  FAIL $l\n" } }

for my $i (0 .. $#hosts) {
    printf "host %d:\n", $i + 1;
    my $c = Smart::Wire::Client->connect(host => $hosts[$i], database => $db, user => $user, password => $pass);
    eval { $c->query('DROP TABLE SW484_PL_T') };
    $c->query('CREATE TABLE SW484_PL_T (K INTEGER, Z VARCHAR(10), N NUMERIC(10,2)) DISTRIBUTE ON RANDOM');
    my @v = ('02134', '0.50', '1e5', '-0');
    $c->query_params('INSERT INTO SW484_PL_T VALUES (?, ?, ?)', $_ + 1, $v[$_], '1.25') for 0 .. $#v;
    my $dbh = DBI->connect("dbi:SmartWire:host=$hosts[$i];database=$db", $user, $pass, { RaiseError => 1, PrintError => 0 });
    my $sth = $dbh->prepare('INSERT INTO SW484_PL_T VALUES (?, ?, ?)');
    $sth->bind_param(1, '5', SQL_INTEGER);
    $sth->bind_param(2, '007', SQL_VARCHAR);
    $sth->bind_param(3, 2.5);
    $sth->execute;
    my $rows = $c->query('SELECT K, Z, N FROM SW484_PL_T ORDER BY K')->{rows};
    check(join('|', map { $_->[1] } @$rows) eq '02134|0.50|1e5|-0|007', 'varchar values kept: ' . join('|', map { $_->[1] } @$rows));
    check(join('|', map { $_->[2] } @$rows) eq '1.25|1.25|1.25|1.25|2.50', 'numeric column from quoted and bare numbers');
    my $r = $c->query_params('SELECT COUNT(*) FROM SW484_PL_T WHERE K > ? AND K < ?', '1', 5)->{rows}[0][0];
    check($r == 3, "quoted number in a comparison: $r");
    $r = $c->query_params('SELECT ? + 1', '41')->{rows}[0][0];
    check($r == 42, "quoted number in arithmetic: $r");
    $r = $dbh->selectrow_array('SELECT Z FROM SW484_PL_T WHERE Z = ?', undef, '02134');
    check(defined $r && $r eq '02134', 'DBI execute with a string value');
    $c->query('DROP TABLE SW484_PL_T');
    $dbh->disconnect; $c->disconnect;
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

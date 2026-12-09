#!/usr/bin/env perl
# Live #533: DOUBLE PRECISION reads back with all digits, and a bound Perl
# double keeps all digits. It creates SW533_PL_T and drops it.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. perl double_533_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $user && defined $pass;
my ($passed, $failed) = (0, 0);
sub check { my ($ok, $l) = @_; if ($ok) { $passed++; print "  ok $l\n" } else { $failed++; print "  FAIL $l\n" } }
for my $i (0 .. $#hosts) {
    printf "host %d:\n", $i + 1;
    my $d = DBI->connect("dbi:SmartWire:host=$hosts[$i];database=$db", $user, $pass, { RaiseError => 1, PrintError => 0 });
    eval { $d->do('DROP TABLE SW533_PL_T') };
    $d->do('CREATE TABLE SW533_PL_T (K INT, D8 DOUBLE PRECISION) DISTRIBUTE ON RANDOM');
    $d->do("INSERT INTO SW533_PL_T VALUES (1, CAST('1.0000000000000002' AS DOUBLE PRECISION))");
    $d->do("INSERT INTO SW533_PL_T VALUES (2, CAST('123456789012345.6' AS DOUBLE PRECISION))");
    $d->do('INSERT INTO SW533_PL_T VALUES (3, ?)', undef, 0.1 + 0.2);
    my $r = $d->selectcol_arrayref('SELECT D8 FROM SW533_PL_T ORDER BY K');
    check("@$r" eq '1.0000000000000002 123456789012345.6 0.30000000000000004', "read back: @$r");
    my $n = $d->selectrow_array('SELECT COUNT(*) FROM SW533_PL_T WHERE D8 = ?', undef, 0.1 + 0.2);
    check($n == 1, "bound double matches exactly: $n");
    $d->do('DROP TABLE SW533_PL_T');
    $d->disconnect;
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

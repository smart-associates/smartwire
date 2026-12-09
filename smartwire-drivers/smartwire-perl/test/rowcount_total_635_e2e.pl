#!/usr/bin/env perl
# Live #635: $c->do and DBI do of a multi-statement text give the total.
# It creates SW635_PL_T and drops it.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. perl rowcount_total_635_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use Smart::Wire::Client;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $user && defined $pass;
my $failed = 0;
sub check { my ($ok, $l) = @_; $failed++ unless $ok; print $ok ? "  ok   $l\n" : "  FAIL $l\n" }
my $text = 'INSERT INTO SW635_PL_T SELECT 1,0 UNION ALL SELECT 2,0 UNION ALL SELECT 3,0; '
         . 'UPDATE SW635_PL_T SET v=9 WHERE id<3; SELECT 1';
for my $i (0 .. $#hosts) {
    printf "host %d:\n", $i + 1;
    my $c = Smart::Wire::Client->connect(host => $hosts[$i], database => $db, user => $user, password => $pass);
    $c->do('DROP TABLE SW635_PL_T IF EXISTS');
    $c->do('CREATE TABLE SW635_PL_T (id INT, v INT) DISTRIBUTE ON (id)');
    check($c->do($text) == 5, 'Client do: insert 3 + update 2 + select = 5');
    $c->do('DELETE FROM SW635_PL_T');
    my $d = DBI->connect("dbi:SmartWire:host=$hosts[$i];database=$db", $user, $pass, { RaiseError => 1, PrintError => 0 });
    check($d->do($text) == 5, 'DBI do: insert 3 + update 2 + select = 5');
    $c->do('DROP TABLE SW635_PL_T IF EXISTS');
    $d->disconnect;
}
exit($failed ? 1 : 0);

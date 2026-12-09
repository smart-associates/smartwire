#!/usr/bin/env perl
# Live #666: no-FROM BOOLEAN and VARBINARY equal the table path. Creates
# SW666_PL_T and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. perl text_row_types_666_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;

my @hosts = split /,/, $ENV{SMARTWIRE_TEST_HOSTS} // '';
my ($user, $pw, $db) = ($ENV{SMARTWIRE_TEST_USER}, $ENV{SMARTWIRE_TEST_PASSWORD}, $ENV{SMARTWIRE_TEST_DB} // 'SWTEST');
unless (@hosts && defined $user && defined $pw) { print "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"; exit 2 }
my $fails = 0;
my $i = 0;
for my $h (@hosts) {
    $i++;
    my $c = Smart::Wire::Client->connect(host => $h, database => $db, user => $user, password => $pw);
    eval {
        $c->do('DROP TABLE SW666_PL_T IF EXISTS');
        $c->do('CREATE TABLE SW666_PL_T (b boolean, vb varbinary(8)) DISTRIBUTE ON RANDOM');
        $c->do("INSERT INTO SW666_PL_T VALUES (true, hex_to_binary('00ff')::varbinary(8))");
        my $t = $c->query('SELECT b, vb FROM SW666_PL_T')->{rows}[0];
        my $n = $c->query("SELECT true, hex_to_binary('00ff')::varbinary(8)")->{rows}[0];
        my $ok = $t->[0] eq $n->[0] && $t->[1] eq $n->[1] && $n->[0] eq 'true' && $n->[1] eq "\x00\xff";
        $fails++ unless $ok;
        printf "%s host%d: table=%s,%s nofrom=%s,%s\n", $ok ? 'ok  ' : 'FAIL', $i, $t->[0], unpack('H*', $t->[1]), $n->[0], unpack('H*', $n->[1]);
        1;
    } or do { $fails++; print "FAIL host$i: $@" };
    eval { $c->do('DROP TABLE SW666_PL_T IF EXISTS') };
    eval { $c->disconnect };
}
exit($fails ? 1 : 0);

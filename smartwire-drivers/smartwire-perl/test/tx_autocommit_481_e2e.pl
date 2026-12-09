#!/usr/bin/env perl
# Live #481: DBI AutoCommit=0 and begin_work. A second session counts the
# rows. Short statements only. It creates SW481_PL_T and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. perl tx_autocommit_481_e2e.pl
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
    my $dsn = "dbi:SmartWire:host=$hosts[$i];database=$db";
    my %a = (RaiseError => 0, PrintError => 0, Warn => 0);
    my $o = DBI->connect($dsn, $user, $pass, \%a) or die $DBI::errstr;
    $o->do('DROP TABLE SW481_PL_T');
    $o->do('CREATE TABLE SW481_PL_T (A INTEGER) DISTRIBUTE ON RANDOM') or die $o->errstr;
    my $count = sub { scalar $o->selectrow_array('SELECT COUNT(*) FROM SW481_PL_T') };

    my $d = DBI->connect($dsn, $user, $pass, \%a) or die $DBI::errstr;
    check($d->begin_work, 'begin_work');
    $d->do('INSERT INTO SW481_PL_T VALUES (1)');
    check($count->() == 0, 'second session sees 0 rows before commit');
    check($d->rollback, 'rollback');
    check($count->() == 0, 'second session sees 0 rows after rollback');
    $d->begin_work; $d->do('INSERT INTO SW481_PL_T VALUES (2)');
    check($d->commit, 'commit');
    check($count->() == 1, 'second session sees 1 row after commit');
    $d->disconnect;

    my $e = DBI->connect($dsn, $user, $pass, { %a, AutoCommit => 0 }) or die $DBI::errstr;
    check(!$e->{AutoCommit}, 'connect AutoCommit => 0');
    $e->do('INSERT INTO SW481_PL_T VALUES (3)');
    check($count->() == 1, 'AutoCommit=0: insert not visible before commit');
    $e->commit;
    check($count->() == 2, 'AutoCommit=0: insert visible after commit');
    $e->do('INSERT INTO SW481_PL_T VALUES (4)');
    check(!$e->do('SELECT * FROM SW481_PL_NOSUCH'), 'failing statement fails');
    check(!$e->do('INSERT INTO SW481_PL_T VALUES (5)') && ($e->state // '') eq '25P02', 'next statement 25P02: ' . ($e->errstr // ''));
    check(!$e->commit && ($e->state // '') eq '40000', 'commit 40000: ' . ($e->errstr // ''));
    check($count->() == 2, 'failed transaction left no rows');
    $e->disconnect;
    $o->do('DROP TABLE SW481_PL_T');
    $o->disconnect;
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

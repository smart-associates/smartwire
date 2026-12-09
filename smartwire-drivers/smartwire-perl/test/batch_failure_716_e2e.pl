#!/usr/bin/env perl
# Live #716: a batch (DBI execute_array) that fails at set 3 must tell the
# caller how many sets ran and whether they are committed. A second session
# counts the rows. It creates SW716_PERL and drops it.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. perl batch_failure_716_e2e.pl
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
my $failed = 0;
sub check { my ($ok, $l) = @_; $failed++ unless $ok; print $ok ? "  ok   $l\n" : "  FAIL $l\n" }
sub conn { my ($h, $ac) = @_;
    DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass,
        { RaiseError => 0, PrintError => 0, AutoCommit => $ac }) }
for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my $obs = conn($h, 1);
    $obs->do('DROP TABLE SW716_PERL IF EXISTS');
    $obs->do('CREATE TABLE SW716_PERL (v VARCHAR(3)) DISTRIBUTE ON RANDOM');
    for my $ac (1, 0) {
        my $mode = $ac ? 'autocommit' : 'transaction';
        $obs->do('DELETE FROM SW716_PERL');
        my $d = conn($h, $ac);
        my $sth = $d->prepare('INSERT INTO SW716_PERL VALUES (?)');
        my @st;
        my $n = $sth->execute_array({ ArrayTupleStatus => \@st },
                                    [qw(a b TOOLONG d e)]);
        my $err = $d->errstr // $sth->errstr // '';
        print "    [$mode] count=", $n // 'undef', " err=$err\n";
        check(!defined $n && $sth->rows == 2 && @st == 3 && $st[0] == 1 && $st[1] == 1 && ref $st[2],
              "$mode: rows() is the rows of sets 1..2; sets 4 and 5 did not run");
        check(scalar($err =~ /set 3/i), "$mode: error names set 3");
        check(scalar($ac ? $err =~ /committed/i && $err !~ /not committed/i
                  : $err =~ /not committed/i),
              "$mode: error says whether sets are committed");
        my ($seen) = $obs->selectrow_array('SELECT COUNT(*) FROM SW716_PERL');
        print "    [$mode] second session sees $seen rows\n";
        check($seen == ($ac ? 2 : 0), "$mode: second session sees " . ($ac ? '2 (committed)' : '0 (not committed)') . ' rows');
        $d->rollback unless $ac;
        $d->disconnect;
    }
    $obs->do('DROP TABLE SW716_PERL IF EXISTS');
    $obs->disconnect;
}
exit($failed ? 1 : 0);

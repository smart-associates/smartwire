#!/usr/bin/env perl
# Live #816 and #817 through DBI. On each host: an early finish after 10 rows
# (outside and inside a transaction) and then a new query; a read to the
# end; the SQLSTATE of "relation does not exist". On the hosts in
# SMARTWIRE_TEST_BIG_HOSTS only: 1,000,000 one-column rows with the peak
# memory (VmHWM), and a slow consumer with a short alarm around each fetch.
# Small tables only: T816P_D (10 rows) and T816P_N (1000 rows), dropped at
# the end. Never kill this script mid-query on NPS 7.2 (#188).
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   [SMARTWIRE_TEST_DB=SWTEST] [SMARTWIRE_TEST_BIG_HOSTS=hostB] perl stream_816_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use Time::HiRes qw(time sleep ualarm);

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my %big   = map { $_ => 1 } split /,/, ($ENV{SMARTWIRE_TEST_BIG_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
unless (@hosts && defined $user && defined $pass) {
    print "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n";
    exit 2;
}
my ($passed, $failed) = (0, 0);
sub check { my ($ok, $label) = @_; if ($ok) { $passed++; print "  ok $label\n" } else { $failed++; print "  FAIL $label\n" } }
sub hwm_kb { open my $f, '<', "/proc/$$/status" or return -1; while (<$f>) { return $1 if /^VmHWM:\s+(\d+)/ } -1 }

for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    print "host ", $i + 1, ($big{$h} ? ' (big tests)' : ''), "\n";
    my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass,
                           { RaiseError => 1, PrintError => 0 });
    $dbh->do('DROP TABLE T816P_N IF EXISTS');
    $dbh->do('DROP TABLE T816P_D IF EXISTS');
    $dbh->do('CREATE TABLE T816P_D (X INTEGER) DISTRIBUTE ON RANDOM');
    $dbh->do('INSERT INTO T816P_D ' . join(' UNION ALL ', map { "SELECT $_" } 0 .. 9));
    # #188 memory rule: no cross join on NPS 7.2. Plain INSERTs of 100 rows.
    $dbh->do('CREATE TABLE T816P_N (X INTEGER) DISTRIBUTE ON RANDOM');
    for my $k (0 .. 9) {
        $dbh->do('INSERT INTO T816P_N ' . join(' UNION ALL ', map { 'SELECT ' . ($k * 100 + $_) } 0 .. 99));
    }
    my $SQL1K = 'SELECT X FROM T816P_N';

    {   # early finish outside a transaction
        my $sth = $dbh->prepare($SQL1K);
        $sth->execute;
        my $n = 0;
        $n++ while $n < 10 && $sth->fetchrow_arrayref;
        my $t0 = time;
        check($sth->finish && $n == 10, sprintf('early finish after 10 rows (%.2f s)', time - $t0));
        my ($c) = $dbh->selectrow_array('SELECT COUNT(*) FROM T816P_N');
        check($c == 1000, 'the next query on the connection gives its own answer (1000)');
    }
    {   # early finish inside a transaction: no cancel, the transaction stays
        $dbh->{AutoCommit} = 0;
        my $sth = $dbh->prepare($SQL1K);
        $sth->execute;
        $sth->fetchrow_arrayref for 1 .. 10;
        $sth->finish;
        check($dbh->{sw_client}->transaction_status eq 'active', 'early finish in a transaction: it stays active');
        my ($c) = $dbh->selectrow_array('SELECT COUNT(*) FROM T816P_D');
        check($c == 10, 'early finish in a transaction: the next query works');
        $dbh->rollback;
        $dbh->{AutoCommit} = 1;
    }
    {   # handle out of scope after a die in the loop
        my $e = eval {
            my $sth = $dbh->prepare($SQL1K);
            $sth->execute;
            while (my $r = $sth->fetchrow_arrayref) { die "stop\n" }
            1;
        } ? '' : $@;
        my ($c) = $dbh->selectrow_array('SELECT COUNT(*) FROM T816P_D');
        check($e eq "stop\n" && $c == 10, "die in the fetch loop: the next query works ('$e', $c)");
    }
    {   # read to the end
        my $sth = $dbh->prepare($SQL1K);
        $sth->execute;
        my ($n, $sum) = (0, 0);
        while (my $r = $sth->fetchrow_arrayref) { $n++; $sum += $r->[0] }
        check($n == 1000 && $sum == 499500, "read to the end: 1000 rows, right sum ($n, $sum)");
    }
    {   # #817
        local $dbh->{RaiseError} = 0;
        my $ok = $dbh->do('SELECT * FROM NO_SUCH_TAB_XYZ');
        check(!$ok && $dbh->state eq '42P01' && $dbh->errstr =~ /relation does not exist/,
              'SQLSTATE of a missing table is 42P01 (got ' . $dbh->state . '), text unchanged');
    }
    {   # review of PR #827: a second statement on an open stream fails with
        # "busy" and sends nothing; the stream goes on; rows counts so far.
        local $dbh->{RaiseError} = 0;
        local $dbh->{PrintError} = 0;
        my $sth = $dbh->prepare($SQL1K);
        $sth->execute;
        $sth->fetchrow_arrayref for 1 .. 10;
        my $rows = $sth->rows;
        my $v = $dbh->selectrow_array('SELECT 1');
        check(!defined $v && ($dbh->errstr // '') =~ /^busy: a streamed result is open/,
              'busy: a second statement on an open stream fails');
        check($dbh->ping, 'busy: ping is true while the stream is open');
        my $n = 10;
        $n++ while $sth->fetchrow_arrayref;
        check($rows == 10 && $n == 1000 && !$sth->err, "busy: the stream goes on to its end (rows $rows, total $n)");
        my ($c) = $dbh->selectrow_array('SELECT COUNT(*) FROM T816P_D');
        check($c == 10, 'busy: the next statement after the end works');
    }
    {   # review of PR #827: the native API gives the SQLSTATE as an object
        my $c = $dbh->{sw_client};
        eval { $c->query('SELECT * FROM NO_SUCH_TAB_XYZ') };
        my $e = $@;
        check(ref $e && ($e->sqlstate // '') eq '42P01' && "$e" =~ /relation does not exist/,
              'native: error object, sqlstate 42P01, text unchanged');
    }
    if ($big{$h}) {
        my $before = hwm_kb();
        my $sth = $dbh->prepare('SELECT A.X * 1000 + B.X FROM T816P_N A CROSS JOIN T816P_N B');
        my $t0 = time;
        $sth->execute;
        my $n = 0;
        $n++ while $sth->fetchrow_arrayref;
        my $after = hwm_kb();
        printf "  1M rows: %.1f s, VmHWM %d KB before, %d KB after\n", time - $t0, $before, $after;
        check($n == 1_000_000, "1M rows read ($n)");
        check($after - $before < 30_000, 'peak memory grows by less than 30 MB for 1M rows');

        # early finish of the 1M rows after 10: the backend is blocked on a
        # full socket; the drain reads the rest, with no cancel
        my $s1 = $dbh->prepare('SELECT A.X * 1000 + B.X FROM T816P_N A CROSS JOIN T816P_N B');
        $s1->execute;
        $s1->fetchrow_arrayref for 1 .. 10;
        sleep 2;    # let the server fill the socket
        my $tf = time;
        my $fok = $s1->finish;
        my ($c1) = $dbh->selectrow_array('SELECT COUNT(*) FROM T816P_D');
        check($fok && $c1 == 10, sprintf('1M rows: early finish drains (%.1f s), next query works', time - $tf));

        # slow consumer: a 2 s alarm around each fetch, and the caller sleeps
        # 3 s twice: the caller's time must not count
        my $s2 = $dbh->prepare('SELECT A.X * 10 + B.X FROM T816P_N A CROSS JOIN T816P_D B');
        $s2->execute;
        my ($m, $err) = (0, '');
        while (1) {
            my $r = eval { local $SIG{ALRM} = sub { die "timeout\n" }; alarm 2;
                           my $x = $s2->fetchrow_arrayref; alarm 0; $x };
            alarm 0;
            if ($@) { $err = $@; last }
            last unless $r;
            $m++;
            sleep 3 if $m == 10 || $m == 5000;
        }
        check($m == 10000 && !$err, "slow consumer: all 10000 rows, no timeout ($m, '$err')");
    }
    $dbh->do('DROP TABLE T816P_N IF EXISTS');
    $dbh->do('DROP TABLE T816P_D IF EXISTS');
    $dbh->disconnect;
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

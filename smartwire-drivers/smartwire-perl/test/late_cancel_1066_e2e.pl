#!/usr/bin/env perl
# Live #1066: a cancel request after the complete answer must not reach the
# server, because NPS 11.2 then aborts the open transaction.
# WARNING: run this test on NPS 11.2 only. A cancel test can restart NPS 7.2.
# 1. In a transaction, a stream has its full answer in the socket. cancel()
#    holds the request, the stream gives every row, and the transaction
#    commits with all its rows.
# 2. A cancel during a running statement still goes out at once.
# It creates I1066_T and the procedure I1066_SPIN and drops them.
#   SMARTWIRE_TEST_HOSTS=<the NPS 11.2 host> SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. \
#   SMARTWIRE_TEST_PASSWORD=.. [SMARTWIRE_TEST_SPIN=200000] perl late_cancel_1066_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI;
use Time::HiRes qw(time sleep);

$| = 1;
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db   = $ENV{SMARTWIRE_TEST_DB};
my $spin = $ENV{SMARTWIRE_TEST_SPIN} // 200000;
die "set SMARTWIRE_TEST_HOSTS (one NPS 11.2 host), SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts == 1 && defined $db && defined $user && defined $pass;

my $PROC = <<'SQL';
CREATE OR REPLACE PROCEDURE I1066_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
BEGIN_PROC
DECLARE
  n ALIAS FOR $1;
  i INTEGER;
BEGIN
  i := 0;
  WHILE i < n LOOP
    i := i + 1;
  END LOOP;
  RETURN i;
END;
END_PROC
SQL
my ($passed, $failed) = (0, 0);
sub check {
    my ($ok, $msg) = @_;
    if ($ok) { $passed++; print "  ok - $msg\n" } else { $failed++; print "  FAILED - $msg\n" }
}
sub short { my $e = "$_[0]"; $e =~ s/\s+at \S+ line \d+.*//s; return $e }

my $h = $hosts[0];
my $c = Smart::Wire::Client->connect(host => $h, database => $db, user => $user, password => $pass);
my $ver = $c->query('SELECT version()')->{rows}[0][0];
die "this test must not run on NPS 7.2 ($ver)\n" if $ver =~ /Release 7\./;
eval { $c->query('DROP TABLE I1066_T') };
$c->query('CREATE TABLE I1066_T (K INT) DISTRIBUTE ON RANDOM');
$c->query('INSERT INTO I1066_T VALUES (1)');
$c->query('INSERT INTO I1066_T VALUES (2)');
$c->query('INSERT INTO I1066_T VALUES (3)');
$c->query($PROC);
my $ok = eval {
    # ---- 1. the cancel after the complete answer, in a transaction ----
    for my $round (1 .. 3) {
        $c->query('BEGIN');
        $c->query('INSERT INTO I1066_T VALUES (' . (10 * $round) . ')');
        my $st = $c->query_stream('SELECT K FROM I1066_T ORDER BY K');
        my $first = $st->next_row;
        sleep 0.5;    # the full answer is now in the socket
        my $ret = $c->cancel;
        my @rest;
        my $r = eval { while (my $row = $st->next_row) { push @rest, $row->[0] } $st->finish; 1 };
        check($ret == 1 && $r && $first->[0] == 1 && @rest == 1 + 2 * $round,
            "round $round: cancel() returned $ret, the stream gave all " . (1 + @rest) . ' rows' . ($r ? '' : ' [' . short($@) . ']'));
        sleep 0.6;    # a request that went out would now be at the server
        my $r2 = eval { $c->query('INSERT INTO I1066_T VALUES (' . (10 * $round + 1) . ')'); $c->query('COMMIT'); 1 };
        check($r2, "round $round: the transaction takes the next INSERT and commits" . ($r2 ? '' : ' [' . short($@) . ']'));
        eval { $c->query('ROLLBACK') } unless $r2;
        my $n = $c->query('SELECT COUNT(*) FROM I1066_T')->{rows}[0][0];
        check($n == 3 + 2 * $round, "round $round: the table has the rows of the transaction ($n)");
    }
    {   # The same through DBI: $sth->cancel after the last row is in the socket.
        my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass, { RaiseError => 1, PrintError => 0, AutoCommit => 0 });
        $dbh->do('INSERT INTO I1066_T VALUES (90)');
        my $sth = $dbh->prepare('SELECT K FROM I1066_T ORDER BY K');
        $sth->execute;
        my @k = ($sth->fetchrow_array);
        sleep 0.5;
        $sth->cancel;
        while (my @r = $sth->fetchrow_array) { push @k, $r[0] }
        $sth->finish;
        sleep 0.6;
        my $r = eval { $dbh->do('INSERT INTO I1066_T VALUES (91)'); $dbh->commit; 1 };
        check($r && @k >= 1, 'DBI: after $sth->cancel on a complete answer the transaction commits (' . scalar(@k) . ' rows read)' . ($r ? '' : ' [' . short($@) . ']'));
        $dbh->rollback unless $r;
        $dbh->disconnect;
        my $n = $c->query('SELECT COUNT(*) FROM I1066_T WHERE K >= 90')->{rows}[0][0];
        check($n == 2, "DBI: the 2 rows of the transaction are in the table ($n)");
    }

    # ---- 2. a cancel during a running statement goes out at once ----
    my $t0 = time;
    $c->query("CALL I1066_SPIN($spin)");
    my $full = time - $t0;
    printf "  the CALL with no cancel takes %.1f s\n", $full;
    if ($full < 3) { print "  NOTE - the CALL is too short to show a cancel; set SMARTWIRE_TEST_SPIN higher\n" }
    {
        my $ret;
        local $SIG{ALRM} = sub { $ret = $c->cancel };
        $t0 = time;
        alarm 1;
        my $r = eval { $c->query("CALL I1066_SPIN($spin)"); 1 };
        my $err = $@;
        alarm 0;
        my $took = time - $t0;
        check($ret && !$r && $err =~ /Query was cancelled/ && ($full < 3 || $took < $full - 0.5),
            sprintf('cancel() during the CALL: the server cancels it after %.1f s [%s]', $took, short($err)));
        check($c->query('SELECT 42')->{rows}[0][0] == 42, 'after the cancel, SELECT 42 = 42');
    }
    {   # In a transaction: the cancel hits the statement, so the transaction is failed.
        $c->query('BEGIN');
        $c->query('INSERT INTO I1066_T VALUES (500)');
        $t0 = time;
        my $r = eval { local $SIG{ALRM} = sub { die "timeout\n" }; alarm 1; $c->query("CALL I1066_SPIN($spin)"); alarm 0; 1 };
        my $err = $@;
        alarm 0;
        my $took = time - $t0;
        check(!$r && $err eq "timeout\n" && ($full < 3 || $took < $full - 0.5), sprintf('a die from an alarm in a transaction: the caller gets its error after %.1f s', $took));
        my $r2 = eval { $c->query('SELECT 1'); 1 };
        check(!$r2 && "$@" =~ /25P02/, 'the transaction is failed: the next statement is 25P02 [' . short($@) . ']');
        $c->query('ROLLBACK');
        my $n = $c->query('SELECT COUNT(*) FROM I1066_T WHERE K = 500')->{rows}[0][0];
        check($n == 0, 'after ROLLBACK the row of the failed transaction is not there');
    }
    1;
};
my $err = $@;
eval { $c->query('ROLLBACK') };
eval { $c->query('DROP TABLE I1066_T') };
eval { $c->query('DROP PROCEDURE I1066_SPIN(INTEGER)') };
my $left = eval { $c->query("SELECT COUNT(*) FROM _v_table WHERE tablename = 'I1066_T'")->{rows}[0][0] };
check(defined $left && $left == 0, 'cleanup: I1066_T is dropped');
eval { $c->disconnect };
unless ($ok) { $failed++; print "  FAILED - the test stopped: $err\n" }
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

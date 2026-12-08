#!/usr/bin/env perl
# Live #237 and #238: transaction state after an error, COMMIT of a failed
# transaction, empty SQL, multi-statement texts, and the security_level
# check. Short statements only (no statement runs long, so no close can hit
# a running query). It creates the table SW237_PL_T and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. perl tx_state_237_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
unless (@hosts && defined $user && defined $pass) {
    print "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n";
    exit 2;
}
my ($passed, $failed) = (0, 0);
sub check { my ($ok, $label) = @_; if ($ok) { $passed++; print "  ok $label\n" } else { $failed++; print "  FAIL $label\n" } }
sub short { (my $e = shift // '') =~ s/ at \S+ line \d+.*//s; $e =~ s/\s+/ /g; return substr($e, 0, 160) }

for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my %o = (host => $h, database => $db, user => $user, password => $pass);
    my $c  = Smart::Wire::Client->connect(%o);
    my $c2 = Smart::Wire::Client->connect(%o);
    my $count = sub { $c2->query('SELECT COUNT(*) FROM SW237_PL_T')->{rows}[0][0] };
    eval { $c->query('DROP TABLE SW237_PL_T') };
    $c->query('CREATE TABLE SW237_PL_T (A INTEGER, B VARCHAR(10)) DISTRIBUTE ON RANDOM');
    eval {
        # 1. statements after an error in a transaction
        $c->query('BEGIN');
        $c->query("INSERT INTO SW237_PL_T VALUES (1, 'a')");
        my $ok = eval { $c->query('SELECT * FROM SW237_PL_NOSUCH'); 1 };
        check(!$ok, 'the failing SELECT raises: ' . short($@));
        check($c->transaction_status eq 'failed', 'status is failed');
        my $n = eval { $c->do("INSERT INTO SW237_PL_T VALUES (2, 'b')") };
        check(!defined $n && $@ =~ /25P02/, 'INSERT in the failed transaction raises 25P02: ' . short($@));
        my $r = eval { $c->query('SELECT 99 AS A') };
        check(!$r && $@ =~ /25P02/, 'SELECT in the failed transaction raises 25P02');
        $ok = eval { $c->query('COMMIT'); 1 };
        check(!$ok && $@ =~ /rolled back, not committed.*40000/, 'COMMIT raises 40000: ' . short($@));
        check($c->transaction_status eq 'idle', 'status is idle after the failed COMMIT');
        check($count->() == 0, 'second session: 0 rows (nothing committed)');
        check($c->query('SELECT COUNT(*) FROM SW237_PL_T')->{rows}[0][0] == 0, 'same session: 0 rows, the session works');

        # 1b. the real "*ABORT STATE*" answer: make the driver forget the
        # failure, so the INSERT reaches the server.
        $c->query('BEGIN');
        eval { $c->query('SELECT * FROM SW237_PL_NOSUCH') };
        $c->{tx_failed} = 0;    # white box: the driver did not see the failure
        $n = eval { $c->do("INSERT INTO SW237_PL_T VALUES (3, 'c')") };
        check(!defined $n && $@ =~ /ignored the statement.*25P02/,
              'the server *ABORT STATE* answer raises: ' . short($@));
        check($c->transaction_status eq 'failed', 'the *ABORT STATE* tag marks the transaction failed');
        $ok = eval { $c->query('ROLLBACK'); 1 };
        check($ok && $c->transaction_status eq 'idle', 'ROLLBACK passes in the failed transaction');

        # 1c. a good transaction commits
        $c->query('BEGIN');
        $c->query("INSERT INTO SW237_PL_T VALUES (4, 'd')");
        check($c->transaction_status eq 'active', 'status is active');
        $c->query('COMMIT');
        check($count->() == 1, 'second session: the committed row is there');

        # 1d. a timeout cancels a statement inside the caller's transaction
        # (#188 cancel and drain): the transaction is then failed, as after
        # any other error. The procedure only counts; the cancel stops it.
        $c->query(<<'SQL');
CREATE OR REPLACE PROCEDURE SW237_PL_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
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
        $c->query('BEGIN');
        $c->query("INSERT INTO SW237_PL_T VALUES (10, 'x')");
        $ok = eval { local $SIG{ALRM} = sub { die "timeout\n" }; alarm 1;
                     $c->query('CALL SW237_PL_SPIN(200000)'); alarm 0; 1 };
        alarm 0;
        check(!$ok && $@ eq "timeout\n", 'the timeout came through');
        check($c->transaction_status eq 'failed', 'the cancelled statement leaves the transaction failed');
        $n = eval { $c->do("INSERT INTO SW237_PL_T VALUES (11, 'y')") };
        check(!defined $n && $@ =~ /25P02/, 'INSERT after the cancel raises 25P02');
        eval { $c->query('COMMIT') };
        check($@ =~ /40000/, 'COMMIT after the cancel raises 40000');
        check($count->() == 1, 'second session: the cancelled transaction stored nothing');
        $c->query('DROP PROCEDURE SW237_PL_SPIN(INTEGER)');

        # 2. empty SQL
        for my $e ('', "  \n ") {
            $ok = eval { $c->query($e); 1 };
            check(!$ok && $@ =~ /empty SQL/, 'empty SQL raises before the send');
        }
        $r = eval { $c->query('-- only a comment') };
        check(!$@, "a comment-only text gives no error ('I' read whole): " . short($@));
        check($c->query('SELECT 1 AS A')->{rows}[0][0] == 1, 'then SELECT 1 = 1');
        check($c->query('SELECT 2 AS A')->{rows}[0][0] == 2, 'then SELECT 2 = 2 (stream in step)');

        # 3. multi-statement texts
        my $all = $c->query_multi('SELECT 1 AS A; SELECT 2 AS B');
        check(@$all == 2 && $all->[0]{columns}[0]{name} eq 'A' && $all->[0]{rows}[0][0] == 1
              && $all->[1]{columns}[0]{name} eq 'B' && $all->[1]{rows}[0][0] == 2,
              'query_multi gives A = 1 and B = 2 in order');
        $all = $c->query_multi("INSERT INTO SW237_PL_T VALUES (5, 'e'); SELECT COUNT(*) AS N FROM SW237_PL_T");
        check(@$all == 2 && $all->[0]{update_count} == 1 && $all->[1]{rows}[0][0] == 2,
              'query_multi gives the INSERT count and then the SELECT');
        $ok = eval { $c->query_multi('SELECT 1 AS A; SELECT * FROM SW237_PL_NOSUCH; SELECT 3 AS C'); 1 };
        check(!$ok && $@ =~ /statement 2 of the text failed/, 'an error in the middle raises: ' . short($@));
        check($c->query('SELECT 8 AS A')->{rows}[0][0] == 8, 'the session works after it');
        eval { $c->query_multi("BEGIN; INSERT INTO SW237_PL_T VALUES (6, 'f'); SELECT * FROM SW237_PL_NOSUCH") };
        check($c->transaction_status eq 'failed', 'BEGIN; INSERT; error in one text leaves a failed transaction');
        eval { $c->query('COMMIT') };
        check($@ =~ /40000/, 'its COMMIT raises 40000');
        check($count->() == 2, 'second session: still 2 rows');

        # 4. DBI
        my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass,
                               { RaiseError => 0, PrintError => 0 });
        $dbh->do('BEGIN');
        $dbh->do("INSERT INTO SW237_PL_T VALUES (7, 'g')");
        $dbh->do('SELECT * FROM SW237_PL_NOSUCH');
        check(!$dbh->do("INSERT INTO SW237_PL_T VALUES (8, 'h')"), 'DBI do in the failed transaction fails');
        check(!$dbh->commit && ($dbh->errstr // '') =~ /rolled back, not committed/, 'DBI commit fails: ' . short($dbh->errstr));
        check($count->() == 2, 'second session: still 2 rows after the DBI commit');
        $dbh->do('BEGIN');
        $dbh->do("INSERT INTO SW237_PL_T VALUES (9, 'i')");
        check($dbh->commit, 'DBI commit of a good transaction passes');
        check($count->() == 3, 'second session: 3 rows after the good DBI commit');
        check(!$dbh->do(''), 'DBI do of empty SQL fails');
        check($dbh->ping, 'DBI ping passes');
        $dbh->disconnect;
    };
    check(!$@, 'no unexpected error: ' . short($@));
    eval { $c->query('ROLLBACK') } if $c->transaction_status ne 'idle';
    eval { $c->query('DROP TABLE SW237_PL_T') };
    check(!$@, 'table dropped');
    $c->disconnect; $c2->disconnect;

    # 5. #238: an invalid security_level never reaches the server
    for my $lvl (-1, 4) {
        my $x = eval { Smart::Wire::Client->connect(%o, security_level => $lvl) };
        check(!$x && $@ =~ /security_level must be 0, 1, 2 or 3/, "security_level $lvl refused: " . short($@));
    }
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

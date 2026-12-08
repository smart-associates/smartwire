#!/usr/bin/env perl
# Live #256, #282 and #273: the outcome of a COMMIT, and the reason of a
# refused connect. Short statements only. It creates the table SW256_PL_T
# and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. perl commit_outcome_e2e.pl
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
sub short { (my $e = shift // '') =~ s/ at \S+ line \d+.*//s; $e =~ s/\s+/ /g; return substr($e, 0, 200) }

for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my %o = (host => $h, database => $db, user => $user, password => $pass);
    my $c  = Smart::Wire::Client->connect(%o);
    my $c2 = Smart::Wire::Client->connect(%o);
    my $count = sub { $c2->query('SELECT COUNT(*) FROM SW256_PL_T')->{rows}[0][0] };
    # Abort the transaction on the server, and hide the failure from the
    # driver (white box), as an NZPLSQL procedure that caught its own error
    # does. The next COMMIT then reaches the server.
    my $abort_hidden = sub {
        my $cl = shift;
        eval { $cl->query('SELECT * FROM SW256_PL_NOSUCH') };
        $cl->{tx_failed} = 0;
    };
    eval { $c->query('DROP TABLE SW256_PL_T') };
    $c->query('CREATE TABLE SW256_PL_T (A INTEGER) DISTRIBUTE ON RANDOM');
    eval {
        # #282: the real NPS answer, the tag COMMIT with "COMMIT ignored".
        $c->query('BEGIN');
        $c->query('INSERT INTO SW256_PL_T VALUES (1)');
        $abort_hidden->($c);
        my $ok = eval { $c->query('COMMIT'); 1 };
        check(!$ok && $@ =~ /40000/ && $@ =~ /COMMIT ignored/i, '#282 COMMIT in an aborted transaction raises 40000: ' . short($@));
        check($c->transaction_status eq 'idle', '#282 the state is idle');
        check($count->() == 0, '#282 second session: 0 rows (nothing committed)');

        # #282: COMMIT later in a multi-statement text.
        $c->query('BEGIN');
        $c->query('INSERT INTO SW256_PL_T VALUES (2)');
        $abort_hidden->($c);
        $ok = eval { $c->query('SELECT 1; COMMIT; SELECT 2'); 1 };
        check(!$ok && $@ =~ /40000/, '#282 "SELECT 1; COMMIT; SELECT 2" raises 40000: ' . short($@));
        check($c->transaction_status eq 'idle', '#282 the state is idle, not failed: ' . $c->transaction_status);
        check(eval { $c->query('SELECT 3'); 1 }, '#282 the next statement goes');
        check($count->() == 0, '#282 second session: 0 rows');

        # #256: a good COMMIT still commits; no invented 40000.
        $c->query('BEGIN');
        $c->query('INSERT INTO SW256_PL_T VALUES (3)');
        check(eval { $c->query('COMMIT'); 1 }, '#256 a good COMMIT succeeds: ' . short($@));
        check($count->() == 1, '#256 second session: 1 row');
        $c->query('BEGIN');
        $c->query('INSERT INTO SW256_PL_T VALUES (4)');
        check(eval { $c->query("SELECT 'x; COMMIT' /* ; /* ROLLBACK */ ; */; COMMIT; BEGIN; ROLLBACK"); 1 },
              '#256 a text with literals, nested comments, COMMIT and ROLLBACK succeeds: ' . short($@));
        check($count->() == 2, '#256 second session: 2 rows');
    };
    check(!$@, 'no unexpected error: ' . short($@));

    # DBI: the same through $dbh->commit.
    eval {
        my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass,
                               { RaiseError => 0, PrintError => 0 });
        my @w; local $SIG{__WARN__} = sub { push @w, @_ };
        $dbh->commit;
        check(scalar(grep { /commit ineffective with AutoCommit enabled/ } @w) == 1, '#256 DBI commit with no transaction warns');
        $dbh->do('BEGIN');
        $dbh->do('INSERT INTO SW256_PL_T VALUES (5)');
        $abort_hidden->($dbh->{sw_client});
        check(!$dbh->commit && ($dbh->state // '') eq '40000',
              '#282 DBI commit in an aborted transaction: state ' . ($dbh->state // '') . ': ' . short($dbh->errstr));
        $dbh->do('BEGIN');
        $dbh->do('INSERT INTO SW256_PL_T VALUES (6)');
        check($dbh->commit, '#256 DBI commit of a good transaction succeeds');
        check($count->() == 3, '#256 second session: 3 rows');
        $dbh->disconnect;
    };
    check(!$@, 'no unexpected DBI error: ' . short($@));
    eval { $c->query('DROP TABLE SW256_PL_T') };
    check(!$@, 'drop SW256_PL_T: ' . short($@));
    $c->disconnect;
    $c2->disconnect;

    # #273: the reason of a refused connect.
    my $ok = eval { Smart::Wire::Client->connect(%o, database => 'SW273_NODB'); 1 };
    check(!$ok && $@ =~ /Database "SW273_NODB" does not exist\./, '#273 wrong database: ' . short($@));
    $ok = eval { Smart::Wire::Client->connect(%o, password => 'wrong-sw273'); 1 };
    check(!$ok && $@ =~ /Password authentication failed/, '#273 wrong password: ' . short($@));
    my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=SW273_NODB", $user, $pass, { RaiseError => 0, PrintError => 0 });
    check(!$dbh && ($DBI::errstr // '') =~ /does not exist/, '#273 DBI wrong database: ' . short($DBI::errstr));
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

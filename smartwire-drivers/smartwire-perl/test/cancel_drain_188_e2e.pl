#!/usr/bin/env perl
# Live #188: an alarm timeout and cancel() during a running NZPLSQL loop
# procedure. The driver must cancel and drain, not close; the next statement
# then returns its own answer. Light load only: the procedure only counts
# (no table data). It creates one procedure with the prefix SWPL188_ and
# drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. [SMARTWIRE_TEST_SPIN=200000] [SMARTWIRE_TEST_SECURITY_LEVEL=3]
#   perl cancel_drain_188_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use Time::HiRes qw(time ualarm);

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db    = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
my $spin  = $ENV{SMARTWIRE_TEST_SPIN} // 200000;
my $level = $ENV{SMARTWIRE_TEST_SECURITY_LEVEL} // 0;
unless (@hosts && defined $user && defined $pass) {
    print "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n";
    exit 2;
}
my $PROC = <<'SQL';
CREATE OR REPLACE PROCEDURE SWPL188_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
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
sub check { my ($ok, $label) = @_; if ($ok) { $passed++; print "  ok $label\n" } else { $failed++; print "  FAIL $label\n" } }
my $CANCEL = qr/Query was cancelled|Current transaction block is aborted/;

for my $i (0 .. $#hosts) {
    printf "host %d:\n", $i + 1;
    my $c = Smart::Wire::Client->connect(host => $hosts[$i], database => $db, user => $user,
                                         password => $pass, security_level => $level);
    $c->query($PROC);
    eval {
        my $t0 = time;
        $c->query("CALL SWPL188_SPIN($spin)");
        printf "  uncancelled CALL took %.1f s\n", time - $t0;

        $t0 = time;
        my $r = eval { local $SIG{ALRM} = sub { die "timeout\n" }; alarm 1; $c->query("CALL SWPL188_SPIN($spin)"); alarm 0; 1 };
        alarm 0;
        check(!$r && $@ eq "timeout\n", sprintf('alarm timeout after 1 s came through (%.1f s)', time - $t0));
        check(($c->query('SELECT 42')->{rows}[0][0] // '') eq '42', 'after the timeout, SELECT 42 = 42 on the same connection');

        my $ret;
        local $SIG{ALRM} = sub { $ret = $c->cancel };
        alarm 1;
        $r = eval { $c->query("CALL SWPL188_SPIN($spin)"); 1 };
        my $err = $@;
        alarm 0;
        check($ret, 'cancel() from the alarm handler returned 1');
        (my $short = $err) =~ s/\s+at \S+ line \d+.*//s;
        check(!$r && $err =~ $CANCEL, "cancel(): statement ended with the server error ($short)");
        check(($c->query('SELECT 42')->{rows}[0][0] // '') eq '42', 'after cancel(), SELECT 42 = 42');
        1;
    } or check(0, "unexpected error: $@");
    $c->query('DROP PROCEDURE SWPL188_SPIN(INTEGER)');
    my $left = $c->query("SELECT objname FROM _v_object_data WHERE objname LIKE 'SWPL188%'");
    check(!@{ $left->{rows} }, 'cleanup: no SWPL188 objects left (' . scalar(@{ $left->{rows} }) . ')');
    $c->disconnect;
}
print "$passed passed, $failed failed\n";
exit($failed ? 1 : 0);

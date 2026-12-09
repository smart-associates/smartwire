#!/usr/bin/env perl
# Test for #716: a DBI execute_array that fails at set 3 stops there. rows()
# and ArrayTupleStatus hold the rows of sets 1..2, the error names set 3 and
# says whether the earlier sets are committed (autocommit) or not (in a
# transaction). Before, DBI went on with sets 4 and 5, which then committed,
# and the error had no set number.
#
# Offline: a forked loopback fake appliance fails any statement with TOOLONG.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "  ok   $msg\n"; return } $fail++; warn "FAILED: $msg\n" }
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub sel {
    my $v = shift;
    return msg('T', pack('n', 1) . "A\0" . pack('l> n l> C', 25, -1, -1, 0))
         . msg('D', "\x80" . pack('l>', 4 + length $v) . $v) . msg('C', "SELECT 1\0");
}
my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1) or die $!;
my $port = $ls->sockport;
my $pid = fork // die $!;
if (!$pid) {
    local $SIG{ALRM} = sub { exit 1 }; alarm 60;
    my $n;
    while (1) {    # one child for each connection (the Client and the DBI one)
        $n = $ls->accept or exit 1;
        my $kid = fork // exit 1;
        last unless $kid;
        close $n;
    }
    my $rd = sub { my $k = shift; my $b = '';
        while (length $b < $k) { my $g = sysread($n, $b, $k - length $b, length $b); return undef unless $g } $b };
    while (1) {
        my $h = $rd->(4) // exit 1;
        my $p = $rd->(unpack('N', $h) - 4) // exit 1;
        last if unpack('n', $p) == 1000;
        syswrite($n, 'N');
    }
    syswrite($n, 'R' . pack('N', 0) . msg('K', pack('l> l>', 7, 9)) . msg('Z'));
    my $buf = '';
    while (1) {
        my $g = sysread($n, $buf, 65536, length $buf);
        last unless $g;
        while ($buf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
            my $sql = $2; substr($buf, 0, length($1) + length($2) + 1, '');
            my $a = $sql =~ /^set /i ? msg('C', "SET VARIABLE\0")
                  : $sql =~ /^begin/i ? msg('C', "BEGIN\0")
                  : $sql =~ /^(rollback|abort)/i ? msg('C', "ROLLBACK\0")
                  : $sql =~ /DROPLINK/ ? do { close $n; exit 0 }
                  : $sql =~ /ROLLEDBACK/ ? msg('C', "INSERT 0 1\0") . msg('C', "ROLLBACK\0")
                  : $sql =~ /; COMMIT/ && $sql !~ /TOOLONG/ ? msg('C', "INSERT 0 1\0") . msg('C', "COMMIT\0")
                  : $sql =~ /TOOLONG/ ? msg('E', "ERROR:  value too large for column\n\0")
                  : msg('C', "INSERT 0 1\0");
            syswrite($n, $a . msg('Z'));
        }
    }
    exit 0;
}
close $ls;

use DBI;
sub conn { DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
    { RaiseError => 0, PrintError => 0, AutoCommit => $_[0] }) }
for my $ac (1, 0) {
    my $mode = $ac ? 'autocommit' : 'transaction';
    my $d = conn($ac) or die "connect failed";
    my $sth = $d->prepare('INSERT INTO T VALUES (?)');
    my @st;
    my $n = $sth->execute_array({ ArrayTupleStatus => \@st }, [qw(a b TOOLONG d e)]);
    my $err = $sth->errstr // '';
    check(!defined $n, "$mode: execute_array reports the failure");
    check($sth->rows == 2, "$mode: rows() is the rows of sets 1..2 (got " . ($sth->rows // 'undef') . ')');
    check(@st == 3 && $st[0] == 1 && $st[1] == 1 && ref $st[2], "$mode: sets 4 and 5 did not run");
    check(scalar($err =~ /set 3/), "$mode: error names set 3 ($err)");
    check(scalar($ac ? ($err =~ /are committed/ && $err !~ /NOT committed/)
                     : ($err =~ /NOT committed/ && $err =~ /aborted/)),
          "$mode: error says if the sets are committed");
    my $d2 = conn($ac);
    my $s2 = $d2->prepare('INSERT INTO T VALUES (?)');
    $s2->execute_array({}, [qw(a TOOLONG)]);
    check(scalar($s2->errstr =~ /set 2/ && $s2->errstr =~ /set 1 ran \(1 row\)/), "$mode: one set before the failure");
    my $d3 = conn($ac);
    my $s3 = $d3->prepare('INSERT INTO T VALUES (?)');
    $s3->execute_array({}, [qw(TOOLONG b)]);
    check(scalar($s3->errstr =~ /set 1:/ && $s3->errstr =~ /no earlier set ran/), "$mode: first set fails");
}
# Never "committed" unless the failure is a normal statement error in a session
# that was in autocommit before the batch.
for my $ac (1, 0) {
    my $mode = $ac ? 'autocommit' : 'transaction';
    # a set answered with the tag ROLLBACK: a rolled-back commit (40000)
    my $d = conn($ac);
    my $s = $d->prepare('INSERT INTO T VALUES (?); COMMIT');
    my @st;
    $s->execute_array({ ArrayTupleStatus => \@st }, [qw(a ROLLEDBACK d)]);
    my $e = $s->errstr // '';
    check(scalar($e =~ /set 2/ && $e !~ /are committed/), "$mode: rolled-back commit is not reported as committed ($e)");
    check(scalar($e =~ /commit state is unknown/), "$mode: rolled-back commit says the state is unknown");
    check($s->rows == 1 && @st == 2, "$mode: the ROLLBACK tag of set 2 is not counted");
    # connection lost during set 3
    my $d2 = conn($ac);
    my $s2 = $d2->prepare('INSERT INTO T VALUES (?)');
    $s2->execute_array({}, [qw(a b DROPLINK d)]);
    $e = $s2->errstr // '';
    check(scalar($e =~ /set 3/ && $e !~ /are committed/ && $e !~ /NOT committed/), "$mode: lost link is not reported as committed ($e)");
    check(scalar($e =~ /commit state is unknown/), "$mode: lost link says the state is unknown");
    # driver guard (nothing sent): the session is marked failed before set 2
    my $d3 = conn($ac);
    my $s3 = $d3->prepare('INSERT INTO T VALUES (?)');
    my $k = 0;
    my @tuples = (['a'], ['b'], ['c']);
    $s3->execute_array({ ArrayTuple => undef, ArrayTupleFetch => sub {
        $d3->{sw_client}{tx_failed} = 1 if $k == 1;
        return $tuples[$k++];
    } });
    $e = $s3->errstr // '';
    check(scalar($e =~ /set 2/ && $e !~ /are committed/ && $e !~ /NOT committed/), "$mode: driver guard is not reported as committed ($e)");
    check(scalar($e =~ /commit state is unknown/), "$mode: driver guard says the state is unknown");
}
# A transaction that a set opened in an autocommit session: not committed.
{
    my $d = conn(1);
    my $s = $d->prepare('INSERT INTO T VALUES (?)');
    $d->{sw_client}{in_tx} = 1;    # as if a BEGIN set had run
    $s->execute_array({}, [qw(a TOOLONG)]);
    my $e = $s->errstr // '';
    check(scalar($e !~ /are committed/), "transaction open at the failure is not reported as committed ($e)");
}
# All sets good: no change in the DBI result.
{
    my $d = conn(1);
    my $sth = $d->prepare('INSERT INTO T VALUES (?)');
    my @st;
    my $n = $sth->execute_array({ ArrayTupleStatus => \@st }, [qw(a b c)]);
    check(defined $n && $n == 3 && $sth->rows == 3 && "@st" eq '1 1 1', 'all sets good: 3 sets, 3 rows');
}
kill 'TERM', $pid; waitpid($pid, 0);
exit($fail ? 1 : 0);

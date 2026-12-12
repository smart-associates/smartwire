#!/usr/bin/env perl
# Test for #1066 (docs/session-settings.md 9.10.1): a CancelRequest that
# reaches NPS after the 'Z' of a statement aborts the open transaction, and
# NPS 11.2 then sends a late 'E' and 'Z'. So a timeout (a die from an alarm
# handler), cancel() and disconnect must not send a cancel while the reader
# still takes bytes that are already received. The driver holds the cancel
# and sends it at a probe miss or a bound. A late 'E' is read at once, or
# before the next statement, and never as the answer of that statement.
#
# Offline: a forked loopback fake appliance. The SQL text "X:op,op,..." is a
# script for the fake: rows=N (a row descriptor and N rows), tag
# (CommandComplete), z (ReadyForQuery), flood (rows without end), and
# oncancel=op+op (the answer to a CancelRequest: z, cancelled, late,
# rollbacktag, ignored, waitS). The fake reports what it saw through a pipe.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;
use IO::Select;
use Socket ();
use Time::HiRes qw(time sleep ualarm);

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }

use constant { PID => 4242, KEY => 0x5eed1234 };
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
my $T1  = msg('T', pack('n', 1) . "?column?\0" . pack('l> n l> C', 23, 4, -1, 0));
sub drow { msg('D', "\x80" . pack('l>', 4 + length $_[0]) . $_[0]) }
my $A42 = $T1 . drow('42') . msg('C', "SELECT 1\0") . msg('Z');
my $CANCELLED = msg('E', "ERROR:  Query was cancelled.\n\0") . msg('Z');
my $IGNORED = msg('N', "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n\0");
sub ok_tag { msg('C', "$_[0]\0") . msg('Z') }

sub fake {
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if ($pid) { close $w; close $ls; return ($port, $pid, $r) }
    close $r;
    $SIG{PIPE} = 'IGNORE';
    my (@report, @timers, $main, $oncancel, $armed, $flood, $trickle_end);
    my ($mbuf, $in_tx, $aborted, $flooded) = ('', 0, 0, 0);
    my $sel = IO::Select->new($ls);
    my $end = time + 120;
    my $put = sub { my $c = shift; return syswrite($main, $c) if $main };
    my $rd = sub { my ($c, $n) = @_; my $b = '';
        while (length $b < $n) { my $g = sysread($c, $b, $n - length $b, length $b); last unless $g } $b };
    my $run;
    $run = sub {    # run the ops of an answer; waitS runs the rest later
        my @ops = @_;
        while (defined(my $op = shift @ops)) {
            if    ($op =~ /^rows=(\d+)$/) { $put->($T1 . join('', map { drow($_) } 1 .. $1)) }
            elsif ($op eq 'tag')         { $put->(msg('C', "SELECT 3\0")) }
            elsif ($op eq 'z')           { $put->(msg('Z')) }
            elsif ($op eq 'cancelled')   { $put->($CANCELLED); $aborted = 1 if $in_tx }
            elsif ($op eq 'late')        { if ($in_tx) { $put->($CANCELLED); $aborted = 1 } }
            elsif ($op eq 'rollbacktag') { $put->(ok_tag('ROLLBACK')); ($in_tx, $aborted) = (0, 0) }
            elsif ($op eq 'ignored')     { $put->($IGNORED . ok_tag('COMMIT')); ($in_tx, $aborted) = (0, 0) }
            elsif ($op eq 'flood')       { $flood = 1; $put->($T1) }
            elsif ($op eq 'trickle')     { $flood = 2; $trickle_end = time + 30; $put->($T1) }
            elsif ($op =~ /^wait([\d.]+)$/) { my @rest = @ops; push @timers, [time + $1, sub { $run->(@rest) }]; return }
        }
    };
    while (time < $end) {
        my $now = time;
        my @due = grep { $_->[0] <= $now } @timers;
        @timers = grep { $_->[0] > $now } @timers;
        $_->[1]->() for @due;
        if ($flood && $main) {    # rows without end, 64 MiB at most
            if ($flooded > (64 << 20) || ($flood == 2 && time > $trickle_end)) { $flood = 0; push @report, 'flood ended'; $put->(ok_tag('SELECT 9')) }
            elsif ($flood == 2) {
                # One row each 2 ms: the reader always waits a short time
                # for data, on a fast host too, and never as long as the probe.
                $flooded += syswrite($main, drow('x' x 100)) // 0;
                select(undef, undef, undef, 0.002);
            }
            elsif (IO::Select->new($main)->can_write(0)) {
                my $chunk = drow('x' x 100) x 400;
                $flooded += syswrite($main, $chunk) // 0;
            }
        }
        for my $c ($sel->can_read($flood ? 0 : 0.01)) {
            if ($c == $ls) {
                my $n = $ls->accept;
                my $head = $rd->($n, 8);
                my ($len, $code) = unpack('l> l>', $head);
                if ($len == 16 && $code == 80877102) {
                    $rd->($n, 8);
                    push @report, 'cancel';
                    $flood = 0;
                    my @ops = split /\+/, ($oncancel // '');
                    $oncancel = undef;
                    $run->(@ops);
                    close $n;    # the server has applied the cancel
                    next;
                }
                my $buf = $head;
                while (1) {
                    $buf .= $rd->($n, 4 - length $buf) if length $buf < 4;
                    my $l = unpack('N', $buf);
                    my $p = substr($buf, 4) . $rd->($n, $l - length $buf); $buf = '';
                    last if unpack('n', $p) == 1000;
                    syswrite($n, 'N');
                }
                syswrite($n, 'R' . pack('N', 0) . msg('K', pack('l> l>', PID, KEY)) . msg('Z'));
                $main = $n; $sel->add($n);
                next;
            }
            my $g = sysread($c, $mbuf, 65536, length $mbuf);
            if (!$g) { push @report, 'eof'; $sel->remove($c); $main = undef; $end = 0; last }
            while ($mbuf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
                my $sql = $2; substr($mbuf, 0, length($1) + length($2) + 1, '');
                push @report, "seen $sql";
                $oncancel = undef;
                if ($sql =~ /^set /i) { $put->(ok_tag('SET VARIABLE')) }
                elsif ($sql =~ /^X:arm=(.*)$/) { $armed = $1; $put->(ok_tag('SET VARIABLE')) }
                elsif ($sql =~ /^X:(.*)$/) {
                    my @ops = split /,/, $1;
                    ($oncancel) = map { /^oncancel=(.*)$/ ? $1 : () } @ops;
                    $run->(grep { !/^oncancel=/ } @ops);
                }
                elsif ($aborted && $sql eq 'ROLLBACK') { $put->(ok_tag('ROLLBACK')); ($in_tx, $aborted) = (0, 0) }
                elsif ($aborted && $sql eq 'COMMIT') { $put->($IGNORED . ok_tag('COMMIT')); ($in_tx, $aborted) = (0, 0) }
                elsif ($aborted) { $put->(ok_tag('*ABORT STATE*')) }
                elsif ($sql eq 'BEGIN') { $in_tx = 1; $put->(ok_tag('BEGIN')) }
                elsif ($sql eq 'COMMIT' && defined $armed) { $oncancel = $armed; $armed = undef }
                elsif ($sql eq 'COMMIT' || $sql eq 'ROLLBACK') { $in_tx = 0; $put->(ok_tag($sql)) }
                elsif ($sql eq 'SELECT 42' || $sql eq 'SELECT 1') { $put->($A42) }
                else { $put->(ok_tag($sql)) }
            }
        }
    }
    print {$w} join("\n", @report), "\n"; close $w; exit 0;
}
sub report { my ($pid, $r) = @_; waitpid($pid, 0); local $/; my $t = <$r> // ''; return [split /\n/, $t] }
sub conn { Smart::Wire::Client->connect(host => '127.0.0.1', port => $_[0], database => 'D', user => 'u', password => 'p') }
sub cancels { scalar grep { $_ eq 'cancel' } @{ $_[0] } }
sub is42 { my $c = shift; my $r = eval { $c->query('SELECT 42') }; return $r && $r->{rows}[0][0] eq '42' }

# Run $code just before the $k-th message read of the next statement. This
# is the moment at which Perl runs a deferred signal handler: between two
# operations of the reader. Before the first read the wrapper waits until
# the answer of the fake is in the socket.
my $STEP = \&Smart::Wire::Client::_step;
sub at_step {
    my ($k, $code) = @_;
    my $n = 0;
    no warnings 'redefine';
    *Smart::Wire::Client::_step = sub {
        $n++;
        if ($n == 1) { IO::Select->new($_[0]{s})->can_read(20); sleep 0.3 }
        if ($n == $k) { *Smart::Wire::Client::_step = $STEP; $code->($_[0]) }
        goto &$STEP;
    };
}
sub unwrap { no warnings 'redefine'; *Smart::Wire::Client::_step = $STEP }
my @warned;
local $SIG{__WARN__} = sub { push @warned, $_[0]; print STDERR $_[0] if $_[0] =~ /^FAILED/ };
my $watchdog = fork // die; if (!$watchdog) { sleep 300; kill 'KILL', getppid(); exit 0 }

for my $k (1, 2) {   # 1. A die (the alarm timeout) while the complete answer waits:
    # in the socket ($k 1) or in the driver buffer, not parsed ($k 2).
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('BEGIN');
    at_step($k, sub { die "timeout\n" });
    my $res = eval { $c->query('X:rows=3,tag,z,oncancel=late') };
    my $err = $@; unwrap();
    check(!$res && $err eq "timeout\n", "die $k: the caller's die comes through, got: $err");
    check($c->transaction_status eq 'active', "die $k: the transaction stays usable, got " . $c->transaction_status);
    check(is42($c), "die $k: the next statement reads its own answer ($@)");
    check(eval { $c->query('COMMIT'); 1 }, "die $k: COMMIT commits ($@)");
    $c->disconnect;
    my $rep = report($pid, $r);
    check(cancels($rep) == 0, "die $k: no CancelRequest after the complete answer: @$rep");
    print "ok #1066 die with the complete answer " . ($k == 1 ? 'in the socket' : 'in the buffer') . ": no cancel\n";
}

{   # 2. cancel() while the complete answer is in the buffer: nothing is
    # sent, and the statement ends as normal.
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('BEGIN');
    my ($ret, $held);
    at_step(2, sub { $ret = $_[0]->cancel; $held = $_[0]{hold} ? 1 : 0 });
    my $res = eval { $c->query('X:rows=3,tag,z,oncancel=late') };
    unwrap();
    check($ret && $held, 'cancel buffered: cancel() returns true and holds the request');
    check($res && @{ $res->{rows} } == 3, "cancel buffered: the statement returns its rows ($@)");
    check(!$c->{hold}, 'cancel buffered: the held cancel is void after the Z');
    check($c->transaction_status eq 'active' && is42($c), 'cancel buffered: the transaction and the session stay usable');
    $c->disconnect;
    my $rep = report($pid, $r);
    check(cancels($rep) == 0, "cancel buffered: no CancelRequest: @$rep");
    print "ok #1066 cancel() with the complete answer in the buffer: held, then void\n";
}

{   # 3. cancel() while the reader waits on the server: sent at once.
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    my ($ret, $sent);
    local $SIG{ALRM} = sub { $ret = $c->cancel; $sent = $c->{cancel_sent} };
    ualarm(400_000);
    my $res = eval { $c->query('X:oncancel=cancelled') };
    my $err = $@; ualarm(0);
    check($ret && $sent, 'cancel waiting: the request goes out inside cancel()');
    check(!$res && $err =~ /Query was cancelled/ && ref $err && ($err->sqlstate // '') eq '57014',
        "cancel waiting: the statement fails with 57014, got: $err");
    check(is42($c), 'cancel waiting: the session stays usable');
    $c->disconnect;
    check(cancels(report($pid, $r)) == 1, 'cancel waiting: one CancelRequest');
    print "ok #1066 cancel() while the reader waits on the server: sent at once\n";
}

{   # 4. cancel() with bytes in the buffer but no Z: held, then sent at the
    # probe miss. The same for a die (the drain holds the cancel).
    for my $how ('cancel', 'die') {
        my ($port, $pid, $r) = fake();
        my $c = conn($port);
        my $sent_then;
        at_step(2, sub { if ($how eq 'die') { die "timeout\n" } $_[0]->cancel; $sent_then = $_[0]{cancel_sent} });
        my $res = eval { $c->query('X:rows=3,oncancel=cancelled') };
        my $err = $@; unwrap();
        check(!$sent_then, 'probe miss: cancel() sends nothing while bytes wait') if $how eq 'cancel';
        check(!$res && ($how eq 'die' ? $err eq "timeout\n" : $err =~ /Query was cancelled/),
            "probe miss ($how): the statement fails, got: $err");
        check($c->{cancel_sent}, "probe miss ($how): the cancel went out");
        check(is42($c), "probe miss ($how): the session stays usable");
        $c->disconnect;
        check(cancels(report($pid, $r)) == 1, "probe miss ($how): one CancelRequest");
    }
    print "ok #1066 a held cancel goes out at the first probe miss\n";
}

{   # 5. The byte bound and the read-time bound: a server that sends rows
    # without end never gives a probe miss.
    for my $bound ('bytes', 'time') {
        local $Smart::Wire::Client::HOLD_PROBE = 5;
        local $Smart::Wire::Client::HOLD_HARD_CAP = 1e9;
        local $Smart::Wire::Client::HOLD_MAX_BYTES = $bound eq 'bytes' ? 300_000 : 1e15;
        local $Smart::Wire::Client::HOLD_MAX_READ  = $bound eq 'time' ? 0.3 : 1e9;
        my ($port, $pid, $r) = fake();
        my $c = conn($port);
        # The time bound needs a slow answer: a fast host reads the flood
        # in less read time than the bound.
        my $st = $c->query_stream($bound eq 'time' ? 'X:trickle,oncancel=cancelled' : 'X:flood,oncancel=cancelled');
        $st->next_row for 1 .. 3;
        check($c->cancel && $c->{hold} && !$c->{cancel_sent}, "bound $bound: the cancel is held while rows wait");
        my $n = 0;
        my $ok = eval { $n++ while $st->next_row; 1 };
        check(!$ok && $@ =~ /Query was cancelled/, "bound $bound: the stream ends with the cancel error, got: $@");
        check(is42($c), "bound $bound: the session stays usable");
        $c->disconnect;
        my $rep = report($pid, $r);
        check(cancels($rep) == 1 && !grep({ $_ eq 'flood ended' } @$rep), "bound $bound: the cancel went out: @$rep");
    }
    print "ok #1066 a held cancel goes out at the byte bound and at the read-time bound\n";
}

{   # 6. The wall-clock bound with a paused consumer. Perl has no timer of
    # its own, so each entry of the driver checks the bound: a fetch, the
    # next statement (refused as busy), check_held_cancel.
    for my $entry ('fetch', 'statement', 'check') {
        local $Smart::Wire::Client::HOLD_PROBE = 5;
        local $Smart::Wire::Client::HOLD_HARD_CAP = 0.5;
        my ($port, $pid, $r) = fake();
        my $c = conn($port);
        my $st = $c->query_stream('X:rows=500,oncancel=cancelled');
        $st->next_row;
        check($c->cancel && $c->{hold} && !$c->{cancel_sent}, "cap $entry: held");
        check($c->check_held_cancel == 1 && !$c->{cancel_sent}, "cap $entry: still held before the bound");
        sleep 0.7;
        if    ($entry eq 'fetch')     { check($st->next_row, 'cap fetch: the buffered row comes') }
        elsif ($entry eq 'statement') { check(!eval { $c->query('SELECT 42'); 1 } && $@ =~ /^busy/, "cap statement: busy, got $@") }
        else                          { check($c->check_held_cancel == 0, 'cap check: not held any more') }
        check($c->{cancel_sent}, "cap $entry: the cancel went out at the bound");
        my $ok = eval { 1 while $st->next_row; 1 };
        check(!$ok && $@ =~ /Query was cancelled/, "cap $entry: the stream ends with the cancel error, got: $@");
        check(is42($c), "cap $entry: the session stays usable");
        $c->disconnect;
        check(cancels(report($pid, $r)) == 1, "cap $entry: one CancelRequest");
    }
    print "ok #1066 the 30 s bound is applied at a fetch, at the next statement and at check_held_cancel\n";
}

{   # 7. The cancel crosses the complete answer inside a transaction: the
    # late 'E' and 'Z' are read at once. Die path and cancel() path.
    for my $how ('die', 'cancel') {
        my ($port, $pid, $r) = fake();
        my $c = conn($port);
        $c->query('BEGIN');
        @warned = ();
        at_step(2, sub { die "timeout\n" if $how eq 'die'; $_[0]->cancel });
        my $res = eval { $c->query('X:rows=3,tag,oncancel=z+late') };
        my $err = $@; unwrap();
        if ($how eq 'die') { check(!$res && $err eq "timeout\n", "late E (die): the timeout error, got: $err") }
        else {
            check(!$res && ref $err && ($err->sqlstate // '') eq '57014' && $err =~ /after the end/,
                "late E (cancel): SQLSTATE 57014, got: $err");
        }
        check((grep { /cancel request reached the server after the statement had ended/ } @warned) == 1,
            "late E ($how): one WARNING");
        check($c->{s} && $c->transaction_status eq 'failed', "late E ($how): open, transaction failed");
        check(!eval { $c->query('SELECT 42'); 1 } && $@ =~ /25P02/, "late E ($how): the next statement is refused (25P02), got: $@");
        check(!eval { $c->query('COMMIT'); 1 } && $@ =~ /40000/, "late E ($how): COMMIT reports 40000, got: $@");
        check($c->transaction_status eq 'idle' && is42($c), "late E ($how): then the session is in step ($@)");
        $c->disconnect;
        my $rep = report($pid, $r);
        check(cancels($rep) == 1 && !grep({ $_ eq 'seen COMMIT' } @$rep), "late E ($how): one cancel, COMMIT never sent: @$rep");
    }
    print "ok #1066 a late 'E' after the Z: read at once, transaction failed, COMMIT is 40000\n";
}

{   # 8. The late 'E' comes after the wait: the next statement reads it
    # first and never as its own answer.
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('BEGIN');
    at_step(2, sub { $_[0]->cancel });
    my $res = eval { $c->query('X:rows=3,tag,oncancel=z+wait1.5+late') };
    unwrap();
    check($res && @{ $res->{rows} } == 3, "late E later: the statement itself ends as normal ($@)");
    sleep 2.2;
    @warned = ();
    check(!eval { $c->query('SELECT 42'); 1 } && $@ =~ /25P02/, "late E later: the next statement is refused, got: $@");
    check((grep { /after the statement had ended/ } @warned) == 1, 'late E later: one WARNING');
    check(!eval { $c->query('COMMIT'); 1 } && $@ =~ /40000/, "late E later: COMMIT reports 40000, got: $@");
    check($c->{s} && is42($c) && is42($c), "late E later: the session is in step ($@)");
    $c->disconnect;
    my $rep = report($pid, $r);
    check((grep { $_ eq 'seen SELECT 42' } @$rep) == 2, "late E later: the refused statement was not sent: @$rep");
    print "ok #1066 a late 'E' found by the next statement: read first, session in step\n";
}

{   # 9. The drain applies the verdict rules of the main loop to a COMMIT.
    my %want = (rollbacktag => qr/40000/, ignored => qr/COMMIT ignored/, cancelled => qr/08007/);
    for my $mode (sort keys %want) {
        my ($port, $pid, $r) = fake();
        my $c = conn($port);
        $c->query('BEGIN');
        $c->query("X:arm=$mode");
        my $ok = eval { local $SIG{ALRM} = sub { die "timeout\n" }; ualarm(400_000); $c->query('COMMIT'); 1 };
        my $err = $@; ualarm(0);
        check(!$ok && $err =~ $want{$mode} && $err =~ /timeout/, "drain $mode: got: $err");
        check($err =~ /40000/, "drain $mode: SQLSTATE 40000") if $mode ne 'cancelled';
        check($c->transaction_status eq 'idle' && is42($c), "drain $mode: idle and in step");
        $c->disconnect;
        my $rep = report($pid, $r);
        check(cancels($rep) == 1, "drain $mode: one CancelRequest: @$rep");
        check((grep { $_ eq 'seen ROLLBACK' } @$rep) == 1, "drain cancelled: ROLLBACK follows: @$rep") if $mode eq 'cancelled';
    }
    print "ok #1066 a drained COMMIT: ROLLBACK tag and COMMIT ignored are 40000, no tag is 08007\n";
}

{   # 10. A probe read loses no byte when a signal arrives, and a die inside
    # it restores the blocking mode of the socket.
    socketpair(my $a, my $b, Socket::AF_UNIX(), Socket::SOCK_STREAM(), 0) or die $!;
    bless $a, 'IO::Socket::INET';
    my $c = bless { s => $a, rbuf => '', rpos => 0 }, 'Smart::Wire::Client';
    my $kid = fork // die;
    if (!$kid) { sleep 0.6; syswrite($b, 'abc'); sleep 1.2; syswrite($b, 'def'); exit 0 }
    my $hits = 0;
    my $got = do { local $SIG{ALRM} = sub { $hits++ }; ualarm(100_000, 100_000); my $g = $c->_probe_read(10); ualarm(0); $g };
    check($hits >= 1 && $got == 3 && $c->{rbuf} eq 'abc', "probe: a signal does not end the wait (hits $hits, got $got)");
    check($a->blocking, 'probe: the blocking mode is restored');
    my $ok = eval { local $SIG{ALRM} = sub { die "boom\n" }; ualarm(200_000); $c->_probe_read(10); 1 };
    ualarm(0);
    check(!$ok && $@ eq "boom\n" && $a->blocking, 'probe: a die restores the blocking mode');
    check($c->_probe_read(10) == 3 && $c->{rbuf} eq 'abcdef', "probe: no byte lost or reordered ($c->{rbuf})");
    check($c->_probe_read(0.05) == -1, 'probe: a miss is -1');
    waitpid($kid, 0);
    close $b;
    check($c->_probe_read(1) == 0, 'probe: EOF is 0');
    print "ok #1066 probe read: signal-safe, no byte lost, blocking mode restored\n";
}

{   # 11. A close before the Z sends the held cancel first.
    local $Smart::Wire::Client::HOLD_PROBE = 5;
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    my $st = $c->query_stream('X:rows=500');
    $st->next_row;
    check($c->cancel && $c->{hold} && !$c->{cancel_sent}, 'close: held');
    $c->_close_quietly;
    my $rep = report($pid, $r);
    my ($ci) = grep { $rep->[$_] eq 'cancel' } 0 .. $#$rep;
    my ($ei) = grep { $rep->[$_] eq 'eof' } 0 .. $#$rep;
    check(defined $ci && defined $ei && $ci < $ei, "close: the held cancel goes out before the close: @$rep");
    $st->{done} = 1;
    print "ok #1066 a close before the Z sends the held cancel first\n";
}

{   # 12. Position not known (an external-table exchange): cancel, then close.
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    at_step(2, sub { $_[0]{resync} = undef; die "timeout\n" });
    my $ok = eval { $c->query('X:rows=3'); 1 };
    unwrap();
    check(!$ok && $@ eq "timeout\n" && !$c->{s}, "unknown position: closed, got: $@");
    my $rep = report($pid, $r);
    my ($ci) = grep { $rep->[$_] eq 'cancel' } 0 .. $#$rep;
    my ($ei) = grep { $rep->[$_] eq 'eof' } 0 .. $#$rep;
    check(defined $ci && defined $ei && $ci < $ei, "unknown position: cancel before the close: @$rep");
    print "ok #1066 a close at an unknown position sends the cancel first\n";
}

{   # 13. An external-table load that sends its file: the cancel goes at once.
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    my $st = $c->query_stream('X:rows=500,oncancel=cancelled');
    $st->next_row;
    { local $c->{ext_sending} = 1; check($c->cancel && $c->{cancel_sent} && !$c->{hold}, 'file send: at once') }
    eval { 1 while $st->next_row };
    # After a Z nothing runs: cancel() sends nothing.
    check(!$c->cancel, 'idle: cancel() sends nothing');
    $c->disconnect;
    check(cancels(report($pid, $r)) == 1, 'file send: one CancelRequest');
    print "ok #1066 cancel() during a file send goes at once; idle cancel() sends nothing\n";
}

if (eval { require DBI; 1 }) {   # 14. DBI: cancel on a handle that does not run does nothing.
    my ($port, $pid, $r) = fake();
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
                           { RaiseError => 0, PrintError => 0 }) or die DBI->errstr;
    my $a = $dbh->prepare('X:rows=500,oncancel=cancelled');
    my $b = $dbh->prepare('SELECT 42');
    $a->execute;
    $a->fetchrow_arrayref;
    my $client = $dbh->{sw_client};
    check(!$b->cancel && !$client->{hold} && !$client->{cancel_sent}, 'DBI: cancel on another handle does nothing');
    check($a->cancel && ($client->{hold} || $client->{cancel_sent}), 'DBI: cancel on the running handle works');
    1 while $a->fetchrow_arrayref;
    check(($a->errstr // '') =~ /Query was cancelled/ && ($a->state // '') eq '57014', 'DBI: the fetch fails with 57014, got ' . ($a->errstr // ''));
    check($dbh->ping, 'DBI: the session stays usable');
    $dbh->disconnect;
    check(cancels(report($pid, $r)) == 1, 'DBI: one CancelRequest');
    print "ok #1066 DBI: \$sth->cancel acts only on the handle that runs\n";
}
else { print "skip #1066 DBI checks: DBI is not installed\n" }

kill 'KILL', $watchdog; waitpid($watchdog, 0);
if ($fail) { print "FAILED: $fail check(s)\n"; exit 1 }
print "[OK] late_cancel_1066_test\n";

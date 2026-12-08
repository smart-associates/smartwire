#!/usr/bin/env perl
# Test for #188: on a timeout or an interrupt while a statement runs, the
# driver must not close the socket (NPS 7.2 restarts when a client closes
# mid-query). It sends the NPS CancelRequest on a new connection, waits until
# the server closes that connection, drains the answer to 'Z' within one
# deadline, and closes only if that fails.
#
# Offline: a forked loopback fake appliance does the login (with
# BackendKeyData 'K'), answers queries by scenario, and accepts the 16-byte
# CancelRequest on a second connection to the same port. It reports what it
# saw through a pipe.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(time sleep ualarm);

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }

use constant { PID => 4242, KEY => 0x5eed1234 };
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
my $A42 = msg('T', pack('n', 1) . "?column?\0" . pack('l> n l> C', 23, 4, -1, 0))
        . msg('D', "\x80" . pack('l>', 6) . '42') . msg('C', "SELECT 1\0") . msg('Z');
my $CANCELLED = msg('E', "ERROR:  Query was cancelled.\n\0") . msg('Z');
sub ok_tag { msg('C', "$_[0]\0") . msg('Z') }

# The fake appliance. $scenario: SLOW, LATE, BEGIN, TRICKLE, QUICK.
sub fake {
    my ($scenario) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if ($pid) { close $w; close $ls; return ($port, $pid, $r) }
    close $r;
    my (@report, @timers, $main, $mbuf, $pending, $applied, $cancels, $trickle, $trickle_head);
    my $sel = IO::Select->new($ls);
    my $end = time + 30;
    my $put = sub { my $c = shift; return syswrite($main, $c) if $main };
    my $rd = sub { my ($c, $n) = @_; my $b = '';
        while (length $b < $n) { my $g = sysread($c, $b, $n - length $b, length $b); last unless $g } $b };
    $cancels = 0;
    while (time < $end) {
        my $now = time;
        for my $t (grep { $_->[0] <= $now } @timers) { $t->[1]->() }
        @timers = grep { $_->[0] > $now } @timers;
        if ($trickle && $trickle <= $now) {
            syswrite($main, $trickle_head ? 'x' : "N\xff\xff\xff\xff" . pack('N', 1000))
                or do { push @report, 'eof' unless grep { $_ eq 'eof' } @report; last };
            $trickle_head = 1;    # then one body byte per 0.2 s: only the deadline ends it
            $trickle = $now + 0.2;
        }
        for my $c ($sel->can_read(0.02)) {
            if ($c == $ls) {
                my $n = $ls->accept;
                my $head = $rd->($n, 8);
                my ($len, $code) = unpack('l> l>', $head);
                if ($len == 16 && $code == 80877102) {
                    my ($p, $k) = unpack('l> l>', $rd->($n, 8));
                    push @report, "cancel $p $k"; $cancels++;
                    if ($scenario eq 'SLOW' && $pending) { $put->($CANCELLED); $pending = undef; close $n }
                    elsif ($scenario eq 'BEGIN' && $pending) { $put->(ok_tag('BEGIN')); $pending = undef; close $n }
                    elsif ($scenario eq 'TRICKLE') { $trickle = time; $pending = undef; close $n }
                    elsif ($scenario eq 'DEAF') {    # the first cancel is lost, the second is obeyed
                        if ($cancels >= 2 && $pending) { $put->($CANCELLED); $pending = undef }
                        close $n;
                    }
                    elsif ($scenario eq 'LATE') {
                        if ($pending) { $put->(ok_tag('SELECT 0')); $pending = undef }
                        push @timers, [time + 1.0, sub { $applied = 1; close $n }];
                    }
                    else { push @timers, [time + 1.0, sub { $applied = 1; close $n }] }
                    next;
                }
                # login: handshake frames until CLIENT_DONE (1000), no answer to it
                my $buf = $head;
                while (1) {
                    $buf .= $rd->($n, 4 - length $buf) if length $buf < 4;
                    my $l = unpack('N', $buf);
                    my $p = substr($buf, 4) . $rd->($n, $l - length $buf); $buf = '';
                    last if unpack('n', $p) == 1000;
                    syswrite($n, 'N');
                }
                syswrite($n, 'R' . pack('N', 0) . msg('K', pack('l> l>', PID, KEY)) . msg('Z'));
                $main = $n; $mbuf = ''; $sel->add($n);
                next;
            }
            my $g = sysread($c, $mbuf, 65536, length $mbuf);
            if (!$g) { push @report, 'eof'; $sel->remove($c); $main = undef; $end = 0; last }
            while ($mbuf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
                my $sql = $2; substr($mbuf, 0, length($1) + length($2) + 1, '');
                push @report, "seen $sql";
                if ($sql =~ /^set /) { $put->(ok_tag('SET VARIABLE')) }
                elsif ($sql eq 'SLOW' || $sql eq 'BEGIN' || $sql eq 'TRICKLE' || $sql eq 'LATE' || $sql eq 'DEAF') { $pending = $sql }
                elsif ($sql eq 'QUICK') { push @timers, [time + 0.3, sub { $put->(ok_tag('SELECT 0')) }] }
                elsif ($cancels && !$applied && $scenario =~ /^(?:LATE|QUICK|TRICKLE)$/) {
                    push @report, "hit $sql"; $put->($CANCELLED)
                }
                elsif ($sql eq 'SELECT 42') { $put->($A42) }
                else { $put->(ok_tag($sql)) }
            }
        }
    }
    print {$w} join("\n", @report), "\n"; close $w; exit 0;
}

sub report { my ($pid, $r) = @_; waitpid($pid, 0); local $/; my $t = <$r> // ''; return [split /\n/, $t] }
sub conn { Smart::Wire::Client->connect(host => '127.0.0.1', port => $_[0], database => 'D', user => 'u', password => 'p') }
sub with_alarm {    # run $code with an alarm after $secs that dies "timeout\n"
    my ($secs, $code) = @_;
    my $r = eval { local $SIG{ALRM} = sub { die "timeout\n" }; ualarm($secs * 1e6); my $v = $code->(); ualarm(0); $v };
    ualarm(0);
    return ($r, $@);
}
my $watchdog = fork // die; if (!$watchdog) { sleep 150; kill 'KILL', getppid(); exit 0 }

{   # 1. alarm timeout mid-query: cancel with the login key, drain, the connection stays.
    my ($port, $pid, $r) = fake('SLOW');
    my $c = conn($port);
    my (undef, $err) = with_alarm(0.5, sub { $c->query('SLOW') });
    check($err eq "timeout\n", "timeout: the caller's die must come through, got: $err");
    my $res = eval { $c->query('SELECT 42') };
    check($res && $res->{rows}[0][0] eq '42', "timeout: next query must return 42 ($@)");
    $c->disconnect;
    my $rep = report($pid, $r);
    check((grep { $_ eq 'cancel ' . PID . ' ' . KEY } @$rep) == 1, "timeout: one CancelRequest with the login key: @$rep");
    print "ok #188 alarm timeout mid-query: CancelRequest sent, drained, next query = 42\n";
}
{   # 2. cancel() from a timer (signal handler): the statement fails with the server error.
    my ($port, $pid, $r) = fake('SLOW');
    my $c = conn($port);
    check(!$c->cancel, 'idle: cancel() must send nothing when no statement runs');
    my $ret;
    local $SIG{ALRM} = sub { $ret = $c->cancel };
    ualarm(300_000);
    my $res = eval { $c->query('SLOW') };
    my $err = $@;
    ualarm(0);
    check($ret, 'cancel(): must return true');
    check($err =~ /Query was cancelled/, "cancel(): statement must fail with the server error, got: $err");
    $res = eval { $c->query('SELECT 42') };
    check($res && $res->{rows}[0][0] eq '42', "cancel(): next query must return 42 ($@)");
    $c->disconnect;
    my $rep = report($pid, $r);
    check((grep { /^cancel/ } @$rep) == 1, "cancel(): one CancelRequest expected: @$rep");
    print "ok #188 cancel() from a timer: statement cancelled, next query = 42\n";
}
{   # 3. late cancel: the statement ends on its own as the cancel arrives; the
    # server applies the cancel 1 s later. The next statement must not be hit.
    my ($port, $pid, $r) = fake('LATE');
    my $c = conn($port);
    my (undef, $err) = with_alarm(0.5, sub { $c->query('LATE') });
    check($err eq "timeout\n", "late: timeout expected, got: $err");
    my $res = eval { $c->query('SELECT 42') };
    check($res && $res->{rows}[0][0] eq '42', "late: next query must get its own answer ($@)");
    $c->disconnect;
    my $rep = report($pid, $r);
    check(!grep({ /^hit/ } @$rep), "late: the cancel hit the next statement: @$rep");
    print "ok #188 late cancel: the driver waits for the cancel socket, next query = 42\n";
}
{   # 4. the cancel lands after BEGIN completed: the driver rolls back.
    my ($port, $pid, $r) = fake('BEGIN');
    my $c = conn($port);
    my (undef, $err) = with_alarm(0.5, sub { $c->query('BEGIN') });
    check($err eq "timeout\n", "begin: timeout expected, got: $err");
    my $res = eval { $c->query('SELECT 42') };
    check($res && $res->{rows}[0][0] eq '42', "begin: next query = 42 ($@)");
    $c->disconnect;
    my @seen = map { /^seen (.*)/ ? $1 : () } @{ report($pid, $r) };
    check("@seen[-2,-1]" eq 'ROLLBACK SELECT 42', "begin: ROLLBACK must follow, got: @seen");
    print "ok #188 cancel after BEGIN completed: the driver sent ROLLBACK\n";
}
{   # 4b. (#237) a timeout cancels a statement inside the caller's transaction.
    # The server aborts the transaction, so the drain must mark it failed: the
    # next statement is refused before the send, and COMMIT is not success.
    my ($port, $pid, $r) = fake('SLOW');
    my $c = conn($port);
    $c->query('begin');
    my (undef, $err) = with_alarm(0.5, sub { $c->query('SLOW') });
    check($err eq "timeout\n", "tx: timeout expected, got: $err");
    check($c->transaction_status eq 'failed', 'tx: the cancelled statement must leave the transaction failed, got '
          . $c->transaction_status);
    my $res = eval { $c->query('SELECT 42') };
    check(!$res && $@ =~ /25P02/, "tx: the next statement must be refused with 25P02 ($@)");
    my $ok = eval { $c->query('ROLLBACK'); 1 };
    check($ok && $c->transaction_status eq 'idle', "tx: ROLLBACK must end the transaction ($@)");
    $c->disconnect;
    my @seen = map { /^seen (.*)/ ? $1 : () } @{ report($pid, $r) };
    check("@seen[-3..-1]" eq 'begin SLOW ROLLBACK', "tx: SELECT 42 must not be sent: @seen");
    print "ok #237 a cancelled statement inside a transaction marks it failed\n";
}
{   # 5. cancel() from a timer as the statement ends by itself (F2 addendum 3).
    my ($port, $pid, $r) = fake('QUICK');
    my $c = conn($port);
    local $SIG{ALRM} = sub { $c->cancel };
    ualarm(290_000);
    my $q = eval { $c->query('QUICK') };
    my $res = eval { $c->query('SELECT 42') };
    ualarm(0);
    check($res && $res->{rows}[0][0] eq '42', "race: the next statement must get its own answer ($@)");
    $c->disconnect;
    my $rep = report($pid, $r);
    check(!grep({ /^hit/ } @$rep), "race: the cancel hit the next statement: @$rep");
    print "ok #188 cancel() racing the end of a statement: next query = 42\n";
}
{   # 6. a trickling server: the drain ends at its deadline and closes.
    no warnings "once";
    local $Smart::Wire::Client::DRAIN_SECONDS = 2;
    my ($port, $pid, $r) = fake('TRICKLE');
    my $c = conn($port);
    my $t0 = time;
    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    my (undef, $err) = with_alarm(0.5, sub { $c->query('TRICKLE') });
    my $el = time - $t0;
    check($err eq "timeout\n", "trickle: timeout expected, got: $err");
    check($el > 2 && $el < 5, sprintf('trickle: the drain must end at its deadline, took %.2f s', $el));
    my $res = eval { $c->query('SELECT 42') };
    check(!$res && $@ =~ /closed/, "trickle: the connection must be closed, got: $@");
    my $rep = report($pid, $r);
    check((grep { $_ eq 'eof' } @$rep) == 1, "trickle: the server must see the close: @$rep");
    printf "ok #188 trickling server: drain stopped after %.1f s and closed the connection\n", $el;
}
{   # 7. F2 addendum 4: the first cancel is lost. At half the drain deadline
    # the driver sends it again; the call ends and the connection stays open.
    no warnings "once";
    local $Smart::Wire::Client::DRAIN_SECONDS = 4;
    my ($port, $pid, $r) = fake('DEAF');
    my $c = conn($port);
    my $t0 = time;
    my (undef, $err) = with_alarm(0.5, sub { $c->query('DEAF') });
    my $el = time - $t0;
    check($err eq "timeout\n", "deaf: timeout expected, got: $err");
    check($el < 4.4, sprintf('deaf: the second cancel must end the drain before the deadline, took %.2f s', $el));
    my $res = eval { $c->query('SELECT 42') };
    check($res && $res->{rows}[0][0] eq '42', "deaf: the connection must stay open ($@)");
    $c->disconnect;
    my $rep = report($pid, $r);
    check((grep { /^cancel/ } @$rep) == 2, "deaf: two CancelRequests expected: @$rep");
    printf "ok #188 lost first cancel: resent at half the deadline after %.1f s, next query = 42\n", $el;
}
{   # 8. F2 addendum 4: disconnect() from a signal handler while a query runs
    # cancels first; the query ends with the server error, then the socket closes.
    my ($port, $pid, $r) = fake('SLOW');
    my $c = conn($port);
    local $SIG{ALRM} = sub { $c->disconnect };
    ualarm(300_000);
    my $res = eval { $c->query('SLOW') };
    my $err = $@;
    ualarm(0);
    check($err =~ /Query was cancelled/, "disconnect: the query must end with the cancel error, got: $err");
    check(!eval { $c->query('SELECT 42'); 1 } && $@ =~ /closed/, "disconnect: the connection must be closed after the query, got: $@");
    my $rep = report($pid, $r);
    my ($ci) = grep { $rep->[$_] =~ /^cancel/ } 0 .. $#$rep;
    my ($ei) = grep { $rep->[$_] eq 'eof' } 0 .. $#$rep;
    check(defined $ci && defined $ei && $ci < $ei, "disconnect: the cancel must come before the close: @$rep");
    print "ok #188 disconnect from a signal handler mid-query: cancelled before the close\n";
}
{   # 9. A die from SIGINT mid-query: after the drain the driver restores the
    # caller's pending alarm, and a second SIGINT noted during the drain is
    # raised again when the statement has ended.
    no warnings "once";
    local $Smart::Wire::Client::DRAIN_SECONDS = 4;
    my ($port, $pid, $r) = fake('DEAF');    # the drain lasts about 2 s
    my $c = conn($port);
    my ($ints, $fired) = (0, 0);
    local $SIG{INT}  = sub { $ints++; die "int\n" };
    local $SIG{ALRM} = sub { $fired = 1 };
    my $parent = $$;
    my $kid = fork // die; if (!$kid) { select(undef, undef, undef, 0.5); kill 'INT', $parent;
                                        select(undef, undef, undef, 1.0); kill 'INT', $parent; exit 0 }
    alarm 4;
    my $t0 = time;
    my $res = eval { $c->query('DEAF'); 1 };
    my $err = $@;
    waitpid($kid, 0);
    check(!$res && $err eq "int\n", "sigint: the caller's die must come through, got: $err");
    check($ints == 2, "sigint: the second SIGINT must be raised after the drain, handler ran $ints times");
    select(undef, undef, undef, 0.1) while !$fired && time - $t0 < 6;
    alarm 0;
    check($fired, 'sigint: the caller\'s pending alarm must be restored after the drain');
    my $q = eval { $c->query('SELECT 42') };
    check($q && $q->{rows}[0][0] eq '42', "sigint: next query = 42 ($@)");
    $c->disconnect;
    report($pid, $r);
    print "ok #188 SIGINT mid-query: pending alarm restored, second SIGINT raised after the drain\n";
}
kill 'KILL', $watchdog;
exit($fail ? 1 : 0);

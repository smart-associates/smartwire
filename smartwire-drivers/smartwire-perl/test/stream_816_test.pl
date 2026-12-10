#!/usr/bin/env perl
# Test for #816: DBI fetch reads rows from the socket as the caller asks.
#
# Offline: a forked loopback fake appliance does the login, answers queries
# by name, sends rows without blocking from a queue of whole messages, and
# obeys the cancel request on a second connection (it drops the rows not yet
# sent and answers "Query was cancelled."), as NPS does. An early finish
# must never send that cancel while rows flow: on NPS 7.2 that is the likely
# cause of an appliance restart in a live test (2026-12-09). It reports what it
# saw through a pipe.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use Smart::Wire::Client;
use Smart::Wire::ErrorRules;
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(time sleep ualarm);

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $fail++; warn "FAILED: $msg\n" }

use constant { PID => 4242, KEY => 0x5eed1234 };
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
my $T1 = msg('T', pack('n', 1) . "N\0" . pack('l> n l> C', 23, 4, -1, 0));
sub row { my $v = shift; return msg('D', "\x80" . pack('l>', 4 + length $v) . $v) }
my $CANCELLED = msg('E', "ERROR:  Query was cancelled.\n\0") . msg('Z');
sub ok_tag { msg('C', "$_[0]\0") . msg('Z') }

# Queries the fake knows:
#   ROWS n         n rows, then the tag; rows go out as the client reads them
#   PAUSE k s n    k rows, s seconds of silence, then the rest of n rows
#   STALL k        k rows, then silence; the cancel is obeyed
#   DEAF k         k rows, then silence; every cancel is ignored
#   DROP k         k rows, then the server closes the socket
#   DRIP n g       n rows, one every g seconds (a slow, live server)
#   JUNK k n       k rows, a bad 'Y' frame (a decode error), the rest of n rows
#   BAD / ODD      a server error that a rule maps (42P01) / that no rule maps
sub fake {
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if ($pid) { close $w; close $ls; return ($port, $pid, $r) }
    close $r;
    my (@report, $main, $mbuf, @out, $off, $gen);
    my $sel = IO::Select->new($ls);
    # #857: a long life; under host load the 1,000,000-row drain of case 6
    # must never reach the end of the fake. The watchdog still ends a hang.
    my $end = time + 150;
    $SIG{TERM} = sub { $end = 0 };    # the parent asks for the report
    my $rd = sub { my ($c, $n) = @_; my $b = '';
        while (length $b < $n) { my $g = sysread($c, $b, $n - length $b, length $b); last unless $g } $b };
    $off = 0;
    my $qlen = sub { my $l = 0; $l += length $_ for @out; $l };
    while (time < $end) {
        # produce rows lazily: at most 64 KB waits in the queue
        if ($gen && !$gen->{silent} && time >= ($gen->{resume} // 0) && $qlen->() < 65536) {
            # #857: the rows of one batch go out as ONE string; a list item
            # per row made the fake slower than the driver.
            my $batch = '';
            for (1 .. 200) {
                if ($gen->{sent} >= $gen->{n}) {
                    $batch .= ok_tag("SELECT $gen->{n}") unless $gen->{drop};
                    push @report, 'drop' if $gen->{drop};
                    $gen->{drop} ? ($gen->{close} = 1) : ($gen = undef);
                    last;
                }
                $batch .= row($gen->{sent}++);
                $batch .= msg('Y', 'x') if defined $gen->{junk_at} && $gen->{sent} == $gen->{junk_at};
                if ($gen->{drip}) { $gen->{resume} = time + $gen->{drip}; last }
                if (defined $gen->{stop_at} && $gen->{sent} == $gen->{stop_at}) {
                    $gen->{silent} = 1 if $gen->{stall};
                    $gen->{resume} = time + $gen->{pause} if $gen->{pause};
                    delete $gen->{stop_at};
                    last;
                }
            }
            push @out, $batch if length $batch;
        }
        if ($main && @out) {
            my $sw = IO::Select->new($main);
            while (@out && $sw->can_write(0)) {
                my $n = syswrite($main, $out[0], length($out[0]) - $off, $off);
                last unless $n;
                $off += $n;
                if ($off == length $out[0]) { shift @out; $off = 0 }
            }
        }
        if ($gen && $gen->{close} && !@out) { close $main; $sel->remove($main); $main = undef; $gen = undef }
        # #857: wait for a read OR for room to write, and do not wait at all
        # while the generator can make rows. The old loop slept up to 10 ms
        # per 200 rows (about 20,000 rows/s), so the 1,000,000-row drain of
        # case 6 took more than 50 s, and under host load the fake reached
        # its 60 s life end mid-drain. The driver was correct; the fake was slow.
        my $can_make = $gen && !$gen->{silent} && !$gen->{close}
            && time >= ($gen->{resume} // 0) && $qlen->() < 65536;
        my $wsel = ($main && @out) ? IO::Select->new($main) : undef;
        my ($rr) = IO::Select->select($sel, $wsel, undef, $can_make ? 0 : 0.01);
        for my $c (@{ $rr || [] }) {
            if ($c == $ls) {
                my $n = $ls->accept;
                my $head = $rd->($n, 8);
                my ($len, $code) = unpack('l> l>', $head);
                if ($len == 16 && $code == 80877102) {
                    my ($p, $k) = unpack('l> l>', $rd->($n, 8));
                    push @report, sprintf('cancel %.2f', time);
                    if ($gen && !$gen->{deaf}) {
                        # keep a message that is half written, drop the rest
                        @out = $off ? ($out[0]) : ();
                        push @out, $CANCELLED;
                        $gen = undef;
                    }
                    close $n;
                    next;
                }
                my $buf = $head;
                while (1) {
                    $buf .= $rd->($n, 4 - length $buf) if length $buf < 4;
                    my $l = unpack('N', $buf);
                    my $p = substr($buf, 4) . $rd->($n, $l - length $buf); $buf = '';
                    # #857: a client that closes during the handshake must
                    # not spin this loop for ever.
                    if (length($p) < 2) { close $n; $n = undef; last }
                    last if unpack('n', $p) == 1000;
                    syswrite($n, 'N');
                }
                next unless $n;
                syswrite($n, 'R' . pack('N', 0) . msg('K', pack('l> l>', PID, KEY)) . msg('Z'));
                $main = $n; $mbuf = ''; $sel->add($n);
                next;
            }
            my $g = sysread($c, $mbuf, 65536, length $mbuf);
            if (!$g) { push @report, sprintf('eof %.2f', time); $sel->remove($c); $main = undef; $gen = undef; next }
            while ($mbuf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
                my $sql = $2; substr($mbuf, 0, length($1) + length($2) + 1, '');
                push @report, "seen $sql";
                if ($sql =~ /^set /i) { push @out, ok_tag('SET VARIABLE') }
                elsif ($sql =~ /^ROWS (\d+)$/) { push @out, $T1; $gen = { n => $1, sent => 0 } }
                elsif ($sql =~ /^PAUSE (\d+) ([\d.]+) (\d+)$/) {
                    push @out, $T1; $gen = { n => $3, sent => 0, stop_at => $1, pause => $2 } }
                elsif ($sql =~ /^(STALL|DEAF) (\d+)$/) {
                    push @out, $T1; $gen = { n => 1e9, sent => 0, stop_at => $2, stall => 1, deaf => $1 eq 'DEAF' } }
                elsif ($sql =~ /^DRIP (\d+) ([\d.]+)$/) { push @out, $T1; $gen = { n => $1, sent => 0, drip => $2 } }
                elsif ($sql =~ /^JUNK (\d+) (\d+)$/) { push @out, $T1; $gen = { n => $2, sent => 0, junk_at => $1 } }
                elsif ($sql =~ /^DROP (\d+)$/) { push @out, $T1; $gen = { n => $1, sent => 0, drop => 1 } }
                elsif ($sql eq 'BAD') { push @out, msg('E', "ERROR:  relation does not exist D.ADMIN.NO_SUCH_TAB_XYZ\n\0") . msg('Z') }
                elsif ($sql eq 'ODD') { push @out, msg('E', "ERROR:  some new server text\n\0") . msg('Z') }
                elsif ($sql eq 'SELECT 42') { push @out, $T1 . row(42) . ok_tag('SELECT 1') }
                else { push @out, ok_tag($sql) }
            }
        }
    }
    print {$w} join("\n", @report), "\n"; close $w; exit 0;
}

sub report { my ($pid, $r) = @_; kill 'TERM', $pid; waitpid($pid, 0); local $/; my $t = <$r> // ''; print STDERR "REPORT: $t" if $ENV{T816_DEBUG}; return [split /\n/, $t] }
sub dbh {
    my ($port, %a) = @_;
    my $h = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
                         { RaiseError => 0, PrintError => 0, %a }) or die $DBI::errstr;
    return $h;
}
my $watchdog = fork // die; if (!$watchdog) { sleep 400; kill 'KILL', getppid(); exit 0 }
{   # 1. #816: the first row arrives before the server has sent the last one.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $t0 = time;
    my $sth = $dbh->prepare('PAUSE 5 1.5 10');
    $sth->execute;
    my $first = $sth->fetchrow_arrayref;
    my $dt = time - $t0;
    check($first && $first->[0] eq '0', 'stream: the first row is right');
    check($dt < 1.0, sprintf('stream: the first row comes before the server pause ends (%.2f s)', $dt));
    my $n = 1;
    $n++ while $sth->fetchrow_arrayref;
    check($n == 10 && !$sth->err, "stream: all 10 rows come, no error (got $n)");
    check($sth->rows == 10, 'stream: rows() gives the fetched count');
    $dbh->disconnect;
    report($pid, $r);
}

{   # 2. #816: memory stays flat. 200000 rows; the driver's read buffer and
    # its row list stay small during the read.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $sth = $dbh->prepare('ROWS 200000');
    my $rv = $sth->execute;
    check($rv == -1, 'stream: execute of a SELECT gives -1 (row count not known yet)');
    my ($n, $maxbuf) = (0, 0);
    my $c = $dbh->{sw_client};
    while (my $row = $sth->fetchrow_arrayref) {
        $n++;
        if ($n % 1000 == 0) {
            my $b = length($c->{rbuf}) - $c->{rpos};
            $maxbuf = $b if $b > $maxbuf;
            check(0, "stream: row list grew to " . scalar(@{ $c->{rq}{res}{rows} })) if $c->{rq}{res} && @{ $c->{rq}{res}{rows} };
        }
    }
    check($n == 200000, "stream: 200000 rows read (got $n)");
    check($maxbuf < 300_000, "stream: unread bytes stay under 300 KB (max $maxbuf)");
    $dbh->disconnect;
    report($pid, $r);
}

{   # 3. #816: early finish outside a transaction: drain, no cancel, no
    # close; the connection takes the next query.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $sth = $dbh->prepare('ROWS 100000');
    $sth->execute;
    $sth->fetchrow_arrayref for 1 .. 10;
    my $t0 = time;
    check($sth->finish, 'finish: true');
    # #857: case 16 proves the drain cost by a count of socket reads. This
    # wall-clock bound only catches a hang, so it allows a loaded host.
    check(time - $t0 < 30, sprintf('finish: the drain ends soon (%.1f s)', time - $t0));
    my $v = $dbh->selectrow_array('SELECT 42');
    check(defined $v && $v == 42, 'finish: the next query on the connection works');
    my $rep = report($pid, $r);
    check(!grep({ /^cancel/ } @$rep), 'finish: no cancel request while rows flow');
    check(!grep({ /^eof/ } @$rep), 'finish: the socket was not closed');
}

{   # 4. #816: early finish inside a transaction: no cancel; the rest is read.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port, AutoCommit => 0);
    my $sth = $dbh->prepare('ROWS 50000');
    $sth->execute;
    $sth->fetchrow_arrayref for 1 .. 10;
    check($sth->finish, 'finish in a transaction: true');
    check($dbh->{sw_client}->transaction_status eq 'active', 'finish in a transaction: it is still active');
    my $v = $dbh->selectrow_array('SELECT 42');
    check(defined $v && $v == 42, 'finish in a transaction: the next query works');
    my $rep = report($pid, $r);
    check(!grep({ /^cancel/ } @$rep), 'finish in a transaction: no cancel request');
    check((grep { /^seen BEGIN/ } @$rep) == 1, 'finish in a transaction: BEGIN went first');
}

{   # 5. #816: a die inside the fetch loop: the handle goes out of scope and
    # drains; the next query works.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    eval {
        my $sth = $dbh->prepare('ROWS 100000');
        $sth->execute;
        while (my $row = $sth->fetchrow_arrayref) { die "caller stops\n" if $row->[0] == 9 }
    };
    check($@ eq "caller stops\n", 'die in the loop: the caller error comes through');
    my $v = $dbh->selectrow_array('SELECT 42');
    check(defined $v && $v == 42, 'die in the loop: the next query works');
    my $rep = report($pid, $r);
    check(!grep({ /^cancel/ } @$rep) && !grep({ /^eof/ } @$rep), 'die in the loop: drain, no cancel, no close');
}

{   # 6. #816 (review of PR #827): a second statement while a stream is
    # open fails with a clear "busy" error and sends nothing. The old way
    # read the rest of the stream into memory: with the common DBI loop
    # "while (fetch) { $dbh->do(...) }" that held every row. Memory must
    # stay flat, so this case streams 1,000,000 rows and checks VmHWM.
    my $hwm = sub { open my $f, '<', '/proc/self/status' or return 0; my ($k) = map { /^VmHWM:\s+(\d+)/ ? $1 : () } <$f>; $k // 0 };
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    $dbh->{PrintError} = 0;
    my $a = $dbh->prepare('ROWS 1000000');
    $a->execute;
    my $n = 0;
    $a->fetchrow_arrayref and $n++ for 1 .. 5;
    check($a->rows == 5, 'rows: the rows fetched so far (got ' . $a->rows . ')');
    my $before = $hwm->();
    my $v = eval { $dbh->selectrow_array('SELECT 42') };
    my $after = $hwm->();
    check(!defined $v && ($dbh->errstr // '') =~ /^busy: a streamed result is open/, 'second statement: the busy error (got ' . ($dbh->errstr // 'none') . ')');
    check(($after - $before) < 20_000, "second statement: memory stays flat (VmHWM +" . ($after - $before) . " KB)");
    check($dbh->ping, 'ping: true while a stream is open');
    $n++ while $n < 1000 && $a->fetchrow_arrayref;
    check($n == 1000 && !$a->err, "second statement: the stream goes on after the busy error (got $n)");
    $a->finish;
    my $w = $dbh->selectrow_array('SELECT 42');
    check(defined $w && $w == 42, 'second statement: it runs after finish');
    $dbh->disconnect;
    report($pid, $r);
}

{   # 7. #816: fetchall_arrayref and selectall still work.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $all = $dbh->selectall_arrayref('ROWS 25');
    check($all && @$all == 25 && $all->[24][0] eq '24', 'selectall: 25 rows');
    my $sth = $dbh->prepare('ROWS 7');
    $sth->execute;
    my $rows = $sth->fetchall_arrayref;
    check(@$rows == 7, 'fetchall_arrayref: 7 rows');
    $dbh->disconnect;
    report($pid, $r);
}

{   # 8. #816: a slow consumer with a short alarm around each fetch reads
    # every row: the time between fetches belongs to the caller.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $sth = $dbh->prepare('ROWS 40');
    $sth->execute;
    my ($n, $err) = (0, '');
    while (1) {
        my $row = eval { local $SIG{ALRM} = sub { die "timeout\n" }; ualarm(300_000);
                         my $x = $sth->fetchrow_arrayref; ualarm(0); $x };
        ualarm(0);
        if ($@) { $err = $@; last }
        last unless $row;
        $n++;
        sleep 0.05;    # the caller's own work: 2 s in all, far over the 0.3 s alarm
    }
    check($n == 40 && !$err, "slow consumer: all 40 rows, no timeout (got $n, '$err')");
    $dbh->disconnect;
    report($pid, $r);
}

{   # 9. #816: a real server stall inside a fetch still times out. The die
    # sends the cancel and drains; the connection stays usable; 57014 maps.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $sth = $dbh->prepare('STALL 5');
    $sth->execute;
    $sth->fetchrow_arrayref for 1 .. 5;
    my $row = eval { local $SIG{ALRM} = sub { die "timeout\n" }; ualarm(500_000);
                     my $x = $sth->fetchrow_arrayref; ualarm(0); $x };
    ualarm(0);
    check(!$row && $sth->err, 'stall: the fetch fails');
    check(($sth->errstr // '') =~ /timeout/, 'stall: the error is the timeout');
    my $v = $dbh->selectrow_array('SELECT 42');
    check(defined $v && $v == 42, 'stall: the connection stays usable');
    check(Smart::Wire::ErrorRules::sqlstate_for('ERROR:  Query was cancelled.') eq '57014',
          'stall: the server cancel text maps to 57014');
    my $rep = report($pid, $r);
    check((grep { /^cancel/ } @$rep) >= 1 && !grep({ /^eof/ } @$rep), 'stall: cancel, no close');
}

{   # 10. #816: the link drops mid-stream: the fetch fails with the driver's
    # error and the connection is closed.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $sth = $dbh->prepare('DROP 20');
    $sth->execute;
    my $n = 0;
    $n++ while $sth->fetchrow_arrayref;
    check($n == 20, "drop: 20 rows before the drop (got $n)");
    check(($sth->errstr // '') =~ /connection closed by server/, 'drop: the driver error text');
    check(!$dbh->{sw_client}{s}, 'drop: the connection is marked closed');
    report($pid, $r);
}

{   # 11. Coordinator rule 1: a disconnect while a statement streams makes
    # the next fetch fail, never read as a normal end of the rows.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $sth = $dbh->prepare('ROWS 100000');
    $sth->execute;
    $sth->fetchrow_arrayref for 1 .. 10;
    $dbh->disconnect;
    my $row = $sth->fetchrow_arrayref;
    check(!$row && $sth->err, 'disconnect: the next fetch fails');
    check(($sth->errstr // '') =~ /closed before the end of the stream/, 'disconnect: the error says why');
    my $rep = report($pid, $r);
    my @seen = grep { /^(?:cancel|eof)/ } @$rep;
    check(@seen == 1 && $seen[0] =~ /^eof/, 'disconnect: the stream was drained, with no cancel, before the close');
}

{   # 12. Coordinator rule 2: finish on a silent server ends near the grace
    # time: the deadline wakes the socket wait itself.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port, sw_drain_timeout => 2);
    my $sth = $dbh->prepare('DEAF 5');
    $sth->execute;
    $sth->fetchrow_arrayref for 1 .. 5;
    my $warn = '';
    local $SIG{__WARN__} = sub { $warn .= $_[0] };
    my $t0 = time;
    my $ok = $sth->finish;
    my $dt = time - $t0;
    check(!$ok && ($sth->errstr // '') =~ /sent nothing for 2 s/, 'silent: finish fails with the reason (got ' . ($sth->errstr // 'none') . ')');
    check(($sth->errstr // '') =~ /may still run the statement/ && ($sth->errstr // '') =~ /rolls back an open transaction/,
          'silent: the error says the server may still run it and rolls back an open transaction');
    check($dt >= 1.5 && $dt < 3.5, sprintf('silent: finish ends near the 2 s grace time (%.2f s)', $dt));
    check(!$dbh->{sw_client}{s}, 'silent: the connection is closed after the grace time');
    my $rep = report($pid, $r);
    my @ev = map { /^(cancel|eof)/ ? $1 : () } @$rep;
    # Owner rule (#816): an early end never sends a cancel, also after the
    # no-data deadline. Only an explicit cancel or the query timeout cancels.
    check("@ev" eq 'eof', "silent: no cancel, only the close (got '@ev')");
}

{   # 13. Review of PR #827: a decode error (not a timeout) during an early
    # finish must not send a cancel either. The driver drains to the end of
    # the answer, and finish fails with the error.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    $dbh->{PrintError} = 0;
    my $sth = $dbh->prepare('JUNK 20 5000');
    $sth->execute;
    $sth->fetchrow_arrayref for 1 .. 5;
    my $ok = $sth->finish;
    check(!$ok && ($sth->errstr // '') =~ /'Y' before 'X'/, 'decode error in finish: finish fails with the error (got ' . ($sth->errstr // 'none') . ')');
    my $v = $dbh->{sw_client}{s} ? $dbh->selectrow_array('SELECT 42') : undef;
    check(!$dbh->{sw_client}{s} || (defined $v && $v == 42), 'decode error in finish: the connection is usable or closed');
    $dbh->disconnect;
    my $rep = report($pid, $r);
    check(!grep({ /^cancel/ } @$rep), 'decode error in finish: no cancel request');
}

{   # 14. Review of PR #827: the drain after an error in an early finish
    # counts only silence. A long rest of rows that flows without a pause
    # longer than the grace time is read to its end; no close mid-answer.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port, sw_drain_timeout => 1);
    $dbh->{PrintError} = 0;
    # #857: 600,000 rows; the faster drain read 60,000 in less than 1 s.
    my $sth = $dbh->prepare('JUNK 20 600000');
    $sth->execute;
    $sth->fetchrow_arrayref for 1 .. 5;
    my $t0 = time;
    $sth->finish;
    my $dt = time - $t0;
    my $v = $dbh->{sw_client}{s} ? $dbh->selectrow_array('SELECT 42') : undef;
    check(defined $v && $v == 42, sprintf('long drain after an error: read to the end in %.1f s, the connection is usable', $dt));
    check($dt > 1, sprintf('long drain after an error: the drain took longer than the grace time (%.1f s)', $dt));
    $dbh->disconnect;
    my $rep = report($pid, $r);
    check(!grep({ /^cancel/ } @$rep), 'long drain after an error: no cancel request');
}

{   # 15. Owner decision (#816): the drain limit is the connection option
    # drain_timeout, default 60 s, and counts only silence. A slow server
    # (each gap below the limit, the total above it) drains with no error.
    my ($port, $pid, $r) = fake();
    my $d = dbh($port);
    check($d->{sw_client}{drain_timeout} == 60, 'drain_timeout: the default is 60 s');
    $d->disconnect;
    my $bad = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D;drain_timeout=0", 'u', 'p', { PrintError => 0 });
    check(!$bad && ($DBI::errstr // '') =~ /drain_timeout/, 'drain_timeout: 0 is refused');
    my $dbh = dbh($port, sw_drain_timeout => 1);
    my $sth = $dbh->prepare('DRIP 8 0.4');
    $sth->execute;
    $sth->fetchrow_arrayref;
    my $t0 = time;
    my $ok = $sth->finish;
    my $dt = time - $t0;
    check($ok && !$sth->err, sprintf('slow server: finish ends with no error (%.1f s, limit 1 s)', $dt));
    check($dt > 1.5, sprintf('slow server: the total drain time is above the limit (%.1f s)', $dt));
    my $v = $dbh->selectrow_array('SELECT 42');
    check(defined $v && $v == 42, 'slow server: the connection is usable');
    $dbh->disconnect;
    my $rep = report($pid, $r);
    check(!grep({ /^cancel/ } @$rep), 'slow server: no cancel request');
}

{   # 16. #857: the drain reads the socket in large chunks. The old _fill
    # asked sysread for only the missing bytes of each message (three reads
    # and three select calls for each row), so the early finish of 100,000
    # rows took 17 s on an idle host and more than 60 s under load. Count
    # the socket reads: it is a count, so host load cannot change it.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $sth = $dbh->prepare('ROWS 100000');
    $sth->execute;
    $sth->fetchrow_arrayref for 1 .. 10;
    my $reads = 0;
    my $orig = \&IO::Handle::sysread;
    {
        no warnings 'redefine';
        local *IO::Handle::sysread = sub { $reads++; goto &$orig };
        check($sth->finish && !$sth->err, 'chunked drain: finish ends with no error');
    }
    check($reads < 5000, "chunked drain: 100000 rows drain in few socket reads (got $reads)");
    my $v = $dbh->selectrow_array('SELECT 42');
    check(defined $v && $v == 42, 'chunked drain: the connection is usable');
    $dbh->disconnect;
    report($pid, $r);
}

kill 'KILL', $watchdog; waitpid($watchdog, 0);
print $fail ? "FAILED: $fail check(s)\n" : "all stream_816 checks passed\n";
exit($fail ? 1 : 0);

#!/usr/bin/env perl
# Test for #292 (Perl part): a failed local-file load sends the fixed 12-byte
# EXTAB_ERROR frame (no path, no errno text), reads the server's answer ('x',
# 'e', 'E', 'Z'), keeps the connection, and raises the local reason with the
# server text. A guard sends a cancel at half and at the full deadline, then
# closes. Offline: a forked loopback fake appliance plays the server.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;
use IO::Select;
use File::Temp qw(tempdir);
use Time::HiRes qw(time sleep);

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }
my $tmp = tempdir(CLEANUP => 1);

use constant { PID => 4242, KEY => 77 };
use constant FRAME => "\0\0\0\2\0\2ER\0\2OR";
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub ok_tag { msg('C', "$_[0]\0") . msg('Z') }

# The 'l' request as the appliance sends it: marker, pad, name, host version.
sub l_request {
    my $name = shift;
    return "l\xff\xff\xff\xff" . pack('N', 0) . $name . "\0" . pack('N', 1);
}
# The server's answer after the client's ERROR frame: 'x', 'e' (a log file in $tmp), 'E', 'Z'.
sub answer {
    my $log = "pl292_log";
    return "x\xff\xff\xff\xff\0\0\0\0"
         . "e\xff\xff\xff\xff" . pack('N', length($tmp) + 1) . $tmp . "\0" . "$log\0" . pack('N', 1)
         . pack('N', 3) . 'bad' . pack('N', 0)
         . msg('E', "Transaction rolled back by client\0") . msg('Z');
}

# $scenario->($main_socket, $report_ref, $cancel_ref): plays the appliance on the
# main connection. A second connection to the port is a CancelRequest.
sub run {
    my ($scenario, $client) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if (!$pid) {
        close $r;
        my @rep;
        select((select($w), $| = 1)[0]);
        my $main = $ls->accept;
        my $sel = IO::Select->new($ls);
        my $t0 = time;
        my $cancel_n = 0;
        my $rd = sub { my ($c, $n) = @_; my $b = ''; while (length $b < $n) { my $g = sysread($c, $b, $n - length $b, length $b); last unless $g } $b };
        # background: accept cancel connections while the scenario runs
        my $cpid = fork // die;
        if (!$cpid) {
            my $end = time + 20;
            while (time < $end) {
                next unless $sel->can_read(0.05);
                my $c = $ls->accept or next;
                my $h = $rd->($c, 16);
                printf {$w} "cancel %.1f\n", time - $t0;
                close $c;
            }
            exit 0;
        }
        $scenario->($main, sub { print {$w} "$_[0]\n" }, $rd);
        sleep 0.2;
        kill 'TERM', $cpid; waitpid $cpid, 0;
        close $w; exit 0;
    }
    close $w; close $ls;
    my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp') or die $!;
    my $self = bless { s => $s, rbuf => '', rpos => 0, busy => 0, running => 0, host => '127.0.0.1',
                       port => $port, peer_ip => '127.0.0.1', peer_port => $port,
                       backend_pid => PID, backend_key => KEY }, 'Smart::Wire::Client';
    my @out;
    local $SIG{ALRM} = sub { die "TIMEOUT\n" };
    alarm 40;
    $client->($self, \@out);
    alarm 0;
    my @rep = <$r>; chomp @rep;
    waitpid $pid, 0;
    return @rep;
}

sub load_scenario {    # the server asks for $name, answers like NPS after the ERROR frame
    my ($name, $block, $after) = @_;
    return sub {
        my ($m, $rep, $rd) = @_;
        $rd->($m, 5 + 4) if 0;
        my $sql = ''; while ($sql !~ /\0$/) { my $g = sysread($m, $sql, 1, length $sql) or last }
        syswrite($m, l_request($name));
        my $v = $rd->($m, 4);
        syswrite($m, pack('N', 1) . pack('l>', $block));
        my $got = $rd->($m, 12);
        $rep->('frame ' . unpack('H*', $got));
        # nothing may follow the 12 bytes: a 13th byte would be read as a command
        $after->($m, $rep, $rd);
    };
}

# ---- 1. missing file: frame, 'x' 'e' 'E' 'Z', kept connection, local + server text
{
    my $missing = "$tmp/pl292_missing.txt";
    my $sc = load_scenario($missing, 8 * 1024 * 1024, sub {
        my ($m, $rep, $rd) = @_;
        syswrite($m, answer());
        # the next statement must arrive on the same connection
        my $sql = ''; while ($sql !~ /\0$/) { my $g = sysread($m, $sql, 1, length $sql) or last }
        $rep->('next ' . ($sql =~ /SELECT 1/ ? 'select1' : 'other'));
        syswrite($m, ok_tag('SELECT 1'));
        my $sql2 = ''; while ($sql2 !~ /\0$/) { my $g = sysread($m, $sql2, 1, length $sql2) or last }
        syswrite($m, msg('E', "ERROR:  other failure\0") . msg('Z'));
    });
    my @rep = run($sc, sub {
        my ($self, $out) = @_;
        my $ok = eval { $self->query('INSERT INTO t SELECT * FROM EXTERNAL x'); 1 };
        push @$out, $@;
        check(!$ok, 'the failed load must raise');
        my $e = $@;
        check($e =~ /external table load failed/ && $e =~ /pl292_missing\.txt/ && $e =~ /No such file/,
              "the error names the local reason: $e");
        check($e =~ /server: Transaction rolled back by client/, "the error carries the server text: $e");
        check($e !~ /connection closed/ && $self->{s}, 'the connection stays open');
        my $r = eval { $self->query('SELECT 1'); 1 };
        check($r, "the next statement runs on the kept connection: $@");
        # a stale load reason must never reach a later error
        eval { $self->query('SELECT 2') };
        check($@ =~ /other failure/ && $@ !~ /external table load failed/ && $@ !~ /pl292_missing/,
              "an old load reason must not appear in a later error: $@");
        check(!$self->{load_fail} && !$self->{load_guard}, 'load state is cleared');
    });
    check($rep[0] eq 'frame ' . unpack('H*', FRAME), "exact 12-byte frame on the wire: $rep[0]");
    check(index($rep[0], unpack('H*', 'pl292_missing')) < 0 && index($rep[0], unpack('H*', 'No such')) < 0,
          'no path and no errno text on the wire');
    check(grep({ $_ eq 'next select1' } @rep), 'the server saw the next statement on the same session');
    check(!grep({ /^cancel/ } @rep), 'no cancel was sent when the server answered');
    check(-e "$tmp/pl292_log.nzlog", 'the log file of the server answer was received');
    print "ok #292 missing file: 12-byte frame, local reason + server text, kept connection\n";
}

# ---- 2. read error after the open (a directory opens, its read fails): no DONE
{
    my $dir = "$tmp/pl292_dir"; mkdir $dir or die;
    my $sc = load_scenario($dir, 4096, sub { my ($m) = @_; syswrite($m, answer()) });
    my @rep = run($sc, sub {
        my ($self) = @_;
        my $ok = eval { $self->query('INSERT INTO t SELECT * FROM EXTERNAL x'); 1 };
        check(!$ok && $$self{s} && $@ =~ /cannot read/ && $@ =~ /server: Transaction rolled back/,
              "a read error fails the load and keeps the connection: " . ($@ // ''));
    });
    check($rep[0] eq 'frame ' . unpack('H*', FRAME), "a read error sends the fixed frame, not DONE: $rep[0]");
    print "ok #292 read error: frame instead of DONE\n";
}

# ---- 3. guard: a silent server gets a cancel at half and at the full deadline, then close
{
    local $Smart::Wire::Client::DRAIN_SECONDS = 2;
    my $sc = load_scenario("$tmp/pl292_missing2.txt", 4096, sub {
        my ($m, $rep, $rd) = @_;
        my $t = time;
        my $g = sysread($m, my $b, 1);    # the client closes after the second cancel
        $rep->(sprintf('closed %s %.1f', defined $g && $g == 0 ? 'eof' : 'other', time - $t));
    });
    my @rep = run($sc, sub {
        my ($self) = @_;
        my $t = time;
        my $ok = eval { $self->query('INSERT INTO t SELECT * FROM EXTERNAL x'); 1 };
        my $dt = time - $t;
        check(!$ok && $@ =~ /pl292_missing2/ && $@ =~ /did not end the failed load/ && $@ =~ /connection is closed/,
              "the guard error has the local reason and says closed: " . ($@ // ''));
        check(!$self->{s}, 'the guard closed the connection');
        check($dt >= 1.9 && $dt < 8, sprintf('the guard fired at the full deadline, took %.1f s', $dt));
    });
    my @c = grep { /^cancel/ } @rep;
    check(@c == 2, 'two cancels: ' . scalar(@c) . " (@rep)");
    if (@c == 2) {
        my ($a) = $c[0] =~ /([\d.]+)$/; my ($b) = $c[1] =~ /([\d.]+)$/;
        check($a >= 0.8 && $a < 1.6, "first cancel at half the deadline ($a s)");
        check($b >= 1.8 && $b < 3.5, "second cancel at the full deadline ($b s)");
    }
    check(scalar(grep { /^closed eof/ } @rep), "the server saw the close after the cancels: @rep");
    print "ok #292 guard: cancel at half and full deadline, then close\n";
}

# ---- 4. a server that sends the ERROR frame answer but a closed peer: SIGPIPE guard stays
{
    my $sc = sub { my ($m) = @_; my $sql = ''; while ($sql !~ /\0$/) { sysread($m, $sql, 1, length $sql) or last }
                   syswrite($m, l_request("$tmp/pl292_missing3.txt")); close $m };
    run($sc, sub {
        my ($self) = @_;
        my $ok = eval { $self->query('INSERT INTO t SELECT * FROM EXTERNAL x'); 1 };
        check(!$ok, 'a peer that closes during the load gives an error, not a dead process: ' . ($@ // ''));
    });
    print "ok #292 lost link during the load: error, process alive\n";
}

if ($fail) { warn "$fail failure(s)\n"; exit 1 }
print "[OK] extab_load_fail_292_test\n";

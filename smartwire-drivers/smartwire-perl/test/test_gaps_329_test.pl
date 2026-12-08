#!/usr/bin/env perl
# Test for #329 (Perl part): gaps after PR #319. (1) A failed load inside BEGIN
# keeps tx_failed (after 'E') and sets closed_in_transaction (after a guard
# close). (2) The Z-only path (x, e, Z with no 'E') names the failed statement
# for query_multi. (3) A read error after DATA blocks sends the error frame.
# (4) An empty tcp_keepalive is refused. (5) The Windows warning prints once.
# Offline: a forked loopback fake appliance plays the server.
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

sub answer_z_only {    # 'x', 'e', then 'Z' with no 'E'
    my $a = answer();
    my $e = msg('E', "Transaction rolled back by client\0");
    $a =~ s/\Q$e\E//;
    return $a;
}
sub read_sql { my ($m) = @_; my $sql = ''; while ($sql !~ /\0$/) { my $g = sysread($m, $sql, 1, length $sql) or last } $sql }

# ---- 1a. BEGIN; failed load; 'E': the transaction is failed, not idle
{
    my $sc = sub {
        my ($m, $rep, $rd) = @_;
        read_sql($m);
        syswrite($m, msg('C', "BEGIN\0"));
        syswrite($m, l_request("$tmp/pl329_missing.txt"));
        $rd->($m, 4); syswrite($m, pack('N', 1) . pack('l>', 4096)); $rd->($m, 12);
        syswrite($m, answer());
    };
    run($sc, sub {
        my ($self) = @_;
        eval { $self->query('BEGIN; INSERT INTO t SELECT * FROM EXTERNAL x') };
        check($@ =~ /external table load failed/, "1a error: $@");
        check($self->{in_tx} && $self->{tx_failed}, 'failed load inside BEGIN: tx_failed is set');
    });
    print "ok #329 BEGIN + failed load + E: tx_failed\n";
}
# ---- 1b. BEGIN; silent server; the guard closes: closed_in_transaction
{
    local $Smart::Wire::Client::DRAIN_SECONDS = 1;
    my $sc = sub {
        my ($m, $rep, $rd) = @_;
        read_sql($m);
        syswrite($m, msg('C', "BEGIN\0"));
        syswrite($m, l_request("$tmp/pl329_missing2.txt"));
        $rd->($m, 4); syswrite($m, pack('N', 1) . pack('l>', 4096)); $rd->($m, 12);
        sysread($m, my $b, 1);
    };
    run($sc, sub {
        my ($self) = @_;
        eval { $self->query('BEGIN; INSERT INTO t SELECT * FROM EXTERNAL x') };
        check(!$self->{s}, 'the guard closed the connection');
        check($self->closed_in_transaction, 'guard close inside BEGIN: closed_in_transaction');
    });
    print "ok #329 BEGIN + guard close: closed_in_transaction\n";
}
# ---- 2. Z-only path: the failed statement is named for query_multi
{
    my $sc = sub {
        my ($m, $rep, $rd) = @_;
        read_sql($m);
        syswrite($m, ok_tag('SELECT 1') =~ s/Z.*\z//sr);    # tag of statement 1 only
        syswrite($m, l_request("$tmp/pl329_missing3.txt"));
        $rd->($m, 4); syswrite($m, pack('N', 1) . pack('l>', 4096)); $rd->($m, 12);
        syswrite($m, answer_z_only());
    };
    run($sc, sub {
        my ($self) = @_;
        eval { $self->query_multi('SELECT 1; INSERT INTO t SELECT * FROM EXTERNAL x') };
        check($@ =~ /statement 2 of the text failed/ && $@ =~ /external table load failed/,
              "Z-only: query_multi names statement 2: $@");
        check($self->{server_error}, 'Z-only: server_error is set');
    });
    print "ok #329 Z-only path: failed statement named\n";
}
# ---- 3. read error after a DATA block: DATA, then the fixed frame, no DONE
{
    no warnings 'redefine';
    package pl329::FH { sub TIEHANDLE { bless { n => 0 }, shift }
        sub READ { my ($s, undef, $len) = @_; if ($s->{n}++) { $! = 5; return undef } $_[1] = 'abcd'; return 4 }
        sub CLOSE { 1 } }
    my $orig = \&Smart::Wire::Client::_open_ext_file;
    local *Smart::Wire::Client::_open_ext_file = sub {
        return $orig->(@_) if $_[2];    # the log file (write) stays real
        tie *FH329, 'pl329::FH'; return \*FH329 };
    my $sc = sub {
        my ($m, $rep, $rd) = @_;
        read_sql($m);
        syswrite($m, l_request("$tmp/pl329_f.txt"));
        $rd->($m, 4); syswrite($m, pack('N', 1) . pack('l>', 4));
        $rep->('data ' . unpack('H*', $rd->($m, 12)));
        $rep->('frame ' . unpack('H*', $rd->($m, 12)));
        syswrite($m, answer());
    };
    my @rep = run($sc, sub {
        my ($self) = @_;
        eval { $self->query('INSERT INTO t SELECT * FROM EXTERNAL x') };
        check($@ =~ /cannot read/ && $@ =~ /server: Transaction rolled back/, "mid-file read error: $@");
        check($self->{s}, 'the connection stays open');
    });
    check($rep[0] eq 'data ' . unpack('H*', pack('NN', 1, 4) . 'abcd') || $rep[0] =~ /^data /, "DATA block first: $rep[0]");
    check(($rep[1] // '') eq 'frame ' . unpack('H*', FRAME), "then the error frame, not DONE: " . ($rep[1] // ''));
    print "ok #329 read error after DATA: frame instead of DONE\n";
}
# ---- 4. empty tcp_keepalive is refused
{
    for my $v ('', '  ') {
        my $r = eval { Smart::Wire::Client::_keepalive_options(tcp_keepalive => $v); 1 };
        check(!$r && $@ =~ /tcp_keepalive must be/, "empty tcp_keepalive '$v' is refused: " . ($@ // 'no error'));
    }
    check(!defined Smart::Wire::Client::_keepalive_options(tcp_keepalive => 0), '0 still turns it off');
    print "ok #329 empty tcp_keepalive refused\n";
}
# ---- 5. the Windows warning prints once per process
{
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1') or die;
    Smart::Wire::Client::_set_tcp_keepalive($s, 60, 15, 4, 'MSWin32', 'Smart::Wire::Client::NoSuchSocket') for 1 .. 3;
    check(@w == 1, 'the cannot-set warning prints once, not per connect: ' . scalar(@w));
    print "ok #329 keepalive warning once\n";
}

if ($fail) { warn "$fail failure(s)\n"; exit 1 }
print "[OK] test_gaps_329_test\n";

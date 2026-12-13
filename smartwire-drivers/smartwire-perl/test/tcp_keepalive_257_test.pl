#!/usr/bin/env perl
# Test for #257 (Perl part): TCP keepalive is on by default (idle 60 s,
# interval 15 s, count 4), the options are named like the Python driver's, a
# connect option turns it off, and the test reads the options back from the
# real socket. Offline: a forked loopback fake appliance does the login.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use Socket qw(:DEFAULT IPPROTO_TCP);
use IO::Socket::INET;

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }

# A listener that does the login of connect() and answers each query with a tag.
sub fake {
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    my $pid = fork // die;
    if (!$pid) {
        $SIG{CHLD} = 'IGNORE';
        while (my $n = $ls->accept) {
            next if fork;    # one child per connection
            my $rd = sub { my ($c, $k) = @_; my $b = ''; while (length $b < $k) { sysread($c, $b, $k - length $b, length $b) or return } $b };
            while (1) {
                my $l = $rd->($n, 4) // last;
                my $p = $rd->($n, unpack('N', $l) - 4) // last;
                last if unpack('n', $p) == 1000;
                syswrite($n, 'N');
            }
            syswrite($n, 'R' . pack('N', 0) . msg('Z'));
            while (my $h = $rd->($n, 5)) {    # 'P' + marker; read to the NUL
                my $b = ''; while ($b !~ /\0$/) { sysread($n, $b, 1, length $b) or last }
                syswrite($n, msg('C', "SET VARIABLE\0") . msg('Z'));
            }
            close $n;
            exit 0;
        }
        exit 0;
    }
    close $ls;
    return ($port, $pid);
}
sub connect_with {
    my ($port, %o) = @_;
    return Smart::Wire::Client->connect(host => '127.0.0.1', port => $port, database => 'X',
                                        user => 'u', password => 'p', %o);
}
sub opt { my ($c, $level, $name) = @_; unpack('i', getsockopt($c->{s}, $level, $name)) }

my ($port, $pid) = fake();
END { kill 'TERM', $pid if $pid }    # a die must not leave the fake server holding the pipe
my $linux = $^O eq 'linux';
my $idle_name = $linux ? 'TCP_KEEPIDLE' : $^O eq 'darwin' ? 'TCP_KEEPALIVE' : undef;
my $idle_opt  = $idle_name ? (Socket->can($idle_name) ? Socket->can($idle_name)->() : 0x10) : undef;

# 1. defaults: on, 60 / 15 / 4
{
    my $c = connect_with($port);
    check(opt($c, SOL_SOCKET, SO_KEEPALIVE) != 0, 'keepalive is on by default');
    if ($idle_opt) {
        check(opt($c, IPPROTO_TCP, $idle_opt) == 60, 'default idle is 60 s: ' . opt($c, IPPROTO_TCP, $idle_opt));
        check(opt($c, IPPROTO_TCP, Socket::TCP_KEEPINTVL()) == 15, 'default interval is 15 s');
        check(opt($c, IPPROTO_TCP, Socket::TCP_KEEPCNT()) == 4, 'default count is 4');
    }
    print "ok #257 defaults on, 60/15/4 read back from the socket\n";
}
# 2. custom values
{
    my $c = connect_with($port, tcp_keepalive_idle => 30, tcp_keepalive_interval => 5, tcp_keepalive_count => 3);
    if ($idle_opt) {
        check(opt($c, IPPROTO_TCP, $idle_opt) == 30 && opt($c, IPPROTO_TCP, Socket::TCP_KEEPINTVL()) == 5
              && opt($c, IPPROTO_TCP, Socket::TCP_KEEPCNT()) == 3, 'custom values are read back');
    }
    print "ok #257 custom values read back\n";
}
# 3. off: no keepalive, the OS defaults stay
{
    for my $off (0, 'false', 'off') {
        my $c = connect_with($port, tcp_keepalive => $off);
        check(opt($c, SOL_SOCKET, SO_KEEPALIVE) == 0, "tcp_keepalive => $off turns it off");
        check(!$idle_opt || opt($c, IPPROTO_TCP, $idle_opt) != 60, "tcp_keepalive => $off sets no idle time");
    }
    my $c = connect_with($port, tcp_keepalive => 1);
    check(opt($c, SOL_SOCKET, SO_KEEPALIVE) != 0, 'tcp_keepalive => 1 is on');
    print "ok #257 tcp_keepalive => 0 turns it off\n";
}
# 4. bad values are refused before any I/O (no listener: a connect would say "connect")
{
    for my $bad ([tcp_keepalive_idle => 0], [tcp_keepalive_idle => 'abc'], [tcp_keepalive_interval => -1],
                 [tcp_keepalive_count => 128], [tcp_keepalive_idle => 40000], [tcp_keepalive_count => '1.5'],
                 [tcp_keepalive => 'maybe']) {
        my $ok = eval { connect_with(1, @$bad); 1 };
        check(!$ok && $@ =~ /\Q$bad->[0]\E/ && $@ !~ /^connect /, "$bad->[0]=$bad->[1] refused before I/O: " . ($@ // ''));
    }
    print "ok #257 bad values refused\n";
}
# 5. a platform without the constants: the warning names them, no failure
{
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    socket(my $s, PF_INET, SOCK_STREAM, 0) or die;
    my @missing = Smart::Wire::Client::_set_tcp_keepalive($s, 60, 15, 4, 'MSWin32', 'Smart::Wire::Client::NoSuchSocket');
    check(@missing == 3 && "@w" =~ /tcp_keepalive_idle.*tcp_keepalive_interval.*tcp_keepalive_count/ && "@w" =~ /MSWin32/,
          'missing platform options are named in a warning: ' . "@w");
    check(unpack('i', getsockopt($s, SOL_SOCKET, SO_KEEPALIVE)) != 0, 'SO_KEEPALIVE is still set');
    print "ok #257 unsupported platform: warning names the options\n";
}
# 5b. Windows: Socket has the names, and each call dies (the macro is not
# defined). Before batch B2 the option list moved by one value and connect
# failed with "setsockopt tcp_keepalive_interval: Invalid argument".
{
    package Smart::Wire::Client::VendorSocket;
    sub TCP_KEEPIDLE  { die "Your vendor has not defined Socket macro TCP_KEEPIDLE\n" }
    sub TCP_KEEPINTVL { die "Your vendor has not defined Socket macro TCP_KEEPINTVL\n" }
    sub TCP_KEEPCNT   { die "Your vendor has not defined Socket macro TCP_KEEPCNT\n" }
    package main;
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    socket(my $s, PF_INET, SOCK_STREAM, 0) or die;
    my @missing = eval { Smart::Wire::Client::_set_tcp_keepalive($s, 60, 15, 4, 'MSWin32', 'Smart::Wire::Client::VendorSocket') };
    my $err = $@;
    check(!$err && "@missing" eq 'tcp_keepalive_idle tcp_keepalive_interval tcp_keepalive_count',
          'Windows Socket (the names die): no failure, the three options are named: ' . ($err || "@missing"));
    check(!grep({ /uninitialized/ } @w), 'Windows Socket: no setsockopt with an undefined value');
    print "ok batch B2 Windows Socket names that die\n";
}
# 6. the DBI DSN and the sw_ attributes reach the socket (skipped without DBI)
if (eval { require DBI; 1 }) {
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=X;tcp_keepalive_idle=30;"
                         . 'tcp_keepalive_count=2', 'u', 'p', { RaiseError => 1, PrintError => 0, sw_tcp_keepalive_interval => 7 });
    my $c = $dbh->{sw_client};
    if ($idle_opt) {
        check(opt($c, IPPROTO_TCP, $idle_opt) == 30 && opt($c, IPPROTO_TCP, Socket::TCP_KEEPINTVL()) == 7
              && opt($c, IPPROTO_TCP, Socket::TCP_KEEPCNT()) == 2, 'DSN keys and sw_ attributes set the options');
    }
    my $off = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=X;tcp_keepalive=0", 'u', 'p',
                           { RaiseError => 1, PrintError => 0 });
    check(opt($off->{sw_client}, SOL_SOCKET, SO_KEEPALIVE) == 0, 'DSN tcp_keepalive=0 turns it off');
    print "ok #257 DBI DSN keys reach the socket\n";
}
else { print "SKIP DBI test: no DBI\n" }
kill 'TERM', $pid; waitpid $pid, 0;
if ($fail) { warn "$fail failure(s)\n"; exit 1 }
print "[OK] tcp_keepalive_257_test\n";

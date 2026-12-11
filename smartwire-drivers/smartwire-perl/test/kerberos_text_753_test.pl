#!/usr/bin/env perl
# Test for #753: a Kerberos-mapped user (the server answers authentication
# code 2) gets a text that says Kerberos and names the option that turns it on
# (#984). Other unknown codes keep the old text.
# Offline: a forked loopback server plays the handshake, then sends the code.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;

my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }

sub login_with_code {
    my ($code) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 1, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    my $pid = fork // die $!;
    if (!$pid) {
        local $SIG{ALRM} = sub { exit 0 };
        alarm 5;
        my $c = $ls->accept;
        my $rd = sub { my $n = shift; my $b = ''; while (length $b < $n) {
            my $got = sysread($c, $b, $n - length $b, length $b); last unless $got } $b };
        while (1) {
            my $n = unpack('N', $rd->(4)); my $op = unpack('n', $rd->($n - 4));
            last if $op == 1000;
            syswrite($c, 'N');
        }
        syswrite($c, 'R' . pack('N', $code));
        sleep 1; exit 0;
    }
    close $ls;
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 10;
    eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
        database => 'D', user => 'adam', password => 'x') };
    my $err = $@;
    alarm 0;
    kill 'TERM', $pid; waitpid($pid, 0);
    return $err;
}

my $err = login_with_code(2);
# #984: the driver now supports Kerberos, so the text names the option
# that turns it on, and still names a missing user as a cause.
check($err =~ /Kerberos/ && $err =~ /authentication code 2/ && $err =~ /kerberos => 1/
      && $err =~ /user name does not exist/,
      "code 2: Kerberos text expected, got: $err");
check($err !~ /^unsupported auth code/, "code 2: the old text must be gone");
print "ok #753 code 2 names Kerberos, the kerberos option and a missing user\n";
$err = login_with_code(99);
check($err =~ /unsupported auth code 99/, "code 99: unchanged text expected, got: $err");
print "ok #753 an unknown code keeps its text\n";
exit($fail ? 1 : 0);

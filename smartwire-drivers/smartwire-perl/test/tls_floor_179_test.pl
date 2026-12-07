#!/usr/bin/env perl
# Test for #179: the driver offers nothing below TLS 1.2 and uses OpenSSL
# security level 1, never 0. A server that offers only TLS 1.0 or only TLS 1.1
# is refused, and the error names the fix (enable_tls_v12 on NPS 7.x). TLS 1.2
# with the static-RSA suite AES256-SHA256 (the NPS 7.2 shape) still connects.
#
# Offline: a forked loopback fake appliance answers the NPS handshake, then
# runs an IO::Socket::SSL server with the given protocol version and cipher.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;
use IO::Socket::SSL;
use IO::Socket::SSL::Utils qw(CERT_create);

my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; print STDERR "FAILED: $msg\n" }

my ($cert, $key) = CERT_create(CA => 1, subject => { commonName => 'fake-nps' });

# Returns ($error, $server_version, $bytes_after_tls).
sub run_session {
    my ($version, $cipher) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 1, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if (!$pid) {
        close $r;
        my $c = $ls->accept;
        my $rd = sub { my $n = shift; my $b = ''; while (length $b < $n) {
            my $got = sysread($c, $b, $n - length $b, length $b); last unless $got } $b };
        for my $ans ('N', 'N', 'S') { my $n = unpack('N', $rd->(4)); $rd->($n - 4); syswrite($c, $ans) }
        my $n = unpack('N', $rd->(4)); $rd->($n - 4);    # SSL_CONNECT
        my $ok = IO::Socket::SSL->start_SSL($c, SSL_server => 1, SSL_cert => $cert, SSL_key => $key,
            SSL_version => $version, SSL_cipher_list => "$cipher\@SECLEVEL=0", Timeout => 5);
        my ($ver, $after) = ('', '');
        if ($ok) {
            $ver = $c->get_sslversion;
            local $SIG{ALRM} = sub { die "t\n" };
            eval { alarm 5; sysread($c, $after, 64); alarm 0 };
        }
        syswrite($w, "$ver\n" . length($after)); close $w; close $c; exit 0;
    }
    close $w; close $ls;
    local $SIG{__WARN__} = sub { };
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 15;
    my $c = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
        database => 'D', user => 'u', password => 'p', security_level => 2) };
    my $err = $@;
    alarm 0;
    waitpid($pid, 0);
    local $/; my ($ver, $after) = split /\n/, (<$r> // "\n0");
    return ($err, $ver // '', $after // 0);
}

my $FIX = 'set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart';
for (['TLSv1', 'TLS 1.0'], ['TLSv1_1', 'TLS 1.1']) {
    my ($v, $name) = @$_;
    my ($err, $ver) = run_session($v, 'AES256-SHA');
    check($ver eq '', "$name: the client must not negotiate $name, got '$ver'");
    check(index($err, $FIX) >= 0, "$name: the error must name the fix, got: $err");
    print "ok #179 $name-only server refused, the error names the fix\n";
}
my ($err, $ver, $after) = run_session('TLSv1_2', 'AES256-SHA256');
check($ver eq 'TLSv1_2' && $after > 0, "TLS 1.2 AES256-SHA256 (NPS 7.2): must connect, got '$ver' $after ($err)");
print "ok #179 TLS 1.2 with the static-RSA suite AES256-SHA256 still connects\n";

# Non-TLS bytes after 'S' (a plaintext 'E' frame, a proxy, the wrong port):
# OpenSSL says "wrong version number" or "record layer failure". This is not
# a TLS version problem, so the error must not name enable_tls_v12.
{
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 1, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    my $pid = fork // die $!;
    if (!$pid) {
        my $c = $ls->accept;
        my $rd = sub { my $n = shift; my $b = ''; while (length $b < $n) {
            my $got = sysread($c, $b, $n - length $b, length $b); last unless $got } $b };
        for my $ans ('N', 'N', 'S') { my $n = unpack('N', $rd->(4)); $rd->($n - 4); syswrite($c, $ans) }
        my $n = unpack('N', $rd->(4)); $rd->($n - 4);
        syswrite($c, "EFATAL:  not a TLS server\0" x 4);
        sleep 1; close $c; exit 0;
    }
    close $ls;
    local $SIG{__WARN__} = sub { };
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 15;
    eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
        database => 'D', user => 'u', password => 'p', security_level => 2) };
    my $err = $@;
    alarm 0;
    waitpid($pid, 0);
    my $NON_TLS = 'the server answered with non-TLS bytes after accepting TLS; check the host and port';
    check($err ne '' && index($err, 'enable_tls_v12') < 0,
          "non-TLS answer: the error must not name enable_tls_v12, got: $err");
    check(index($err, $NON_TLS) >= 0, "non-TLS answer: the error must say to check the host and port, got: $err");
    print "ok #179 non-TLS bytes after S: no enable_tls_v12 text, the error names host and port\n";
}
exit($fail ? 1 : 0);

#!/usr/bin/env perl
# Test for #134 phase 2: a TLS session without forward secrecy (TLS 1.2 with
# RSA key exchange, the NPS 7.2 shape) gives ONE warning per connection, and
# require_forward_secrecy => 1 refuses it before any authentication byte.
#
# Offline: a forked loopback fake appliance answers the NPS handshake, then
# runs an IO::Socket::SSL server that offers TLS 1.2 with only AES256-SHA256
# (RSA key exchange) or only ECDHE-RSA-AES256-GCM-SHA384. The fake reports
# the cipher and the application bytes that the client sent after TLS.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;
use IO::Socket::SSL;
use IO::Socket::SSL::Utils qw(CERT_create);

my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }

my ($cert, $key) = CERT_create(
    CA => 1, subject => { commonName => 'fake-nps' },
    purpose => 'server,digitalSignature,keyEncipherment');

# Returns ($error, $warnings, $server_cipher, $bytes_after_tls).
sub run_session {
    my ($cipher, %opt) = @_;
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
        my $ok = IO::Socket::SSL->start_SSL($c, SSL_server => 1,
            SSL_cert => $cert, SSL_key => $key,
            SSL_version => 'TLSv1_2', SSL_cipher_list => $cipher);
        my ($neg, $after) = ('', '');
        if ($ok) {
            $neg = $c->get_cipher;
            local $SIG{ALRM} = sub { die "t\n" };
            eval { alarm 5;
                   while (length $after < 4) { my $got = sysread($c, $after, 4096, length $after); last unless $got }
                   alarm 0 };
        }
        syswrite($w, "$neg\n" . length($after)); close $w; close $c; exit 0;
    }
    close $w; close $ls;
    my $warnings = '';
    local $SIG{__WARN__} = sub { $warnings .= $_[0] };
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 15;
    my $c = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
        database => 'D', user => 'u', password => 'p', security_level => 2, %opt) };
    my $err = $@;
    alarm 0;
    waitpid($pid, 0);
    local $/; my ($neg, $after) = split /\n/, (<$r> // "\n0");
    return ($err, $warnings, $neg // '', $after // 0);
}

my $FS = qr/TLS session without forward secrecy/;

{   # 1. RSA key exchange, default: one warning naming protocol and cipher; goes on.
    my ($err, $log, $neg, $after) = run_session('AES256-SHA256');
    check($neg eq 'AES256-SHA256', "rsa: server negotiated '$neg'");
    my $count = () = $log =~ /$FS/g;
    check($count == 1, "rsa default: exactly one warning expected, got: $log");
    check($log =~ /TLSv1\.2 AES256-SHA256/, "rsa default: warning must name protocol and cipher: $log");
    check($after > 0, "rsa default: the driver must go on with the handshake ($err)");
    check($err !~ /forward secrecy/, "rsa default: must not refuse, got: $err");
    print "ok #134 rsa default: one warning, connection continues\n";
}
{   # 2. RSA key exchange, require_forward_secrecy: refusal, no byte after TLS.
    my ($err, $log, $neg, $after) = run_session('AES256-SHA256', require_forward_secrecy => 1);
    check($err =~ /forward secrecy/ && $err =~ /TLSv1\.2/ && $err =~ /AES256-SHA256/,
          "rsa required: must refuse naming protocol and cipher, got: $err");
    check($after == 0, "rsa required: no byte may follow the TLS handshake, got $after");
    print "ok #134 rsa require_forward_secrecy: refused, 0 bytes sent after TLS\n";
}
for my $req (0, 1) {   # 3. ECDHE: no warning; the option does not block it.
    my ($err, $log, $neg, $after) = run_session('ECDHE-RSA-AES256-GCM-SHA384',
                                                require_forward_secrecy => $req);
    check($neg eq 'ECDHE-RSA-AES256-GCM-SHA384', "ecdhe: server negotiated '$neg'");
    check($log !~ /$FS/, "ecdhe req=$req: no warning expected, got: $log");
    check($after > 0, "ecdhe req=$req: the driver must go on ($err)");
    print "ok #134 ecdhe require_forward_secrecy=$req: no warning, connection continues\n";
}
{   # 4. The pure rule and the option parser.
    check(Smart::Wire::Client::forward_secret('TLSv1.3', 'TLS_AES_256_GCM_SHA384'), 'TLS 1.3');
    check(Smart::Wire::Client::forward_secret('TLSv1.2', 'DHE-RSA-AES256-GCM-SHA384'), 'DHE');
    check(!Smart::Wire::Client::forward_secret('TLSv1.2', 'AES128-GCM-SHA256'), 'RSA kx');
    my $e = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => 1, database => 'D',
        user => 'u', password => 'p', require_forward_secrecy => 'maybe') } ? '' : $@;
    check($e =~ /require_forward_secrecy/, "a bad option value must be refused, got: $e");
    print "ok #134 forward_secret rule and option parser\n";
}
exit($fail ? 1 : 0);

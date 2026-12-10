#!/usr/bin/env perl
# Test for #752: a certificate check (ssl_verify ca/full or ssl_root_cert)
# needs a TLS session. Level 1 is refused before any network I/O, with a
# configuration error and no "on-path attacker" text. Level 0 asks for TLS
# (level 2 on the wire); before, it sent 0 and the server answered 'N'.
# Offline: a forked loopback server answers 'N' and reports the level asked.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;
use File::Temp qw(tempdir);

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
my $missing_pem = tempdir(CLEANUP => 1) . '/pin752.pem';

my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }

# Returns ($error, $level the client asked or -1 when it never connected).
sub session {
    my %opt = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 1, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if (!$pid) {
        close $r;
        local $SIG{ALRM} = sub { syswrite($w, pack('l>', -1)); exit 0 };
        alarm 2;
        my $c = $ls->accept;
        my $rd = sub { my $n = shift; my $b = ''; while (length $b < $n) {
            my $got = sysread($c, $b, $n - length $b, length $b); last unless $got } $b };
        for (1 .. 2) { my $n = unpack('N', $rd->(4)); $rd->($n - 4); syswrite($c, 'N') }
        my $n = unpack('N', $rd->(4));
        my $level = unpack('N', substr($rd->($n - 4), 2, 4));
        syswrite($c, 'N');
        syswrite($w, pack('l>', $level)); close $w; close $c; exit 0;
    }
    close $w; close $ls;
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 10;
    eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
        database => 'D', user => 'u', password => 'p', %opt) };
    my $err = $@;
    alarm 0;
    kill 'TERM', $pid if $err =~ /needs TLS/;   # it never connected: do not wait for the alarm
    waitpid($pid, 0);
    local $/; my $got = <$r> // '';
    return ($err, length $got == 4 ? unpack('l>', $got) : -1);
}

for my $o ({ ssl_verify => 'ca' }, { ssl_verify => ' FULL ' }, { ssl_root_cert => $missing_pem }) {
    my $d = join(',', map { "$_=$o->{$_}" } sort keys %$o);
    my ($err, $level) = session(security_level => 1, %$o);
    check($err =~ /needs TLS, but security_level=1 allows only cleartext/ && $err !~ /on-path/,
          "level 1 $d: configuration error expected, got: $err");
    check($level == -1, "level 1 $d: the refusal must come before any network I/O");
    print "ok #752 level 1 + $d: refused before any I/O\n";
    ($err, $level) = session(security_level => 0, %$o);
    check($level == 2, "level 0 $d: must ask for TLS (level 2), asked $level");
    print "ok #752 level 0 + $d: asks for TLS\n";
}
my (undef, $level) = session(security_level => 0);
check($level == 0, "control: level 0 stays 0, asked $level");
print "ok #752 control: level 0 without a certificate check is unchanged\n";

exit($fail ? 1 : 0);

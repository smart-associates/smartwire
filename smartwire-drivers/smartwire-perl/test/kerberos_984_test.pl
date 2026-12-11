#!/usr/bin/env perl
# Test for #984 (Kerberos): the legacy krb5_sendauth exchange (code 2) and the
# GSS token exchange (code 7), against a forked loopback server. A fake GSS
# backend stands in for the GSSAPI module, so the test needs no KDC and no
# GSSAPI module. Each guard has a case that makes it fire:
# - the server must prove its identity (mutual authentication), or the
#   connect fails;
# - with kerberos, a bare AUTH_OK or a password request fails, and no
#   password goes out;
# - a refused ack, a refused AP-REQ and a bad AP-REP fail;
# - a missing GSSAPI module gives a clear error;
# - no token byte reaches an error text.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use Smart::Wire::Kerberos;
use IO::Socket::INET;
use DBI;

my $f = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $f++; warn "FAILED: $msg\n" }

# ---- the fake GSS backend ---------------------------------------------------------
my $OID = Smart::Wire::Kerberos::KRB5_OID;
our $AP_REQ = "\x6e\x10SECRET-AP-REQ-XY";           # a fake AP-REQ (tag 0x6e)
our $AP_REP = "\x6f\x0aAP-REP-123";                   # a fake AP-REP (tag 0x6f)
our $TOKEN = "\x60" . chr(2 + length($OID) + 2 + length $AP_REQ) . "\x06" . chr(length $OID) . $OID
          . "\x01\x00" . $AP_REQ;
our (%FAKE, @FAKE_LOG);
package FakeGSS {
    sub new { my ($c, $h) = @_; push @main::FAKE_LOG, "new $h"; return bless {}, $c }
    sub step {
        my ($s, $in) = @_;
        if (!defined $in) {
            push @main::FAKE_LOG, 'step1';
            return ($main::TOKEN, @{ $main::FAKE{first} // [0, 0x32] });
        }
        push @main::FAKE_LOG, 'step2';
        die "fake: wrong AP-REP token\n" unless $in eq Smart::Wire::Kerberos::wrap_gss($main::AP_REP)
            || $in eq ($main::FAKE{gss_in} // '');
        return (undef, @{ $main::FAKE{second} // [1, 0x32] });
    }
}
$Smart::Wire::Kerberos::BACKEND = 'FakeGSS';

# ---- the fake server ----------------------------------------------------------------
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }

# Runs a login against a forked server. $auth is the server side of the
# authentication: it gets ($sock, $read) and returns the bytes it saw, or
# undef when the client must fail. Returns ($err, $client, $seen).
sub login {
    my (%a) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1, ReuseAddr => 1)
        or die $!;
    my $port = $ls->sockport;
    pipe(my $pr, my $pw) or die $!;
    my $pid = fork // die $!;
    if (!$pid) {
        close $pr;
        local $SIG{ALRM} = sub { exit 0 };
        alarm 10;
        my $c = $ls->accept;
        my $seen = '';
        my $rd = sub { my $n = shift; my $b = ''; while (length $b < $n) {
            my $got = sysread($c, $b, $n - length $b, length $b); last unless $got } $seen .= $b; $b };
        while (1) {
            my $n = unpack('N', $rd->(4)); my $op = unpack('n', $rd->($n - 4));
            last if $op == 1000;
            syswrite($c, 'N');
        }
        $seen = '';
        syswrite($c, 'R' . pack('N', $a{code}));
        my $go_on = $a{auth}->($c, $rd);
        if ($go_on) {
            syswrite($c, 'R' . pack('N', 0)) unless $a{code} == 7;
            syswrite($c, msg('K', pack('l> l>', 77, 88)) . msg('Z'));
            for (1 .. 4) {    # the three session SET statements, then SELECT 1
                my $b = '';
                while ($b !~ /\0\z/ || length $b < 6) { my $got = sysread($c, $b, 1, length $b); last unless $got }
                last unless length $b;
                syswrite($c, ($b =~ /SELECT 1/ ? msg('T', pack('n', 1) . "A\0" . pack('l> n l> C', 23, 4, -1, 0))
                    . msg('D', "\x80" . pack('l>', 5) . '1') . msg('C', "SELECT 1\0") : msg('C', "SET VARIABLE\0"))
                    . msg('Z'));
            }
        }
        else {
            # Read what the client still sends, until it closes.
            my $b; 1 while sysread($c, $b, 4096) && ($seen .= $b);
        }
        print {$pw} unpack('H*', $seen);
        close $pw;
        exit 0;
    }
    close $pw;
    close $ls;
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 15;
    @FAKE_LOG = ();
    my $client = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
        database => 'D', user => 'adam', password => $a{password}, kerberos => $a{kerberos} // 1,
        (defined $a{krb_host} ? (krb_host => $a{krb_host}) : ())) };
    my $err = $@;
    my $one = $client ? eval { $client->query('SELECT 1')->{rows}[0][0] } : undef;
    $client->disconnect if $client;
    undef $client;
    alarm 0;
    my $seen = do { local $/; my $x = <$pr>; pack('H*', $x // '') };
    waitpid($pid, 0);
    return ($err, $one, $seen);
}
sub lp { pack('N', length $_[0]) . $_[0] }
sub rd_lp { my $rd = shift; my $n = unpack('N', $rd->(4)); $rd->($n) }

# The server side of a good sendauth exchange; options change one step.
sub sendauth_server {
    my (%o) = @_;
    return sub {
        my ($c, $rd) = @_;
        my $v = rd_lp($rd); my $svc = rd_lp($rd);
        return 0 unless $v eq "KRB5_SENDAUTH_V1.0\0" && $svc eq "netezza\0";
        syswrite($c, chr($o{ack} // 0));
        return 0 if $o{ack};
        my $req = rd_lp($rd);
        return 0 unless $req eq $AP_REQ;
        syswrite($c, pack('l>', $o{status} // 0));
        return 0 if $o{status};
        syswrite($c, lp($o{ap_rep} // $AP_REP));
        return !$o{fail_expected};
    };
}

# ---- 1. a good sendauth login -----------------------------------------------------
{
    my ($err, $one, $seen) = login(code => 2, auth => sendauth_server());
    check(!$err && ($one // '') eq '1', 'sendauth: the login works and SELECT 1 runs' . ($err ? ": $err" : ''));
    check(index($seen, lp("KRB5_SENDAUTH_V1.0\0") . lp("netezza\0") . lp($AP_REQ)) == 0,
        'sendauth: the wire bytes are the two fields and the bare AP-REQ');
    check("@FAKE_LOG" eq 'new 127.0.0.1 step1 step2', "sendauth: the SPN host is the host, two GSS steps (@FAKE_LOG)");
}
{   # krb_host names the SPN host when the host is an address.
    my ($err) = login(code => 2, auth => sendauth_server(), krb_host => 'nps.example.test');
    check(!$err && "@FAKE_LOG" =~ /^new nps\.example\.test /, 'sendauth: krb_host is the SPN host');
}

# ---- 2. the guards -------------------------------------------------------------------
{   # The AP-REP does not complete mutual authentication: fail.
    local $FAKE{second} = [0, 0x32];
    my ($err, $one) = login(code => 2, auth => sendauth_server(fail_expected => 1));
    check($err =~ /did not complete mutual authentication/ && $err =~ /not authenticated/ && !defined $one,
        "sendauth: an incomplete context fails: $err");
}
{   # Complete, but with no mutual flag: fail.
    local $FAKE{second} = [1, 0x30];
    my ($err) = login(code => 2, auth => sendauth_server(fail_expected => 1));
    check($err =~ /did not complete mutual authentication/, "sendauth: no mutual flag fails: $err");
}
{
    my ($err) = login(code => 2, auth => sendauth_server(ack => 1));
    check($err =~ /refused the sendauth handshake \(ack byte 0x01\)/, "sendauth: a refused ack fails: $err");
}
{
    my ($err) = login(code => 2, auth => sendauth_server(status => 5));
    check($err =~ /refused the AP-REQ \(status 5\)/, "sendauth: a refused AP-REQ fails: $err");
}
{
    my ($err) = login(code => 2, auth => sendauth_server(ap_rep => "\x30\x01X", fail_expected => 1));
    check($err =~ /expected a bare AP-REP \(tag 0x6f\)/, "sendauth: a bad AP-REP tag fails: $err");
    check($err !~ /SECRET-AP-REQ/, 'sendauth: no token byte in the error');
}
{   # kerberos, and the server sends AUTH_OK at once: fail, no exchange.
    my ($err, $one, $seen) = login(code => 0, auth => sub { 0 });
    check($err =~ /AUTH_OK with no Kerberos exchange/ && !@FAKE_LOG, "kerberos + AUTH_OK fails: $err");
}
{   # kerberos, and the server asks for an MD5 password: fail, no password out.
    my ($err, $one, $seen) = login(code => 5, password => 'pw-must-not-go', auth => sub { 0 });
    check($err =~ /offered authentication code 5/ && $err =~ /not Kerberos-mapped/,
        "kerberos + password request fails: $err");
    check(index($seen, 'pw-must-not-go') < 0 && $seen eq '', 'kerberos + password request: nothing sent after the request');
}
{   # No kerberos, and the server asks for Kerberos: fail with the hint.
    my ($err) = login(code => 2, kerberos => 0, password => 'p', auth => sub { 0 });
    check($err =~ /asks for Kerberos login/ && $err =~ /kerberos => 1/ && !@FAKE_LOG,
        "no kerberos + code 2: the hint, no GSS call: $err");
}

# ---- 3. the GSS exchange (code 7) --------------------------------------------------
{   # NPS sends AUTH_OK with no server token (measured for #107): fail.
    my ($err) = login(code => 7, auth => sub {
        my ($c, $rd) = @_;
        my $n = unpack('N', $rd->(4)); my $tok = $rd->($n - 4);
        return 0 unless $tok eq $TOKEN;
        syswrite($c, 'R' . pack('N', 0));
        return 0;
    });
    check($err =~ /GSS exchange did not complete mutual authentication/,
        "gss: AUTH_OK after one token, no server proof, fails: $err");
}
{   # A server that continues (code 8) with a token that completes the context.
    local $FAKE{gss_in} = 'SERVER-TOKEN';
    my ($err, $one) = login(code => 7, auth => sub {
        my ($c, $rd) = @_;
        my $n = unpack('N', $rd->(4)); $rd->($n - 4);
        syswrite($c, 'R' . pack('N', 8) . lp('SERVER-TOKEN') . 'R' . pack('N', 0));
        return 1;
    });
    check(!$err && ($one // '') eq '1', 'gss: continue + a server token + AUTH_OK logs in' . ($err ? ": $err" : ''));
}

# ---- 4. the token surgery --------------------------------------------------------------
check(Smart::Wire::Kerberos::strip_gss($TOKEN) eq $AP_REQ, 'strip_gss: short-form length');
{
    my $big = "\x6e" . ('z' x 300);
    my $inner = "\x06" . chr(length $OID) . $OID . "\x01\x00" . $big;
    my $tok = "\x60\x82" . pack('n', length $inner) . $inner;
    check(Smart::Wire::Kerberos::strip_gss($tok) eq $big, 'strip_gss: long-form length');
    my $w = Smart::Wire::Kerberos::wrap_gss($big);
    check(substr($w, 0, 2) eq "\x60\x82" && substr($w, -length $big) eq $big, 'wrap_gss: long-form length');
}
for my $bad (["\x61\x03abc", qr/expected 0x60/], ["\x60\x05\x07\x01\x01\x01\x00", qr/no mech OID/],
             ["\x60\x0e\x06\x09$OID\x01\x00\x30", qr/not the AP-REQ tag/], ["\x60\x85", qr/bad GSS token length/]) {
    my $ok = eval { Smart::Wire::Kerberos::strip_gss($bad->[0]); 1 };
    check(!$ok && $@ =~ $bad->[1], "strip_gss refuses a bad token: " . ($@ =~ s/ at .*//sr));
}

# ---- 5. a missing GSSAPI module --------------------------------------------------------
{
    local $Smart::Wire::Kerberos::BACKEND = 'Smart::Wire::Kerberos::GSS';
    local @INC = (sub { die "blocked for the test\n" if $_[1] eq 'GSSAPI.pm'; return }, @INC);
    local $INC{'GSSAPI.pm'};
    delete $INC{'GSSAPI.pm'};
    my ($err) = login(code => 2, auth => sub { 0 });
    check($err =~ /needs the Perl module GSSAPI/ && $err =~ /perl-GSSAPI/ && $err =~ /libgssapi-perl/,
        "a missing GSSAPI module gives the install hint: $err");
}

# ---- 6. DBI: the DSN keys reach the client ----------------------------------------------
{
    my %got;
    no warnings 'redefine';
    local *Smart::Wire::Client::connect = sub { my ($c, %o) = @_; %got = %o; return bless {}, 'Smart::Wire::Client' };
    local *Smart::Wire::Client::disconnect = sub { 1 };
    my $dbh = DBI->connect('dbi:SmartWire:host=h;database=D;kerberos=1;krb_host=nps.example.test', 'adam', undef,
        { RaiseError => 0, PrintError => 0 });
    check($dbh && ($got{kerberos} // '') eq '1' && ($got{krb_host} // '') eq 'nps.example.test' && !defined $got{password},
        'DBI: the DSN keys kerberos and krb_host reach the client');
    %got = ();
    $dbh = DBI->connect('dbi:SmartWire:host=h;database=D', 'adam', undef,
        { RaiseError => 0, PrintError => 0, sw_kerberos => 1 });
    check($dbh && ($got{kerberos} // '') eq '1', 'DBI: the attribute sw_kerberos reaches the client');
}
{   # A misspelt kerberos value is refused before any network I/O.
    my $dialed = 0;
    no warnings 'redefine';
    local *IO::Socket::INET::new = sub { $dialed++; die "network I/O\n" };
    my $ok = eval { Smart::Wire::Client->connect(host => '127.0.0.1', database => 'D', user => 'u', kerberos => 'ja'); 1 };
    check(!$ok && $@ =~ /kerberos must be/ && !$dialed, 'kerberos=ja is refused before any I/O');
}

print $f ? "$f FAILED\n" : "all passed\n";
exit($f ? 1 : 0);

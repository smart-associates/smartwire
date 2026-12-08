#!/usr/bin/env perl
# Tests for #273: the reason of a refused connect. NPS answers a wrong
# database name with a FRAMED 'E' (measured live on NPS 7.2 and 11.2:
# int32 0 marker, int32 length, 'FATAL 1:  Database "X" does not exist.'
# and a NUL), and a bad password with bare text up to a NUL. The old reader
# split the framed form at its first NUL and gave an empty reason. The
# reader must accept the bare, the framed and the length-only forms, never
# read past a frame, and never block (a deadline).
#
# Offline: a forked loopback fake appliance accepts the handshake and then
# answers with a scripted 'E'.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;
use Time::HiRes ();

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; print "FAILED: $msg\n" }

# fake($bytes, $at, $hold): answer every handshake frame with 'N' until
# CLIENT_DONE, then send 'R' with AUTH_REQ_OK and $bytes. With $at set to a
# handshake code (for example 2 = DB), send $bytes in place of the 'N' for
# that frame. With $hold, keep the socket open for that many seconds.
sub fake {
    my ($bytes, $at, $hold) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    my $pid = fork // die $!;
    if ($pid) { close $ls; return ($port, $pid) }
    local $SIG{ALRM} = sub { exit 1 }; alarm 30;
    my $n = $ls->accept or exit 1;
    my $rd = sub { my $k = shift; my $b = '';
        while (length $b < $k) { my $g = sysread($n, $b, $k - length $b, length $b); return undef unless $g } $b };
    my $first = 1;
    while (1) {
        my $h = $rd->(4) // exit 1;
        my $p = $rd->(unpack('N', $h) - 4) // exit 1;
        my $code = unpack('n', $p);
        if (defined $at && $code == $at && !$first) { syswrite($n, $bytes); sleep($hold // 0); exit 0 }
        $first = 0;
        last if $code == 1000;
        syswrite($n, 'N');
    }
    syswrite($n, defined $at && $at == 1000 ? $bytes : 'R' . pack('N', 0) . $bytes);
    sleep($hold // 0);
    exit 0;
}
sub try_connect {
    my ($port) = @_;
    my $t0 = Time::HiRes::time();
    my $ok = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port, database => 'NODB',
                                                 user => 'u', password => 'p'); 1 };
    return ($ok, $@, Time::HiRes::time() - $t0);
}

my $DBTEXT = "FATAL 1:  Database \"SW273_NODB\" does not exist.\n";
local $Smart::Wire::Client::HANDSHAKE_ERROR_SECONDS = 2;

# 1. The framed form, exactly as NPS 7.2 and 11.2 send it.
{
    my ($port, $pid) = fake('E' . pack('N N', 0, length($DBTEXT) + 1) . $DBTEXT . "\0");
    my ($ok, $e) = try_connect($port);
    check(!$ok && $e =~ /Database "SW273_NODB" does not exist\./, "the framed E gives the reason: $e");
    waitpid($pid, 0);
}

# 2. The bare form (a bad password).
{
    my ($port, $pid) = fake("E" . "Password authentication failed for user 'u'\0");
    my ($ok, $e) = try_connect($port);
    check(!$ok && $e =~ /Password authentication failed for user 'u'/, "the bare E gives the reason: $e");
    waitpid($pid, 0);
}

# 3. The length-only form.
{
    my ($port, $pid) = fake('E' . pack('N', length($DBTEXT)) . $DBTEXT);
    my ($ok, $e) = try_connect($port);
    check(!$ok && $e =~ /does not exist/, "the length-only E gives the reason: $e");
    waitpid($pid, 0);
}

# 4. Never past the frame: the bytes after the frame are not in the reason.
{
    my ($port, $pid) = fake('E' . pack('N N', 0, 10) . "Bad thing\0" . "EXTRA-BYTES\0");
    my ($ok, $e) = try_connect($port);
    check(!$ok && $e =~ /Bad thing/ && $e !~ /EXTRA/, "the reason stops at the end of the frame: $e");
    waitpid($pid, 0);
}

# 5. Never block: a frame that promises more bytes than arrive, and a bare
#    text with no NUL, on a socket that stays open.
{
    my ($port, $pid) = fake('E' . pack('N N', 0, 400) . 'Part of a reason', undef, 8);
    my ($ok, $e, $t) = try_connect($port);
    check(!$ok && $t < 6, sprintf('a short frame ends at the deadline (%.1f s): %s', $t, $e));
    check($e =~ /Part of a reason/, "the part that arrived is the reason: $e");
    kill 'TERM', $pid; waitpid($pid, 0);
    ($port, $pid) = fake('E' . 'no terminator', undef, 8);
    ($ok, $e, $t) = try_connect($port);
    check(!$ok && $t < 6 && $e =~ /no terminator/, sprintf('a bare text with no NUL ends at the deadline (%.1f s): %s', $t, $e));
    kill 'TERM', $pid; waitpid($pid, 0);
}

# 6. Nothing after 'E', then EOF: an honest "no reason", never an empty one.
{
    my ($port, $pid) = fake('E');
    my ($ok, $e) = try_connect($port);
    check(!$ok && $e =~ /the server gave no reason/, "an empty E says so: $e");
    waitpid($pid, 0);
}

# 7. An 'E' in place of a handshake 'N' (the database step).
{
    my ($port, $pid) = fake('E' . pack('N N', 0, length($DBTEXT) + 1) . $DBTEXT . "\0", 2);
    my ($ok, $e) = try_connect($port);
    check(!$ok && $e =~ /send_database: authentication failed: .*does not exist/, "an E at a handshake step gives the reason: $e");
    waitpid($pid, 0);
}

# 8. An 'E' in place of the authentication request 'R'.
{
    my ($port, $pid) = fake('E' . pack('N N', 0, length($DBTEXT) + 1) . $DBTEXT . "\0", 1000);
    my ($ok, $e) = try_connect($port);
    check(!$ok && $e =~ /^authentication failed: .*does not exist/, "an E in place of R gives the reason: $e");
    waitpid($pid, 0);
}

print $fail ? "FAILED $fail\n" : "ok: connect_error_273_test\n";
exit($fail ? 1 : 0);

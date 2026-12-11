#!/usr/bin/env perl
# Test for #1024 and #984: the session statements of the connect, against a
# forked loopback server that records them.
#  - SET CLIENT_VERSION is the first statement after login (#1024).
#  - When the typmod probe statement fails, the connect falls back to a plain
#    SET DateStyle, warns, and leaves the header undef (#984, S1).
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;

my $f = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $f++; warn "FAILED: $msg\n" }
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }

# $answer->($sql) gives the bytes (before 'Z') for one statement text.
# Returns ($client, $warning, \@statements).
sub login {
    my ($answer) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $pr, my $pw) or die $!;
    my $pid = fork // die $!;
    if (!$pid) {
        close $pr;
        local $SIG{ALRM} = sub { exit 0 };
        alarm 10;
        my $c = $ls->accept;
        my $rd = sub { my $n = shift; my $b = ''; while (length $b < $n) {
            my $got = sysread($c, $b, $n - length $b, length $b); last unless $got } $b };
        while (1) {
            my $n = unpack('N', $rd->(4)); my $op = unpack('n', $rd->($n - 4));
            last if $op == 1000;
            syswrite($c, 'N');
        }
        syswrite($c, 'R' . pack('N', 0) . msg('K', pack('l> l>', 77, 88)) . msg('Z'));
        my @sql;
        while (1) {
            my $b = '';
            while ($b !~ /\0\z/ || length $b < 6) { my $got = sysread($c, $b, 1, length $b); last unless $got }
            last unless length $b;
            (my $t = $b) =~ s/^.{5}//s;
            $t =~ s/\0\z//;
            push @sql, $t;
            syswrite($c, $answer->($t) . msg('Z'));
            last if $t eq "SELECT 1";
        }
        print {$pw} join("\n", @sql);
        close $pw;
        exit 0;
    }
    close $pw;
    close $ls;
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 15;
    my $warn = '';
    my $client = do {
        local $SIG{__WARN__} = sub { $warn .= $_[0] };
        eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port, database => 'D',
            user => 'u', password => 'p') };
    };
    my $err = $@;
    # A last statement lets the fake server end its loop.
    $client->query('SELECT 1') if $client;
    $client->disconnect if $client;
    undef $client;
    alarm 0;
    my @sql = split /\n/, do { local $/; my $x = <$pr>; $x // '' };
    waitpid($pid, 0);
    return ($err, $warn, \@sql);
}

# ---- 1. CLIENT_VERSION is the first session statement --------------------------------
{
    my ($err, $warn, $sql) = login(sub { msg('C', "SET VARIABLE\0") });
    check(!$err, "connect works ($err)");
    check(@$sql && $sql->[0] eq "SET CLIENT_VERSION = 'Release 12.0.5.0'",
        "the first statement is SET CLIENT_VERSION ($sql->[0])");
    check(($sql->[1] // '') =~ /nz_encoding/, 'nz_encoding follows it');
}

# ---- 2. the probe statement fails: the connect falls back to SET DateStyle -------------
{
    my ($err, $warn, $sql) = login(sub {
        my $t = shift;
        return msg('E', "ERROR:  probe refused\n\0") if $t =~ /SW_TYPMOD_PROBE/;
        return msg('C', "SET VARIABLE\0");
    });
    check(!$err, "probe failure: the connect still works ($err)");
    check(($sql->[2] // '') =~ /SW_TYPMOD_PROBE/, 'the probe text was sent');
    check(($sql->[3] // '') eq "set DateStyle to 'ISO'", "fallback: plain SET DateStyle follows (" . ($sql->[3] // 'none') . ')');
    check($warn =~ /typmod probe failed/, 'a warning names the failed probe');
}

print $f ? "$f FAILED\n" : "all passed\n";
exit($f ? 1 : 0);

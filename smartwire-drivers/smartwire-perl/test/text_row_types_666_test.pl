#!/usr/bin/env perl
# Test for #666: a query with no FROM (the text 'D' row path) gives the same
# BOOLEAN and VARBINARY value as the table path: 'true'/'false' and raw bytes.
# NPS sends t/f and the text X'00FF'. Before the fix the driver gave those
# texts as they came. Offline: a forked loopback fake appliance.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "  ok   $msg\n"; return } $fail++; warn "FAILED: $msg\n" }
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
# One text-row SELECT: $cols = [[name, oid], ...], @vals = the text of each column.
sub sel {
    my ($cols, @vals) = @_;
    my $t = pack('n', scalar @$cols) . join('', map { "$_->[0]\0" . pack('l> n l> C', $_->[1], -1, -1, 0) } @$cols);
    my ($bits, $d) = (0, '');
    for my $i (0 .. $#vals) { $bits |= 0x80 >> $i; $d .= pack('l>', 4 + length $vals[$i]) . $vals[$i] }
    return msg('T', $t) . msg('D', chr($bits) . $d) . msg('C', "SELECT 1\0");
}
my %script = (
    'types' => sel([[B => 16], [F => 16], [VB => 2568], [HL => 2569], [E => 2568], [T => 25]],
                   't', 'f', "X'00FF'", "X'0102'", "X''", 't'),
    'bad'   => sel([[VB => 2568]], '00FF'),
    # ST_GEOMETRY (oid 2552) comes in the same X'..' text form (measured live).
    'geo'    => sel([[G => 2552], [GE => 2552]], "X'0102FF'", "X''"),
    'geobad' => sel([[G => 2552]], '0102FF'),
    'odd'   => sel([[VB => 2568]], "X'0'"),
);

my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1) or die $!;
my $port = $ls->sockport;
my $pid = fork // die $!;
if (!$pid) {
    local $SIG{ALRM} = sub { exit 1 }; alarm 60;
    my $n;
    while (1) {    # one child for each connection
        $n = $ls->accept or exit 1;
        my $kid = fork // exit 1;
        last unless $kid;
        close $n;
    }
    my $rd = sub { my $k = shift; my $b = '';
        while (length $b < $k) { my $g = sysread($n, $b, $k - length $b, length $b); return undef unless $g } $b };
    while (1) {
        my $h = $rd->(4) // exit 1;
        my $p = $rd->(unpack('N', $h) - 4) // exit 1;
        last if unpack('n', $p) == 1000;
        syswrite($n, 'N');
    }
    syswrite($n, 'R' . pack('N', 0) . msg('K', pack('l> l>', 7, 9)) . msg('Z'));
    my $buf = '';
    while (1) {
        my $g = sysread($n, $buf, 65536, length $buf);
        last unless $g;
        while ($buf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
            my $sql = $2; substr($buf, 0, length($1) + length($2) + 1, '');
            my $a = $sql =~ /^set /i ? msg('C', "SET VARIABLE\0") : ($script{$sql} // msg('E', "ERROR:  unscripted\n\0"));
            syswrite($n, $a . msg('Z'));
        }
    }
    exit 0;
}
close $ls;
sub conn { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port, database => 'D', user => 'u', password => 'p') }
my $c = conn();
my $res = $c->query('types');
my %r; @r{ map { $_->{name} } @{ $res->{columns} } } = @{ $res->{rows}[0] };
check($r{B} eq 'true', "BOOLEAN t is 'true' (got $r{B})");
check($r{F} eq 'false', "BOOLEAN f is 'false' (got $r{F})");
check($r{VB} eq "\x00\xff" && !utf8::is_utf8($r{VB}), "VARBINARY X'00FF' is the bytes 00 ff");
check($r{HL} eq "\x01\x02", "hex literal X'0102' is the bytes 01 02");
check(defined $r{E} && $r{E} eq '', "VARBINARY X'' is the empty string");
check($r{T} eq 't', "a text column 't' is unchanged");
for my $k (qw(bad odd)) {
    my $x = conn();
    my $ok = eval { $x->query($k); 1 };
    check(!$ok && $@ =~ /VARBINARY text is not X'\.\.'/, "malformed VARBINARY text ($k) dies");
}
{   # ST_GEOMETRY in a text row gives the bytes, as a table row does.
    my $g = $c->query('geo')->{rows}[0];
    check($g->[0] eq "\x01\x02\xff" && !utf8::is_utf8($g->[0]), "ST_GEOMETRY X'0102FF' is the bytes 01 02 ff");
    check(defined $g->[1] && $g->[1] eq '', "ST_GEOMETRY X'' is the empty string");
    my $x = conn();
    my $ok = eval { $x->query('geobad'); 1 };
    check(!$ok && $@ =~ /ST_GEOMETRY text is not X'\.\.'/, "malformed ST_GEOMETRY text dies (got: $@)");
}
kill 'TERM', $pid; waitpid($pid, 0);
exit($fail ? 1 : 0);

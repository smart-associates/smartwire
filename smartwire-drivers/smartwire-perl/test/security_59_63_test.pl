#!/usr/bin/env perl
# Regression tests for #63 ('N' to SSL_NEGOTIATE is fatal when certificate
# verification was requested) and #59 (_dbos_parse and _dbos_field_pos bound
# every server-chosen count by the body). Offline: a forked loopback server
# plays an on-path attacker; the parser tests need no socket.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;
use File::Temp qw(tempdir);

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
my $missing_pem = tempdir(CLEANUP => 1) . '/ca.pem';

my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }

# ---- #63 ------------------------------------------------------------------
sub strip_session {
    my %opt = @_;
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
        for (1 .. 3) { my $n = unpack('N', $rd->(4)); $rd->($n - 4); syswrite($c, 'N') }
        my $h = $rd->(4);
        my $after = length($h) == 4 ? $rd->(unpack('N', $h) - 4) : '';
        syswrite($w, $after); close $w; close $c; exit 0;
    }
    close $w; close $ls;
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 10;
    my $c = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
        database => 'D', user => 'u', password => 'p', %opt) };
    my $err = $@;
    alarm 0;
    waitpid($pid, 0);
    local $/; my $after = <$r> // '';
    return ($err, $after);
}

for my $o ({ security_level => 2, ssl_verify => 'ca' },
           { security_level => 2, ssl_verify => ' FULL ' },
           { security_level => 0, ssl_root_cert => $missing_pem }) {
    my ($err, $after) = strip_session(%$o);
    my $d = join(',', map { "$_=$o->{$_}" } sort keys %$o);
    check($err =~ /certificate verification was requested/, "$d: must refuse 'N', got: $err");
    check($after eq '', "$d: no frame may follow the stripped 'N'");
    print "ok #63 'N' refused $d\n";
}
{
    my ($err, $after) = strip_session(security_level => 2, ssl_verify => 'none');
    check(substr($after, 0, 3) eq "\x00\x03u", "control: USER frame expected ($err)");
    print "ok #63 control: level 2 without verification still continues\n";
}

# ---- #59 ------------------------------------------------------------------
for my $nf (2147483647, 3000000, 2, -1) {
    my $body = pack('l>9', 0, 0, 0, 0, 0, 0, 0, 0, $nf) . ("\0" x 36);   # room for 1 field
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 5;
    my $d = eval { Smart::Wire::Client::_dbos_parse($body) };
    my $err = $@;
    alarm 0;
    check($err =~ /malformed row descriptor/, "num_fields $nf: must croak, got '$err'");
    print "ok #59 num_fields $nf refused\n";
}
{
    my $body = pack('l>9', 0, 0, 0, 0, 0, 0, 0, 0, 1) . pack('l>9', 0) ;
    my $d = eval { Smart::Wire::Client::_dbos_parse($body) };
    check($d && $d->{num_fields} == 1, "control: one field parses ($@)");
    print "ok #59 control: a correct descriptor still parses\n";
}
# #56 counterpart: a field size above 64 KiB (it drives the CHAR padding) is refused
for my $fs (65537, 2147483647, -1) {
    my $body = pack('l>9', 0, 0, 0, 0, 0, 0, 0, 0, 1) . pack('l>9', 21, $fs, 0, 0, 0, 0, 0, 0, 0);
    my $d = eval { Smart::Wire::Client::_dbos_parse($body) };
    check($@ =~ /field size .* out of range/, "field size $fs: must croak, got '$@'");
}
{
    my $body = pack('l>9', 0, 0, 0, 0, 0, 0, 0, 0, 1) . pack('l>9', 21, 65536, 0, 0, 0, 0, 0, 0, 0);
    my $d = eval { Smart::Wire::Client::_dbos_parse($body) };
    check($d && $d->{size}[0] == 65536, "control: field size 65536 parses ($@)");
    print "ok #56 Perl field size bounded\n";
}
# varying-field walk: zero length and an index past the record are refused
{
    my $d = { fixed => [0], offset => [1000000], fixed_fields_size => 2, num_fields => 1 };
    my $rec = "\0" x 8;
    eval { Smart::Wire::Client::_dbos_field_pos($d, \$rec, 0) };
    check($@ =~ /malformed row/, "field_pos huge index: must croak");
    $d->{offset} = [1];
    eval { Smart::Wire::Client::_dbos_field_pos($d, \$rec, 0) };
    check($@ =~ /malformed row: varying field length 0/, "field_pos zero length: must croak, got '$@'");
    my $ok = "\0\0" . pack('v', 4) . "ab" . "\0\0";
    my $p = eval { Smart::Wire::Client::_dbos_field_pos($d, \$ok, 0) };
    check(defined $p && $p == 6, "control: walk over one 4-byte field ends at 6 ($@)");
    print "ok #59 field_pos bounded\n";
}

exit($fail ? 1 : 0);

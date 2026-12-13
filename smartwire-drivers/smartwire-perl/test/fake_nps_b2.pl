# A scripted fake NPS appliance for the offline tests of batch B2 (bulk
# load, parser abort, settle of a finished stream). A forked child plays the
# server on a loopback port. For each simple query ('P') of the client it
# calls the handler of the test with the SQL text and an I/O object. A
# second connection to the port is a CancelRequest: the child counts it.
# The child reports one line per event through a pipe; finish() returns them.
#
#   require "$FindBin::Bin/fake_nps_b2.pl";
#   my $f = FakeNPS::start(sub { my ($sql, $io) = @_; $io->send(FakeNPS::tag('SELECT 1')) });
#   my $c = $f->{client};          # a Smart::Wire::Client on that socket
#   ...
#   my @report = $f->finish;       # 'sql <text>', 'cancel', 'file <hex>', ...
package FakeNPS;
use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;
use Time::HiRes ();

use constant { PID => 4242, KEY => 77 };

sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub ready { msg('Z') }
# A CommandComplete tag and ReadyForQuery.
sub tag { msg('C', "$_[0]\0") . ready() }
# A server error and ReadyForQuery.
sub error { msg('E', "ERROR:  $_[0]\0") . ready() }
# A text-row result: $cols = [names], $rows = [[values or undef]]. OID 25 (text).
sub rowset {
    my ($cols, $rows, $no_end) = @_;
    my $t = pack('n', scalar @$cols);
    $t .= $_ . "\0" . pack('l>', 25) . pack('n', 0xffff) . pack('l>', -1) . "\0" for @$cols;
    my $out = msg('T', $t);
    for my $r (@$rows) {
        my $bm = "\0" x int((@$cols + 7) / 8);
        my $vals = '';
        for my $i (0 .. $#$cols) {
            next unless defined $r->[$i];
            vec($bm, 7 - $i % 8 + 8 * int($i / 8), 1) = 1;
            my $v = $r->[$i];
            utf8::encode($v) if utf8::is_utf8($v);
            $vals .= pack('l>', 4 + length $v) . $v;
        }
        $out .= msg('D', $bm . $vals);
    }
    return $no_end ? $out : $out . tag('SELECT ' . scalar @$rows);
}
# The external-table log frame 'e': the server writes $text as the file
# $dir/$name<suffix of $type> on the client (type 1 = .nzlog, 2 = .nzbad).
sub log_frame {
    my ($dir, $name, $type, $text) = @_;
    return "e\xff\xff\xff\xff" . pack('N', length($dir) + 1) . $dir . "\0" . $name . "\0" . pack('N', $type)
         . (length $text ? pack('N', length $text) . $text : '') . pack('N', 0);
}
# The parser abort 'x' of the server (a load reached MAXERRORS).
sub parser_abort { "x\xff\xff\xff\xff\0\0\0\0" }
# The 'u' unload request: the server asks the client to write $path.
sub unload_request {
    my ($path) = @_;
    return "u\xff\xff\xff\xff" . ("\0" x 10) . ("\0" x 16) . pack('N', length($path) + 1) . $path . "\0";
}
# The unload data stream: the leading pad, one DATA block and DONE.
sub unload_data { my ($data) = @_; return "U\xff\xff\xff\xff" . pack('N', 0) . pack('NN', 1, length $data) . $data . pack('N', 3) }

package FakeNPS::IO;
sub new { my ($c, %o) = @_; return bless {%o}, $c }
sub send { my ($io, $b) = @_; my $s = $io->{s}; syswrite($s, $b) }
sub report { my ($io, $line) = @_; my $w = $io->{w}; print {$w} "$line\n" }
sub read {
    my ($io, $n) = @_;
    my $b = '';
    while (length $b < $n) { my $g = sysread($io->{s}, $b, $n - length $b, length $b); last unless $g }
    return $b;
}
# Wait for a CancelRequest on the listener, up to $secs. True when one came.
sub wait_cancel {
    my ($io, $secs) = @_;
    my $sel = IO::Select->new($io->{ls});
    my $end = Time::HiRes::time() + $secs;
    while ((my $left = $end - Time::HiRes::time()) > 0) {
        next unless $sel->can_read($left);
        my $c = $io->{ls}->accept or next;
        $io->read_from($c, 16);
        $io->report('cancel');
        close $c;
        return 1;
    }
    return 0;
}
sub read_from { my ($io, $c, $n) = @_; my $b = ''; while (length $b < $n) { my $g = sysread($c, $b, $n - length $b, length $b); last unless $g } $b }
# Play the server side of a client-file load: ask for $name, take the
# blocks to DONE (or the ERROR frame). Returns the file bytes, or undef
# after an ERROR frame. Reports 'file <bytes as hex>' or 'load error frame'.
sub load_file {
    my ($io, $name, $block) = @_;
    $io->send("l\xff\xff\xff\xff" . pack('N', 0) . $name . "\0" . pack('N', 1));
    $io->read(4);    # client version
    $io->send(pack('N', 1) . pack('l>', $block // 65536));
    my $data = '';
    while (1) {
        my $st = unpack('N', $io->read(4));
        if (!defined $st) { $io->report('load eof'); return undef }
        if ($st == 1) { my $n = unpack('N', $io->read(4)); $data .= $io->read($n); next }
        if ($st == 3) { $io->report('file ' . unpack('H*', $data)); return $data }
        $io->read(8);    # the rest of the 12-byte ERROR frame
        $io->report('load error frame');
        return undef;
    }
}

package FakeNPS;

# start($handler) forks the fake server. $handler->($sql, $io) answers one
# query. Returns { client => Smart::Wire::Client, finish => sub }.
sub start {
    my ($handler, %o) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if (!$pid) {
        close $r;
        select((select($w), $| = 1)[0]);
        my $main = $ls->accept;
        my $io = FakeNPS::IO->new(s => $main, w => $w, ls => $ls);
        my $sel = IO::Select->new($ls, $main);
        while (1) {
            my @ready = $sel->can_read(30) or last;
            my $quit = 0;
            for my $h (@ready) {
                if ($h == $ls) { my $c = $ls->accept or next; $io->read_from($c, 16); $io->report('cancel'); close $c; next }
                my $t = '';
                my $g = sysread($main, $t, 1);
                if (!$g) { $io->report('eof'); $quit = 1; last }
                if ($t ne 'P') { $io->report('unexpected ' . unpack('H*', $t)); $quit = 1; last }
                $io->read(4);
                my $sql = '';
                while (1) { my $b = $io->read(1); last if $b eq "\0" || $b eq ''; $sql .= $b }
                $io->report("sql $sql");
                $handler->($sql, $io);
            }
            last if $quit;
        }
        close $w;
        exit 0;
    }
    close $w;
    close $ls;
    my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp') or die $!;
    require Smart::Wire::Client;
    my $c = bless { s => $s, rbuf => '', rpos => 0, busy => 0, running => 0, host => '127.0.0.1',
                    port => $port, peer_ip => '127.0.0.1', peer_port => $port, notices => [],
                    backend_pid => PID, backend_key => KEY, %{ $o{client} // {} } }, 'Smart::Wire::Client';
    my $finish = sub {
        close $c->{s} if $c->{s};
        $c->{s} = undef;
        my @rep = <$r>;
        chomp @rep;
        waitpid $pid, 0;
        return @rep;
    };
    return bless { client => $c, finish => $finish, pid => $pid }, 'FakeNPS::Run';
}

package FakeNPS::Run;
sub finish { my $f = shift; return $f->{finish}->() }

1;

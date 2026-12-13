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
use File::Basename ();
use File::Temp ();

use constant { PID => 4242, KEY => 77 };

# GUARD TESTS NEVER HANG (review of Node #1114 and .NET #1122): a test that
# uses this fake has a time limit for the whole run. When a guard that ends
# a wait (a cancel, a drain, a timeout) is gone, the test fails at the limit
# and does not hang CI. SMARTWIRE_TEST_TIMEOUT sets another limit in seconds.
# The limit uses alarm, so on Windows (no alarm in a blocking read) it is
# only a limit between statements.
our $LIMIT;
sub on_limit { print "FAILED - the test ran past its time limit; a guard that ends a wait is gone\n"; POSIX::_exit(1) }
sub watchdog {
    my ($secs) = @_;
    require POSIX;
    $LIMIT = $ENV{SMARTWIRE_TEST_TIMEOUT} || $secs;
    $SIG{ALRM} = \&on_limit;
    alarm $LIMIT;
}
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

# Unescape one record of a load file (escape_rules of bulk-load.json): the
# fields, with undef for the NULL marker \N.
sub parse_records {
    my ($data) = @_;
    my (@recs, @f, $cur, $esc, $raw);
    ($cur, $raw) = ('', '');
    for my $ch (split //, $data) {
        if ($esc) { $cur .= $ch; $raw .= "\\$ch"; $esc = 0; next }
        if ($ch eq "\\") { $esc = 1; next }
        if ($ch eq '|' || $ch eq "\n") {
            push @f, $raw eq "\\N" ? undef : $cur;
            ($cur, $raw) = ('', '');
            if ($ch eq "\n") { push @recs, [@f]; @f = () }
            next;
        }
        $cur .= $ch;
        $raw .= $ch;
    }
    return \@recs;
}

# A handler that plays NPS for the bulk load. %o:
#   tables  => { 'SCHEMA.TABLE' => [[name, format_type], ...] } (existing tables)
#   relation_type => 'TABLE' (of the existing tables)
#   bad     => a field value that makes a row bad (default 'BAD')
#   ask_for => a file name to ask for in place of the one of the SQL
#   no_read => 1: answer the INSERT with a tag and never ask for the file
#   inserted => a count for the INSERT tag in place of the real one
#   tag     => a tag in place of the INSERT tag
#   insert_error => an error text for the INSERT (after the file is read)
#   before_end => bytes to send after the file is read and before the end
#   log_dir => a directory for the log frame in place of the LOGDIR of the SQL
#   log_text => the .nzlog body after 'Found bad records' in place of the made one
#   on_insert => sub { my ($io, $sql, $file) = @_ } (runs after the file is read; true = done)
# Reports: 'sql ...' (start), 'rows <json>' of the loaded file, 'perm f=.. d=..'.
sub load_handler {
    my (%o) = @_;
    require JSON::PP;
    my $json = JSON::PP->new->canonical;
    my $bad = $o{bad} // 'BAD';
    return sub {
        my ($sql, $io) = @_;
        if ($sql =~ /\ASELECT CURRENT_SCHEMA\z/) { $io->send(rowset(['CURRENT_SCHEMA'], [['ADMIN']])); return }
        if ($sql =~ /WHERE schema = '((?:[^']|'')*)' AND name = '((?:[^']|'')*)'/) {
            my ($sch, $rel) = ($1, $2);
            s/''/'/g for $sch, $rel;
            my $cols = $o{tables}{"$sch.$rel"};
            my @names = qw(DATABASE SCHEMA RELATION RELATION_TYPE ATTNUM ATTNAME FORMAT_TYPE ATTNOTNULL COLDEFAULT DESCRIPTION ATTTYPID ATTCOLLENG);
            my $n = 0;
            $io->send(rowset(\@names, [ map { ['DB', $sch, $rel, $o{relation_type} // 'TABLE', ++$n, $_->[0], $_->[1], 'f', undef, undef, 0, 0] } @{ $cols // [] } ]));
            return;
        }
        if ($sql =~ /\A(BEGIN|COMMIT|ROLLBACK|CREATE TABLE|DROP TABLE)/) {
            my $t = $1;
            $io->send(tag($t eq 'CREATE TABLE' ? 'CREATE TABLE' : $t eq 'DROP TABLE' ? 'DROP TABLE' : $t));
            return;
        }
        if ($sql =~ /\AINSERT INTO .* FROM EXTERNAL '((?:[^']|'')*)'/s) {
            (my $file = $1) =~ s/''/'/g;
            my ($maxerr) = $sql =~ /MAXERRORS (\d+)/;
            my ($logdir) = $sql =~ /LOGDIR '((?:[^']|'')*)'/;
            $logdir =~ s/''/'/g if defined $logdir;
            $logdir = $o{log_dir} if defined $o{log_dir};
            if ($o{no_read}) { $io->send(tag('INSERT 0 ' . ($o{inserted} // 0))); return }
            my @fst = stat $file;
            my @dst = stat File::Basename::dirname($file);
            $io->report(sprintf('perm f=%o d=%o', $fst[2] & 07777, $dst[2] & 07777)) if @fst && @dst;
            my $data = $io->load_file($o{ask_for} // $file);
            if (!defined $data) { $io->send(parser_abort() . error('Transaction rolled back by client')); return }
            my $recs = parse_records($data);
            $io->report('rows ' . $json->encode($recs));
            return if $o{on_insert} && $o{on_insert}->($io, $sql, $file);
            my ($log, $nbad) = ('', 0);
            for my $i (0 .. $#$recs) {
                for my $j (0 .. $#{ $recs->[$i] }) {
                    next unless defined $recs->[$i][$j] && $recs->[$i][$j] eq $bad;
                    $nbad++;
                    $log .= sprintf("  %d: %d(1) [%d, INT8] expected an integer, \"%s\"\n", $nbad, $i + 1, $j + 1, $bad);
                    last;
                }
            }
            $log = $o{log_text} if defined $o{log_text} && $nbad;
            my $out = $o{before_end} // '';
            $out .= log_frame($logdir, 'load', 1, "Found bad records\n\n$log") if $nbad && defined $logdir;
            if ($o{insert_error}) { $io->send($out . error($o{insert_error})); return }
            if ($maxerr && $nbad >= $maxerr) {
                $io->send(parser_abort() . $out . error('External Table : count of bad input rows reached maxerrors limit'));
                return;
            }
            $io->send($out . tag($o{tag} // 'INSERT 0 ' . ($o{inserted} // (@$recs - $nbad))));
            return;
        }
        if ($sql eq 'SELECT 42') { $io->send(rowset(['N'], [['42']])); return }
        $io->send(error("fake: no answer for $sql"));
    };
}

# start($handler) forks the fake server. $handler->($sql, $io) answers one
# query. Returns { client => Smart::Wire::Client, finish => sub }.
sub start {
    my ($handler, %o) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    # The child writes its report lines to a file, not to a pipe: the
    # parent reads them only at the end, and a Windows pipe holds about
    # 4 KB, so a pipe would block the child (and the test) on a long SQL text.
    my ($rfh, $rpath) = File::Temp::tempfile('fake-nps-b2-XXXXXX', TMPDIR => 1, UNLINK => 0);
    close $rfh;
    my $pid = fork // die $!;
    if (!$pid) {
        open my $w, '>>', $rpath or die "report file: $!";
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
    close $ls;
    my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp') or die $!;
    require Smart::Wire::Client;
    my $c = bless { s => $s, rbuf => '', rpos => 0, busy => 0, running => 0, host => '127.0.0.1',
                    port => $port, peer_ip => '127.0.0.1', peer_port => $port, notices => [],
                    backend_pid => PID, backend_key => KEY, %{ $o{client} // {} } }, 'Smart::Wire::Client';
    my $finish = sub {
        close $c->{s} if $c->{s};
        $c->{s} = undef;
        waitpid $pid, 0;
        open my $r, '<', $rpath or die "report file: $!";
        my @rep = <$r>;
        close $r;
        unlink $rpath;
        chomp @rep;
        return @rep;
    };
    return bless { client => $c, finish => $finish, pid => $pid }, 'FakeNPS::Run';
}

package FakeNPS::Run;
sub finish { my $f = shift; return $f->{finish}->() }

1;

#!/usr/bin/env perl
# Test for #817: DBI state carries the SQLSTATE of a server error, mapped
# from the rows of the sync Python driver's error-rules.json (a byte copy in
# Smart::Wire::ErrorRules; a drift check below). The error text stays.
#
# Offline: a forked loopback fake appliance does the login, answers queries
# by name, sends rows without blocking from a queue of whole messages, and
# obeys the cancel request on a second connection (it drops the rows not yet
# sent and answers "Query was cancelled."), as NPS does. An early finish
# must never send that cancel while rows flow: on NPS 7.2 that is the likely
# cause of an appliance restart in a live test (2026-12-09). It reports what it
# saw through a pipe.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use Smart::Wire::Client;
use Smart::Wire::ErrorRules;
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(time sleep ualarm);

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $fail++; warn "FAILED: $msg\n" }

use constant { PID => 4242, KEY => 0x5eed1234 };
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
my $T1 = msg('T', pack('n', 1) . "N\0" . pack('l> n l> C', 23, 4, -1, 0));
sub row { my $v = shift; return msg('D', "\x80" . pack('l>', 4 + length $v) . $v) }
my $CANCELLED = msg('E', "ERROR:  Query was cancelled.\n\0") . msg('Z');
sub ok_tag { msg('C', "$_[0]\0") . msg('Z') }

# Queries the fake knows:
#   ROWS n         n rows, then the tag; rows go out as the client reads them
#   PAUSE k s n    k rows, s seconds of silence, then the rest of n rows
#   STALL k        k rows, then silence; the cancel is obeyed
#   DEAF k         k rows, then silence; every cancel is ignored
#   DROP k         k rows, then the server closes the socket
#   BAD / ODD      a server error that a rule maps (42P01) / that no rule maps
sub fake {
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if ($pid) { close $w; close $ls; return ($port, $pid, $r) }
    close $r;
    my (@report, $main, $mbuf, @out, $off, $gen);
    my $sel = IO::Select->new($ls);
    my $end = time + 60;
    $SIG{TERM} = sub { $end = 0 };    # the parent asks for the report
    my $rd = sub { my ($c, $n) = @_; my $b = '';
        while (length $b < $n) { my $g = sysread($c, $b, $n - length $b, length $b); last unless $g } $b };
    $off = 0;
    my $qlen = sub { my $l = 0; $l += length $_ for @out; $l };
    while (time < $end) {
        # produce rows lazily: at most 64 KB waits in the queue
        if ($gen && !$gen->{silent} && time >= ($gen->{resume} // 0) && $qlen->() < 65536) {
            for (1 .. 200) {
                if ($gen->{sent} >= $gen->{n}) {
                    push @out, ($gen->{drop} ? () : ok_tag("SELECT $gen->{n}"));
                    push @report, 'drop' if $gen->{drop};
                    $gen->{drop} ? ($gen->{close} = 1) : ($gen = undef);
                    last;
                }
                push @out, row($gen->{sent}++);
                if (defined $gen->{stop_at} && $gen->{sent} == $gen->{stop_at}) {
                    $gen->{silent} = 1 if $gen->{stall};
                    $gen->{resume} = time + $gen->{pause} if $gen->{pause};
                    delete $gen->{stop_at};
                    last;
                }
            }
        }
        if ($main && @out) {
            my $sw = IO::Select->new($main);
            while (@out && $sw->can_write(0)) {
                my $n = syswrite($main, $out[0], length($out[0]) - $off, $off);
                last unless $n;
                $off += $n;
                if ($off == length $out[0]) { shift @out; $off = 0 }
            }
        }
        if ($gen && $gen->{close} && !@out) { close $main; $sel->remove($main); $main = undef; $gen = undef }
        for my $c ($sel->can_read(0.01)) {
            if ($c == $ls) {
                my $n = $ls->accept;
                my $head = $rd->($n, 8);
                my ($len, $code) = unpack('l> l>', $head);
                if ($len == 16 && $code == 80877102) {
                    my ($p, $k) = unpack('l> l>', $rd->($n, 8));
                    push @report, sprintf('cancel %.2f', time);
                    if ($gen && !$gen->{deaf}) {
                        # keep a message that is half written, drop the rest
                        @out = $off ? ($out[0]) : ();
                        push @out, $CANCELLED;
                        $gen = undef;
                    }
                    close $n;
                    next;
                }
                my $buf = $head;
                while (1) {
                    $buf .= $rd->($n, 4 - length $buf) if length $buf < 4;
                    my $l = unpack('N', $buf);
                    my $p = substr($buf, 4) . $rd->($n, $l - length $buf); $buf = '';
                    last if unpack('n', $p) == 1000;
                    syswrite($n, 'N');
                }
                syswrite($n, 'R' . pack('N', 0) . msg('K', pack('l> l>', PID, KEY)) . msg('Z'));
                $main = $n; $mbuf = ''; $sel->add($n);
                next;
            }
            my $g = sysread($c, $mbuf, 65536, length $mbuf);
            if (!$g) { push @report, sprintf('eof %.2f', time); $sel->remove($c); $main = undef; $gen = undef; next }
            while ($mbuf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
                my $sql = $2; substr($mbuf, 0, length($1) + length($2) + 1, '');
                push @report, "seen $sql";
                if ($sql =~ /^set /i) { push @out, ok_tag('SET VARIABLE') }
                elsif ($sql =~ /^ROWS (\d+)$/) { push @out, $T1; $gen = { n => $1, sent => 0 } }
                elsif ($sql =~ /^PAUSE (\d+) ([\d.]+) (\d+)$/) {
                    push @out, $T1; $gen = { n => $3, sent => 0, stop_at => $1, pause => $2 } }
                elsif ($sql =~ /^(STALL|DEAF) (\d+)$/) {
                    push @out, $T1; $gen = { n => 1e9, sent => 0, stop_at => $2, stall => 1, deaf => $1 eq 'DEAF' } }
                elsif ($sql =~ /^DROP (\d+)$/) { push @out, $T1; $gen = { n => $1, sent => 0, drop => 1 } }
                elsif ($sql eq 'BAD') { push @out, msg('E', "ERROR:  relation does not exist D.ADMIN.NO_SUCH_TAB_XYZ\n\0") . msg('Z') }
                elsif ($sql eq 'ODD') { push @out, msg('E', "ERROR:  some new server text\n\0") . msg('Z') }
                elsif ($sql eq 'SELECT 42') { push @out, $T1 . row(42) . ok_tag('SELECT 1') }
                else { push @out, ok_tag($sql) }
            }
        }
    }
    print {$w} join("\n", @report), "\n"; close $w; exit 0;
}

sub report { my ($pid, $r) = @_; kill 'TERM', $pid; waitpid($pid, 0); local $/; my $t = <$r> // ''; print STDERR "REPORT: $t" if $ENV{T816_DEBUG}; return [split /\n/, $t] }
sub dbh {
    my ($port, %a) = @_;
    my $h = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
                         { RaiseError => 0, PrintError => 0, %a }) or die $DBI::errstr;
    return $h;
}
my $watchdog = fork // die; if (!$watchdog) { sleep 170; kill 'KILL', getppid(); exit 0 }
{   # 13. #817: the SQLSTATE of a server error is in DBI state; the text stays.
    my ($port, $pid, $r) = fake();
    my $dbh = dbh($port);
    my $sth = $dbh->prepare('BAD');
    check(!defined $sth->execute, 'sqlstate: the execute fails');
    check($sth->state eq '42P01', 'sqlstate: $sth->state is 42P01 (got ' . $sth->state . ')');
    check($DBI::state eq '42P01', 'sqlstate: $DBI::state is 42P01');
    check($sth->errstr eq 'ERROR:  relation does not exist D.ADMIN.NO_SUCH_TAB_XYZ', 'sqlstate: the server text is unchanged');
    $dbh->do('ODD');
    check($dbh->state eq 'S1000', 'sqlstate: no rule matches: the DBI default S1000 (got ' . $dbh->state . ')');
    $dbh->do('BAD');
    check($dbh->state eq '42P01', 'sqlstate: $dbh->state after do() is 42P01');
    $dbh->disconnect;
    report($pid, $r);
}

{   # 15. Review of PR #827: the native API (Smart::Wire::Client) gives
    # the SQLSTATE too. A server error is an error object: ->sqlstate, and
    # the same text as before when used as a string. No rule match: undef.
    # A driver-made text is never mapped by the rules.
    my ($port, $pid, $r) = fake();
    my $c = Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
                                        database => 'D', user => 'u', password => 'p');
    eval { $c->query('BAD') };
    my $e = $@;
    check(ref $e && $e->can('sqlstate') && ($e->sqlstate // '') eq '42P01',
          'native: the error object has sqlstate 42P01');
    check("$e" =~ /^ERROR:  relation does not exist D\.ADMIN\.NO_SUCH_TAB_XYZ/, 'native: the text is unchanged');
    eval { $c->query('ODD') };
    check(ref $@ && !defined $@->sqlstate, 'native: no rule match gives an undef sqlstate');
    $c->disconnect;
    report($pid, $r);
    my $dbh = DBI->connect('dbi:Sponge:', '', '', { PrintError => 0 });
    DBD::SmartWire::db::_set_err($dbh, 'value out of range for the port');
    check($dbh->state eq 'S1000', 'driver text: the rules do not map it (got ' . $dbh->state . ')');
}

{   # 14. #817 drift check: the embedded rules are a byte copy of the Python
    # driver's error-rules.json; the first active row in rule_order wins.
    my $py = "$FindBin::Bin/../../smartwire-python/driver-src/smartwire/error-rules.json";
    open my $fh, '<:raw', $py or die "$py: $!";
    my $want = do { local $/; <$fh> };
    check(Smart::Wire::ErrorRules::rules_json() eq $want,
          'drift: Smart::Wire::ErrorRules is a byte copy of the Python error-rules.json');
    my @o = map { $_->{rule_order} } @{ Smart::Wire::ErrorRules::rules() };
    check(join(',', @o) eq join(',', sort { $a <=> $b } @o), 'rules: in rule_order');
    check(Smart::Wire::ErrorRules::sqlstate_for('ERROR:  Numeric Overflow, value out of range') eq '22003',
          'rules: case is ignored');
    check(!defined Smart::Wire::ErrorRules::sqlstate_for('connection closed by server'), 'rules: a driver text maps to nothing');
}

kill 'KILL', $watchdog; waitpid($watchdog, 0);
print $fail ? "FAILED: $fail check(s)\n" : "all sqlstate_817 checks passed\n";
exit($fail ? 1 : 0);

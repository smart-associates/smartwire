#!/usr/bin/env perl
# Tests for #481: DBI AutoCommit=0 and begin_work must open real transactions.
# transaction-status byte. After an error in a transaction it answers every
# later statement with the tag "*ABORT STATE*" and no error, and it answers
# COMMIT with the tag "COMMIT" while it rolls back. Only the driver can know
# that the transaction failed, so it must refuse each later statement, and
# COMMIT must fail ("rolled back, not committed"), never return success.
#
# Offline: a forked loopback fake appliance plays these NPS rules (measured
# live on NPS 7.2 and NPS 11.2) and reports each SQL text that it received.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI;
use IO::Socket::INET;
use IO::Select;

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }

sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub row1 {    # one column, one text row
    my ($name, $v) = @_;
    return msg('T', pack('n', 1) . "$name\0" . pack('l> n l> C', 25, -1, -1, 0))
         . msg('D', "\x80" . pack('l>', 4 + length $v) . $v) . msg('C', "SELECT 1\0");
}

# The fake appliance. It splits a text on ';' (the tests use no quoted ';'),
# runs each statement by the NPS rules, stops at the first error, and ends
# each text with 'Z'. "arm commit error" makes the next COMMIT fail with an
# error; "fail tx" puts the session in a failed transaction that the client
# did not see (as an NZPLSQL procedure that caught its own error does).
sub fake {
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if ($pid) { close $w; close $ls; return ($port, $pid, $r) }
    close $r;
    local $SIG{ALRM} = sub { exit 1 }; alarm 60;
    my $n = $ls->accept or exit 1;
    my $rd = sub { my $k = shift; my $b = '';
        while (length $b < $k) { my $g = sysread($n, $b, $k - length $b, length $b); return undef unless $g } $b };
    while (1) {    # login: handshake frames until CLIENT_DONE (1000)
        my $h = $rd->(4) // exit 1;
        my $p = $rd->(unpack('N', $h) - 4) // exit 1;
        last if unpack('n', $p) == 1000;
        syswrite($n, 'N');
    }
    syswrite($n, 'R' . pack('N', 0) . msg('K', pack('l> l>', 7, 9)) . msg('Z'));
    my ($in_tx, $failed, $arm, @seen, @stored, @pending) = (0, 0, 0);
    my $buf = '';
    while (1) {
        my $g = sysread($n, $buf, 65536, length $buf);
        last unless $g;
        while ($buf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
            my $sql = $2; substr($buf, 0, length($1) + length($2) + 1, '');
            push @seen, $sql;
            my $out = '';
            (my $bare = $sql) =~ s/--[^\n]*//g;
            if ($bare !~ /\S/) { syswrite($n, msg('I', "\0") . msg('Z')); next }
            for my $st (grep { /\S/ } split /;/, $bare) {
                $st =~ s/^\s+|\s+$//g;
                my $u = uc $st;
                if ($failed && $u ne 'ROLLBACK') {
                    if ($u eq 'COMMIT') { $out .= msg('C', "COMMIT\0"); ($in_tx, $failed, @pending) = (0, 0) }
                    else { $out .= msg('C', "*ABORT STATE*\0") }
                    next;
                }
                if ($u eq 'BEGIN') { $out .= msg('C', "BEGIN\0"); $in_tx = 1 }
                elsif ($u eq 'COMMIT' && $arm) {
                    $arm = 0; $failed = 1 if $in_tx;
                    $out .= msg('E', "ERROR:  commit failed\n\0"); last;
                }
                elsif ($u eq 'COMMIT') { push @stored, @pending; ($in_tx, @pending) = (0); $out .= msg('C', "COMMIT\0") }
                elsif ($u eq 'ROLLBACK') { ($in_tx, $failed, @pending) = (0, 0); $out .= msg('C', "ROLLBACK\0") }
                elsif ($u eq 'ARM COMMIT ERROR') { $arm = 1; $out .= msg('C', "SET VARIABLE\0") }
                elsif ($u eq 'FAIL TX') { ($in_tx, $failed) = (1, 1); $out .= msg('C', "SET VARIABLE\0") }
                elsif ($u =~ /^SET /) { $out .= msg('C', "SET VARIABLE\0") }
                elsif ($u =~ /^INSERT (\w+)$/) {
                    if ($in_tx) { push @pending, $1 } else { push @stored, $1 }
                    $out .= msg('C', "INSERT 0 1\0");
                }
                elsif ($u eq 'COUNT') { $out .= row1('N', scalar @stored) }
                elsif ($st =~ /^select (\w+) as (\w+)$/i) { $out .= row1(uc $2, $1) }
                else {    # an unknown statement: the server error
                    $failed = 1 if $in_tx;
                    $out .= msg('E', "ERROR:  relation does not exist\n\0"); last;
                }
            }
            syswrite($n, $out . msg('Z'));
        }
    }
    print {$w} join("\n", @seen), "\n"; close $w; exit 0;
}
sub report { my ($pid, $r) = @_; waitpid($pid, 0); local $/; my $t = <$r> // ''; return [split /\n/, $t] }
sub conn { Smart::Wire::Client->connect(host => '127.0.0.1', port => $_[0], database => 'D', user => 'u', password => 'p') }
sub after_set { my $s = shift; return [grep { !/^set /i } @$s] }
sub val { my ($c, $sql) = @_; my $r = $c->query($sql); return $r->{rows}[0][0] }
sub dbh { DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$_[0];database=D", 'u', 'p',
                       { RaiseError => 0, PrintError => 0, Warn => 0, %{ $_[1] // {} } }) }

# ---- 1. begin_work then rollback: the insert must not stay ----------------------
{
    my ($port, $pid, $r) = fake();
    my $d = dbh($port);
    check($d->begin_work, 'begin_work must pass: ' . ($d->errstr // ''));
    check(!$d->{AutoCommit}, 'AutoCommit must be off after begin_work');
    $d->do('insert a');
    check($d->rollback, 'rollback must pass: ' . ($d->errstr // ''));
    check($d->{AutoCommit}, 'AutoCommit must be on again after the rollback');
    check($d->selectrow_array('count') eq '0', 'the rolled-back row must not be stored');
    $d->begin_work; $d->do('insert b');
    check($d->commit, 'commit must pass: ' . ($d->errstr // ''));
    check($d->selectrow_array('count') eq '1', 'the committed row must be stored');
    $d->disconnect;
    my $seen = after_set(report($pid, $r));
    check("@$seen" eq 'BEGIN insert a ROLLBACK count BEGIN insert b COMMIT count',
          "begin_work: the driver must send BEGIN and end with ROLLBACK or COMMIT: @$seen");
    print "ok #481 begin_work, rollback and commit act on a real transaction\n";
}

# ---- 2. connect { AutoCommit => 0 }: each unit of work is a transaction --------
{
    my ($port, $pid, $r) = fake();
    my $d = dbh($port, { AutoCommit => 0 });
    check($d && !$d->{AutoCommit}, 'connect with AutoCommit => 0 must give AutoCommit off');
    check($d->commit, 'commit with no work must pass');
    $d->do('insert a');
    check($d->rollback, 'rollback must pass');
    $d->do('insert b');
    check($d->commit, 'commit must pass');
    $d->do('insert c');
    check(!$d->do('select * from nosuch'), 'the failing statement must fail');
    my $rv = $d->do('insert d');
    check(!$rv && ($d->state // '') eq '25P02', 'a statement in the failed transaction must fail with 25P02: ' . ($d->errstr // ''));
    $rv = $d->commit;
    check(!$rv && ($d->state // '') eq '40000', 'COMMIT of the failed transaction must fail with 40000: ' . ($d->errstr // ''));
    check($d->selectrow_array('count') eq '1', 'only the committed row may be stored');
    $d->do("insert x");    # pending work, committed by the switch below
    $d->{AutoCommit} = 1;    # DBI: switching AutoCommit on commits the open work
    check($d->{AutoCommit}, 'AutoCommit must be on');
    $d->do('insert e');
    check($d->selectrow_array('count') eq '3', 'switching AutoCommit on must commit, then autocommit: got ' . ($d->selectrow_array('count') // 'undef'));
    $d->disconnect;
    my $seen = after_set(report($pid, $r));
    check("@$seen[0..5]" eq 'BEGIN insert a ROLLBACK BEGIN insert b COMMIT',
          "AutoCommit=0: the driver must send BEGIN before the first statement: @$seen");
    print "ok #481 AutoCommit => 0 opens a transaction per unit of work; 25P02 and 40000 hold\n";
}

exit($fail ? 1 : 0);

#!/usr/bin/env perl
# Tests for #282: NPS 7.2 and 11.2 answer the COMMIT of a transaction that
# the server aborted with the NOTICE "transaction is aborted, COMMIT
# ignored; now accepting queries" and the tag COMMIT (never ROLLBACK), and
# roll back. The driver must fail that COMMIT with SQLSTATE 40000, for the
# notice of the COMMIT statement only, also later in a multi-statement text,
# also when the notice comes after the tag, and keep the 40000 when a later
# statement fails or the link then drops.
#
# Offline: a forked loopback fake appliance answers each SQL text with the
# next scripted reply and reports each SQL text that it received.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI;
use IO::Socket::INET;

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; print "FAILED: $msg\n" }

sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub tag { msg('C', "$_[0]\0") }
sub Z   { msg('Z') }

# fake(@replies): one reply for each SQL text, in order. A reply is the bytes
# to send, or [bytes, 'CLOSE'] to send the bytes and then close the socket.
# The two session settings of connect() get their answers first.
sub fake {
    my @replies = (tag('SET VARIABLE') . Z(), tag('SET VARIABLE') . Z(), @_);
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                                   Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    pipe(my $r, my $w) or die $!;
    my $pid = fork // die $!;
    if ($pid) { close $w; close $ls; return ($port, $pid, $r) }
    close $r;
    local $SIG{ALRM} = sub { exit 1 }; alarm 30;
    my $n = $ls->accept or exit 1;
    my $rd = sub { my $k = shift; my $b = '';
        while (length $b < $k) { my $g = sysread($n, $b, $k - length $b, length $b); return undef unless $g } $b };
    while (1) {    # login: handshake frames until CLIENT_DONE (1000)
        my $h = $rd->(4) // exit 1;
        my $p = $rd->(unpack('N', $h) - 4) // exit 1;
        last if unpack('n', $p) == 1000;
        syswrite($n, 'N');
    }
    syswrite($n, 'R' . pack('N', 0) . msg('K', pack('l> l>', 7, 9)) . Z());
    my $buf = '';
    while (1) {
        my $g = sysread($n, $buf, 65536, length $buf);
        last unless $g;
        while ($buf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
            my $sql = $2; substr($buf, 0, length($1) + length($2) + 1, '');
            print {$w} "SQL:$sql\n";
            my $rep = shift @replies;
            unless (defined $rep) { print {$w} "UNSCRIPTED\n"; exit 0 }
            if (ref $rep) {
                syswrite($n, $rep->[0]) if length $rep->[0];
                close $n; close $w; exit 0;
            }
            syswrite($n, $rep);
        }
    }
    close $w;
    exit 0;
}
sub seen { my ($pid, $r) = @_; waitpid($pid, 0); local $/; my $t = <$r> // ''; return [ map { s/^SQL://r } grep { /^SQL:/ } split /\n/, $t ] }
sub client { Smart::Wire::Client->connect(host => '127.0.0.1', port => $_[0], database => 'D', user => 'u', password => 'p') }
sub post_login { my $all = shift; return [ @$all[2 .. $#$all] ] }    # drop the two SET texts


my $IGN = "NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n\0";
sub N { msg('N', $_[0] // $IGN) }
sub row1 { msg('T', pack('n', 1) . "A\0" . pack('l> n l> C', 25, -1, -1, 0)) . msg('D', "\x80" . pack('l>', 5) . '1') . tag('SELECT') }

# 1. The real answer (measured live): N "COMMIT ignored", C COMMIT, Z.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), N() . tag('COMMIT') . Z(), row1() . Z());
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query('COMMIT'); 1 };
    check(!$ok && $@ =~ /rolled back, not committed/ && $@ =~ /40000/ && $@ =~ /COMMIT ignored/,
          "the COMMIT ignored notice raises 40000 with the notice: $@");
    check($c->transaction_status eq 'idle', 'the state is idle');
    check(($c->{tx_tag} // '') ne 'COMMIT', 'the last transaction tag does not read COMMIT');
    check(eval { $c->query('select 1'); 1 }, 'the connection works after the 40000');
    $c->disconnect; seen($pid, $r);
}

# 2. Case-insensitive; the notice after the tag; COMMIT WORK.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), N("NOTICE:  Commit IGNORED\n\0") . tag('COMMIT') . Z(),
                                tag('BEGIN') . Z(), tag('COMMIT') . N() . Z());
    my $c = client($port);
    $c->query('BEGIN');
    check(!eval { $c->query('commit work'); 1 } && $@ =~ /40000/, "the notice matches without regard to case: $@");
    $c->query('BEGIN');
    check(!eval { $c->query('COMMIT'); 1 } && $@ =~ /40000/, "a notice after the COMMIT tag raises 40000: $@");
    $c->disconnect; seen($pid, $r);
}

# 3. Live NPS answer to "SELECT 1; COMMIT; SELECT 2" in an aborted
#    transaction: 40000, and the state is idle (the server ended it).
{
    my $ans = N("NOTICE:  current transaction is aborted, queries ignored until end of transaction block\n\0")
            . tag('*ABORT STATE*') . N() . tag('COMMIT') . msg('P', "blank\0") . row1() . Z();
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), $ans, row1() . Z());
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query('SELECT 1; COMMIT; SELECT 2'); 1 };
    check(!$ok && $@ =~ /40000/ && $@ =~ /COMMIT ignored/, "COMMIT later in the text raises 40000: $@");
    check($c->transaction_status eq 'idle', 'the state is idle, not failed: ' . $c->transaction_status);
    check(eval { $c->query('select 1'); 1 }, "the next statement goes: $@");
    $c->disconnect; seen($pid, $r);
}

# 4. Scope: a notice of another statement is not the COMMIT's notice.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), N() . row1() . tag('COMMIT') . Z(),
                                tag('BEGIN') . Z(), tag('COMMIT') . N() . row1() . Z());
    my $c = client($port);
    $c->query('BEGIN');
    check(eval { $c->query('CALL P(); COMMIT'); 1 }, "a notice of a CALL before the COMMIT gives no 40000: $@");
    $c->query('BEGIN');
    check(eval { $c->query('COMMIT; SELECT P()'); 1 }, "a notice that a later SELECT can send gives no 40000: $@");
    $c->disconnect; seen($pid, $r);
}

# 5. The 40000 is kept when a later statement fails or the link drops.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), N() . tag('COMMIT') . msg('E', "ERROR:  boom\n\0") . Z(),
                                tag('BEGIN') . Z(), [N() . tag('COMMIT'), 'CLOSE']);
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query('COMMIT; SELECT 1/0'); 1 };
    check(!$ok && $@ =~ /40000/ && $@ =~ /boom/, "a later error keeps the 40000: $@");
    $c->query('BEGIN');
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    $ok = eval { $c->query('COMMIT'); 1 };
    check(!$ok && $@ =~ /40000/, "a lost link after the notice keeps the 40000: $@");
    check(!grep({ /COMMIT committed/ } @w), "no committed warning: @w");
    check($c->closed_in_transaction, 'closed_in_transaction reads rolled back, not committed');
    seen($pid, $r);
}

# 6. DBI commit: state 40000.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), N() . tag('COMMIT') . Z());
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
                           { RaiseError => 0, PrintError => 0 });
    $dbh->do('BEGIN');
    check(!$dbh->commit && ($dbh->state // '') eq '40000', 'DBI commit with the notice: state '
          . ($dbh->state // '') . ': ' . ($dbh->errstr // ''));
    $dbh->disconnect; seen($pid, $r);
}

print $fail ? "FAILED $fail\n" : "ok: commit_ignored_282_test\n";
exit($fail ? 1 : 0);

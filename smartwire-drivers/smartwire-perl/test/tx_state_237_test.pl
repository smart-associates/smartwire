#!/usr/bin/env perl
# Tests for #237 (the #153 class): NPS sends ReadyForQuery with no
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

# ---- 1. statements after an error in a transaction, and COMMIT ----------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('BEGIN');
    $c->query('insert a');
    eval { $c->query('select * from nosuch') };
    check($@ =~ /relation does not exist/, "the failing statement must raise: $@");
    check($c->transaction_status eq 'failed', 'status after the error must be failed, got ' . $c->transaction_status);
    my $n = eval { $c->do('insert b') };
    check(!defined $n && $@ =~ /25P02/, "INSERT in a failed transaction must raise 25P02, got: " . ($n // 'undef') . " $@");
    my $res = eval { $c->query('select 99 as a') };
    check(!$res && $@ =~ /aborted.*25P02/, "SELECT in a failed transaction must raise 25P02: $@");
    my $ok = eval { $c->query('COMMIT'); 1 };
    check(!$ok && $@ =~ /rolled back, not committed.*40000/, "COMMIT of a failed transaction must raise 40000: $@");
    check($c->transaction_status eq 'idle', 'the failed COMMIT must end the transaction');
    check(val($c, 'count') eq '0', 'no row may be stored');
    check(val($c, 'select 5 as a') eq '5', 'the session must work after the failed COMMIT');
    $c->disconnect;
    my $seen = after_set(report($pid, $r));
    check("@$seen" eq 'BEGIN insert a select * from nosuch ROLLBACK count select 5 as a',
          "the refused statements must not be sent, and COMMIT must go as ROLLBACK: @$seen");
    print "ok #237 statements after an error in a transaction raise 25P02; COMMIT raises 40000\n";
}
{   # ROLLBACK passes in a failed transaction; a good transaction commits.
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('begin');
    eval { $c->query('select * from nosuch') };
    my $ok = eval { $c->query('  -- end it' . "\n" . 'ROLLBACK'); 1 };
    check($ok, "ROLLBACK must pass in a failed transaction: $@");
    check($c->transaction_status eq 'idle', 'ROLLBACK must end the transaction');
    $c->query('begin'); $c->query('insert c');
    check($c->transaction_status eq 'active', 'status in an open transaction must be active');
    $ok = eval { $c->query('commit'); 1 };
    check($ok, "a good COMMIT must pass: $@");
    check(val($c, 'count') eq '1', 'the committed row must be stored');
    $c->disconnect; report($pid, $r);
    print "ok #237 ROLLBACK passes in a failed transaction; a good COMMIT commits\n";
}
{   # "*ABORT STATE*" from the server never reads as success.
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('fail tx');
    my $n = eval { $c->do('insert d') };
    check(!defined $n && $@ =~ /ignored the statement.*25P02/, "an *ABORT STATE* answer must raise: " . ($n // 'undef') . " $@");
    check($c->transaction_status eq 'failed', 'the *ABORT STATE* tag must mark the transaction failed');
    eval { $c->query('commit') };
    check($@ =~ /40000/, "COMMIT after *ABORT STATE* must raise 40000: $@");
    $c->disconnect; report($pid, $r);
    print "ok #237 an *ABORT STATE* answer raises and marks the transaction failed\n";
}
{   # The server answers COMMIT with an error: the driver sends ROLLBACK.
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('begin'); $c->query('insert e'); $c->query('arm commit error');
    eval { $c->query('commit') };
    check($@ =~ /commit failed.*rolled back/, "a COMMIT error must say that the transaction is rolled back: $@");
    check($c->transaction_status eq 'idle', 'the failed COMMIT must end the transaction');
    check(val($c, 'count') eq '0', 'no row may be stored after a failed COMMIT');
    $c->disconnect;
    my $seen = after_set(report($pid, $r));
    check($seen->[4] eq 'ROLLBACK', "the driver must send ROLLBACK after the COMMIT error: @$seen");
    print "ok #237 a COMMIT that the server refuses is followed by ROLLBACK\n";
}
{   # A failed statement outside a transaction leaves no failed state.
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    eval { $c->query('select * from nosuch') };
    check(val($c, 'select 6 as a') eq '6', 'autocommit: the next statement must run');
    check($c->transaction_status eq 'idle', 'autocommit: status must be idle');
    $c->disconnect; report($pid, $r);
    print "ok #237 an error outside a transaction does not block the session\n";
}

# ---- 1b. the DBI layer: $dbh->commit and $dbh->rollback -----------------------
{
    my ($port, $pid, $r) = fake();
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
                           { RaiseError => 0, PrintError => 0 });
    check($dbh->commit, 'DBI commit with no open transaction must return true');
    $dbh->do('begin');
    $dbh->do('insert f');
    check(!$dbh->do('select * from nosuch'), 'the failing statement must fail');
    my $rv = $dbh->do('insert g');
    check(!$rv && ($dbh->errstr // '') =~ /25P02/, 'DBI do in a failed transaction must fail with 25P02: ' . ($dbh->errstr // ''));
    $rv = $dbh->commit;
    check(!$rv && ($dbh->errstr // '') =~ /rolled back, not committed/,
          'DBI commit of a failed transaction must fail: ' . ($rv // 'undef') . ' ' . ($dbh->errstr // ''));
    check($dbh->selectrow_array('count') eq '0', 'DBI: no row may be stored');
    $dbh->do('begin'); $dbh->do('insert h');
    check($dbh->commit, 'DBI commit of a good transaction must pass: ' . ($dbh->errstr // ''));
    $dbh->do('begin'); $dbh->do('insert i');
    check($dbh->rollback, 'DBI rollback must pass');
    check($dbh->selectrow_array('count') eq '1', 'DBI: only the committed row may be stored');
    $dbh->disconnect;
    my $seen = after_set(report($pid, $r));
    check("@$seen[0..5]" eq 'begin insert f select * from nosuch ROLLBACK count begin',
          "DBI: the refused INSERT must not be sent, and commit must go as ROLLBACK: @$seen");
    check((grep { $_ eq 'COMMIT' } @$seen) == 1 && (grep { $_ eq 'ROLLBACK' } @$seen) == 2,
          "DBI: one COMMIT and two ROLLBACK statements expected: @$seen");
    print "ok #237 DBI commit fails for a failed transaction and commits a good one\n";
}

# ---- 1c. a connection that closes inside a transaction, and ping -----------------
{
    my ($port, $pid, $r) = fake();
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
                           { RaiseError => 0, PrintError => 0 });
    $dbh->do('begin');
    check(!$dbh->do('select * from nosuch'), 'the failing statement must fail');
    # ping in a failed transaction: the session is alive, and nothing is sent
    # (SELECT 1 would be refused with 25P02 and ping would read as dead).
    check($dbh->ping, 'ping in a failed transaction must return true');
    $dbh->do('rollback');
    $dbh->do('begin');
    $dbh->do('insert j');
    my $client = $dbh->{sw_client};
    $client->_close_quietly;    # the connection breaks inside the transaction
    check($client->closed_in_transaction, 'the client must record that a transaction was open at the close');
    my $rv = $dbh->commit;
    check(!$rv && ($dbh->errstr // '') =~ /connection is closed.*rolled back, not committed/,
          'DBI commit after a close inside a transaction must fail and say rolled back: '
          . ($rv // 'undef') . ' ' . ($dbh->errstr // ''));
    $rv = $dbh->rollback;
    check(!$rv && ($dbh->errstr // '') =~ /connection is closed/, 'DBI rollback on a closed connection must fail');
    my $seen = after_set(report($pid, $r));
    check(!(grep { /^SELECT 1$/i } @$seen), "ping in a failed transaction must send nothing: @$seen");
    print "ok #237 commit after a close inside a transaction fails; ping sends nothing in a failed transaction\n";
}
{   # disconnect inside a transaction is recorded too
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('begin');
    $c->disconnect;
    check($c->closed_in_transaction, 'disconnect inside a transaction must be recorded');
    report($pid, $r);
    my ($port2, $pid2, $r2) = fake();
    my $c2 = conn($port2);
    $c2->disconnect;
    check(!$c2->closed_in_transaction, 'disconnect with no open transaction must not be recorded as one');
    report($pid2, $r2);
    print "ok #237 the client records a close inside a transaction\n";
}

# ---- 2. empty SQL text ----------------------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    for my $empty ('', "  \n\t ") {
        my $ok = eval { $c->query($empty); 1 };
        check(!$ok && $@ =~ /empty SQL statement: nothing was sent/, "empty SQL must raise: $@");
        check($c->{s}, 'empty SQL must not close the connection');
    }
    check(val($c, 'select 1 as a') eq '1', 'the statement after an empty one must return its own result');
    check(val($c, 'select 2 as a') eq '2', 'the second statement must return its own result');
    # A comment-only text reaches the server, which answers EmptyQueryResponse
    # ('I' + length + NUL, then 'Z'). The driver must read all of it.
    my $res = eval { $c->query('-- only a comment') };
    check(!$@ && !defined $res, "a comment-only text must give no result and no error: $@");
    check(val($c, 'select 3 as a') eq '3', "after 'I' the next statement must return its own result");
    check(val($c, 'select 4 as a') eq '4', "after 'I' the stream must stay in step");
    $c->disconnect;
    my $seen = after_set(report($pid, $r));
    check("@$seen" eq 'select 1 as a select 2 as a -- only a comment select 3 as a select 4 as a',
          "nothing may be sent for an empty text: @$seen");
    print "ok #237 empty SQL is refused before the send; 'I' keeps the stream in step\n";
}
{
    my ($port, $pid, $r) = fake();
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
                           { RaiseError => 0, PrintError => 0 });
    check(!$dbh->do(''), 'DBI do of an empty text must fail');
    check(($dbh->errstr // '') =~ /empty SQL/, 'DBI: the error must name the empty SQL: ' . ($dbh->errstr // ''));
    check($dbh->selectrow_array('select 7 as a') eq '7', 'DBI: the next statement must work');
    $dbh->disconnect; report($pid, $r);
    print "ok #237 DBI do of an empty text fails and the session stays usable\n";
}

# ---- 3. multi-statement text ----------------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    my $all = eval { $c->query_multi('select 1 as a; select 2 as b') };
    check(!$@ && ref $all eq 'ARRAY' && @$all == 2, "query_multi must return 2 results: $@");
    if ($all && @$all == 2) {
        check($all->[0]{columns}[0]{name} eq 'A' && $all->[0]{rows}[0][0] eq '1', 'result 1 must be A = 1');
        check($all->[1]{columns}[0]{name} eq 'B' && $all->[1]{rows}[0][0] eq '2', 'result 2 must be B = 2');
        check($all->[0]{tag} eq 'SELECT 1', "result 1 must carry its tag: $all->[0]{tag}");
    }
    $all = eval { $c->query_multi('insert x; select 3 as c') };
    check($all && @$all == 2 && $all->[0]{update_count} == 1 && !$all->[0]{columns}
          && $all->[1]{rows}[0][0] eq '3', "query_multi: the INSERT count and the SELECT, in order: $@");
    # query() keeps its documented rule: the last result that has columns.
    my $one = $c->query('select 1 as a; select 2 as b');
    check($one->{columns}[0]{name} eq 'B', 'query() of a multi-statement text gives the last row result');
    # An error in the middle raises, and names the statement.
    my $ok = eval { $c->query_multi('select 1 as a; select * from nosuch; select 3 as c'); 1 };
    check(!$ok && $@ =~ /statement 2 of the text failed.*relation does not exist/s,
          "an error in the middle must raise and name statement 2: $@");
    check(val($c, 'select 8 as a') eq '8', 'the session must work after the failed multi-statement text');
    eval { $c->query_multi('begin; insert y; select * from nosuch') };
    check($c->transaction_status eq 'failed', 'BEGIN; ...; error in one text must leave a failed transaction');
    eval { $c->query('commit') };
    check($@ =~ /40000/, "COMMIT after a failed multi-statement transaction must raise 40000: $@");
    eval { $c->query_multi('') };
    check($@ =~ /empty SQL/, "query_multi must refuse empty SQL: $@");
    $c->disconnect; report($pid, $r);
    print "ok #237 query_multi returns every result in order; an error in the middle raises\n";
}

exit($fail ? 1 : 0);

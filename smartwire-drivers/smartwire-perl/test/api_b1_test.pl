#!/usr/bin/env perl
# Offline test of the section 6 small API items (CATALOG-AND-LOAD.md, batch B1):
#
#  - $client->transaction(sub { ... }) and $dbh->func(sub { ... }, 'sw_transaction'):
#    commit at the end, rollback and the same error on an exception, a failed
#    statement that the code caught is "rolled back, not committed" (40000),
#    no nested block, no block over an open transaction, no COMMIT or ROLLBACK
#    inside, a failed ROLLBACK after an error is a warning;
#  - Smart::Wire::Client->connect(on_connect => sub { ... }): runs after the
#    login, a die closes the connection and goes to the caller, an open
#    transaction left behind is an error, a value that is not code is refused
#    before any I/O;
#  - the command tag: $client->status_message, $dbh->{sw_statusmessage},
#    $sth->{sw_statusmessage};
#  - $sth->{sw_rownumber}.
#
# Offline: a forked loopback fake appliance plays the NPS transaction rules
# (measured live on NPS 7.2 and 11.2) and reports each SQL text it received.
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
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $fail++; warn "FAILED: $msg\n" }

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
    my ($in_tx, $failed, $arm, $arm_rb, @seen, @stored, @pending) = (0, 0, 0, 0);
    my $buf = '';
    while (1) {
        my $g = sysread($n, $buf, 65536, length $buf);
        last unless $g;
        while ($buf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
            my $sql = $2; substr($buf, 0, length($1) + length($2) + 1, '');
            push @seen, $sql;
            my $out = '';
            (my $bare = $sql) =~ s/--[^\n]*//g; $bare =~ s{/\*.*?\*/}{}gs;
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
                elsif ($u eq 'ROLLBACK' && $arm_rb) {
                    $arm_rb = 0; $failed = 1 if $in_tx;
                    $out .= msg('E', "ERROR:  rollback failed\n\0"); last;
                }
                elsif ($u eq 'ROLLBACK') { ($in_tx, $failed, @pending) = (0, 0); $out .= msg('C', "ROLLBACK\0") }
                elsif ($u eq 'ARM ROLLBACK ERROR') { $arm_rb = 1; $out .= msg('C', "SET VARIABLE\0") }
                elsif ($u =~ /^ROWS (\d+)$/) {
                    my $k = $1;
                    $out .= msg('T', pack('n', 1) . "N\0" . pack('l> n l> C', 25, -1, -1, 0));
                    $out .= msg('D', "\x80" . pack('l>', 5) . $_) for 1 .. $k;
                    $out .= msg('C', "SELECT $k\0");
                }
                elsif ($u eq 'ARM COMMIT ERROR') { $arm = 1; $out .= msg('C', "SET VARIABLE\0") }
                elsif ($u eq 'FAIL TX') { ($in_tx, $failed) = (1, 1); $out .= msg('C', "SET VARIABLE\0") }
                elsif ($u =~ /^SET /) { $out .= msg('C', "SET VARIABLE\0") }
                elsif ($u =~ /^INSERT (\w+)$/) {
                    if ($in_tx) { push @pending, $1 } else { push @stored, $1 }
                    $out .= msg('C', "INSERT 0 1\0");
                }
                elsif ($u eq 'COUNT') { $out .= row1('N', scalar @stored) }
                elsif ($st =~ /^select (\w+) as (\w+)$/i) { $out .= row1(uc $2, $1) }
                elsif ($st =~ /^select '([^']*)' as (\w+)$/i) { $out .= row1(uc $2, $1) }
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
sub conn {
    my ($port, %o) = @_;
    local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /typmod probe failed/ };
    return Smart::Wire::Client->connect(host => '127.0.0.1', port => $port, database => 'D', user => 'u', password => 'p', %o);
}
sub after_set { my $s = shift; return [grep { !/^set /i } @$s] }
sub dbh { my ($port, $attr) = @_;
    local $SIG{__WARN__} = sub { warn @_ unless $_[0] =~ /typmod probe failed/ };
    DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
                 { RaiseError => 0, PrintError => 0, Warn => 0, %{ $attr // {} } }) }
sub val { my ($c, $sql) = @_; return $c->query($sql)->{rows}[0][0] }
sub die_text { my $e = shift; $e =~ s/ at \S+ line \d+\.?\n?\z//; return $e }

# ---- 1. transaction(): commit ----------------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    my @got = $c->transaction(sub { my ($x) = @_; $x->query('insert a'); $x->query('insert b'); return (1, 2) });
    check("@got" eq '1 2', 'transaction: returns what the code returns (a list)');
    my $s = $c->transaction(sub { 'scalar' });
    check($s eq 'scalar', 'transaction: returns a scalar in scalar context');
    check(val($c, 'count') eq '2', 'transaction: the rows of a block that ended normally are committed');
    check($c->transaction_status eq 'idle', 'transaction: the session is idle after the block');
    $c->disconnect;
    my $seen = after_set(report($pid, $r));
    check("@$seen" eq 'BEGIN insert a insert b COMMIT BEGIN COMMIT count', "transaction: the driver sends BEGIN, the statements, COMMIT: @$seen");
}

# ---- 2. an exception rolls back and goes on -------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    my $ok = eval { $c->transaction(sub { $_[0]->query('insert a'); die "my own error\n" }); 1 };
    check(!$ok && $@ eq "my own error\n", 'transaction: the error of the code goes on, unchanged: ' . ($@ // ''));
    check(val($c, 'count') eq '0', 'transaction: the row of a block with an error is rolled back');
    check($c->transaction_status eq 'idle', 'transaction: idle after the rollback');
    # A server error in the block, not caught: rolled back, the server error goes on.
    $ok = eval { $c->transaction(sub { $_[0]->query('insert a'); $_[0]->query('select * from nosuch') }); 1 };
    check(!$ok && $@ =~ /relation does not exist/, 'transaction: a server error that the code does not catch goes on: ' . die_text($@));
    check(val($c, 'count') eq '0' && $c->transaction_status eq 'idle', 'transaction: ... the block is rolled back');
    # An error object (a reference) goes on as it is.
    $ok = eval { $c->transaction(sub { die { code => 7 } }); 1 };
    check(!$ok && ref $@ eq 'HASH' && $@->{code} == 7, 'transaction: an error that is a reference goes on as it is');
    $c->disconnect;
    my $seen = after_set(report($pid, $r));
    check("@$seen" eq 'BEGIN insert a ROLLBACK count BEGIN insert a select * from nosuch ROLLBACK count BEGIN ROLLBACK',
          "transaction: ROLLBACK follows each error: @$seen");
}

# ---- 3. a failed statement that the code caught -----------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    my $ok = eval {
        $c->transaction(sub { my ($x) = @_; $x->query('insert a'); eval { $x->query('select * from nosuch') }; 1 });
        1;
    };
    check(!$ok && $@ =~ /rolled back, not committed/ && $@ =~ /SQLSTATE 40000/, 'transaction: a caught failure makes the end of the block fail, 40000: ' . die_text($@ // ''));
    check(val($c, 'count') eq '0', 'transaction: ... and the row is not stored');
    check($c->transaction_status eq 'idle', 'transaction: ... and the session is idle');
    $c->disconnect;
    report($pid, $r);
}

# ---- 4. nested, and over an open transaction --------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    my $inner;
    $c->transaction(sub {
        $_[0]->query('insert a');
        $inner = eval { $_[0]->transaction(sub { $_[0]->query('insert b') }); 1 } ? 'ran' : "$@";
    });
    check($inner =~ /nested transaction\(\)/, 'transaction: a nested block croaks: ' . die_text($inner));
    check(val($c, 'count') eq '1', 'transaction: ... the outer block commits its own work');
    $c->query('BEGIN');
    my $ran = 0;
    my $ok = eval { $c->transaction(sub { $ran++ }); 1 };
    check(!$ok && $@ =~ /a transaction is already open/ && !$ran, 'transaction: a block over an open transaction croaks and does not run: ' . die_text($@ // ''));
    $c->query('ROLLBACK');
    $c->query('BEGIN'); $c->query('select * from nosuch') if 0;
    $c->query('ROLLBACK');
    # A failed transaction counts as open too.
    $c->query('BEGIN'); eval { $c->query('select * from nosuch') };
    check($c->transaction_status eq 'failed', 'setup: a failed transaction');
    $ran = 0;
    $ok = eval { $c->transaction(sub { $ran++ }); 1 };
    check(!$ok && $@ =~ /already open/ && !$ran, 'transaction: a block over a failed transaction croaks: ' . die_text($@ // ''));
    $c->query('ROLLBACK');
    $ok = eval { $c->transaction('nocode'); 1 };
    check(!$ok && $@ =~ /needs a code reference/, 'transaction: a value that is not code croaks');
    $c->disconnect;
    my $seen = after_set(report($pid, $r));
    check("@$seen" eq 'BEGIN insert a COMMIT count BEGIN ROLLBACK BEGIN ROLLBACK BEGIN select * from nosuch ROLLBACK',
          "transaction: the refused blocks sent nothing: @$seen");
    my ($port2, $pid2, $r2) = fake();
    my $d = conn($port2);
    $d->disconnect;
    $ok = eval { $d->transaction(sub { 1 }); 1 };
    check(!$ok && $@ =~ /connection is closed/, 'transaction: a closed connection croaks');
    report($pid2, $r2);
}

# ---- 5. COMMIT and ROLLBACK inside the block -----------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    for my $sql ('commit', 'COMMIT', 'rollback', 'end', 'abort', 'insert a; commit', '/* x */ commit', "select 1 as a; /* /* */ ; */ rollback") {
        my $err;
        eval { $c->transaction(sub { eval { $_[0]->query($sql) }; $err = $@; die "stop\n" }); 1 };
        check($err && $err =~ /COMMIT or ROLLBACK in the SQL text inside transaction\(\)/, "transaction: '$sql' inside the block croaks");
    }
    check(val($c, 'count') eq '0', 'transaction: no refused statement ran');
    # A word in a comment or a literal is not a statement.
    my $ok = eval { $c->transaction(sub { $_[0]->query("insert a /* commit */"); $_[0]->query("select 'rollback' as a"); 1 }); 1 };
    check($ok, 'transaction: COMMIT in a comment and ROLLBACK in a literal are not statements: ' . ($@ // ''));
    # After the block the statements are allowed again.
    $c->query('BEGIN'); $c->query('COMMIT');
    check($c->transaction_status eq 'idle', 'transaction: after the block COMMIT works again');
    $c->disconnect;
    my $seen = after_set(report($pid, $r));
    my @sent = grep { !/^(?:BEGIN|ROLLBACK|COMMIT)$/ } @$seen;
    check(!grep({ /^(?:insert a; commit|\/\* x \*\/ commit|commit|end|abort|rollback)$/i } @sent), "transaction: the refused texts never reached the server: @sent");
}

# ---- 6. a failed ROLLBACK after an error is a warning -----------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('arm rollback error');
    my @warn;
    my $ok = do {
        local $SIG{__WARN__} = sub { push @warn, @_ };
        eval { $c->transaction(sub { $_[0]->query('insert a'); die "block error\n" }); 1 };
    };
    check(!$ok && $@ eq "block error\n", 'transaction: the error of the block goes on when the ROLLBACK fails: ' . ($@ // ''));
    check(@warn == 1 && $warn[0] =~ /WARNING - transaction\(\): the ROLLBACK after an error failed: .*rollback failed/, 'transaction: the failed ROLLBACK is a warning: ' . join('', @warn));
    $c->query('ROLLBACK');
    $c->disconnect;
    report($pid, $r);
}

# ---- 7. on_connect --------------------------------------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my @got;
    my $c = conn($port, on_connect => sub { my ($x) = @_; push @got, ref $x; $x->query("select 5 as v"); $x->query('SET search_path TO a') });
    check("@got" eq 'Smart::Wire::Client', 'on_connect: the callback gets the connected client');
    check(val($c, 'select 6 as w') eq '6', 'on_connect: connect returns a usable connection');
    $c->disconnect;
    my $seen = report($pid, $r);
    my ($i) = grep { $seen->[$_] eq 'select 5 as v' } 0 .. $#$seen;
    check(defined $i && $i > 0 && $seen->[$i - 1] =~ /^set DateStyle/i && $seen->[$i + 1] eq 'SET search_path TO a',
          'on_connect: it runs after the session setup of the driver, before connect returns: ' . join(' | ', @$seen));
}
{
    my ($port, $pid, $r) = fake();
    my $kept;    # the callback keeps the client, so that only the driver can close it
    my $c = eval { conn($port, on_connect => sub { $kept = $_[0]; $_[0]->query('insert a'); die "callback failed\n" }) };
    check(!$c && $@ eq "callback failed\n", 'on_connect: a die goes to the caller, no connection is returned: ' . ($@ // ''));
    check($kept && !$kept->{s}, 'on_connect: the driver closed the connection after the die');
    close $kept->{s} if $kept && $kept->{s};    # a failed check must not hang the test
    my $seen = report($pid, $r);    # the fake ends when the socket closes
    check(grep({ $_ eq 'insert a' } @$seen) == 1, 'on_connect: the server saw the end of the session');
}
{
    my ($port, $pid, $r) = fake();
    my $kept;
    my $c = eval { conn($port, on_connect => sub { $kept = $_[0]; $_[0]->query('BEGIN') }) };
    check(!$c && $@ =~ /on_connect left a transaction open/, 'on_connect: a transaction left open is an error: ' . ($@ // ''));
    check($kept && !$kept->{s}, 'on_connect: ... and the connection is closed');
    close $kept->{s} if $kept && $kept->{s};
    report($pid, $r);
    ($port, $pid, $r) = fake();
    $c = eval { conn($port, on_connect => sub { $_[0]->query('BEGIN'); eval { $_[0]->query('select * from nosuch') } }) };
    check(!$c && $@ =~ /on_connect left a transaction open/, 'on_connect: a failed transaction left behind is an error too');
    report($pid, $r);
}
{
    # Checked before any I/O: no server listens on port 9, and the error is about on_connect.
    my $c = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => 9, database => 'D', user => 'u', password => 'p', on_connect => 'not code') };
    check(!$c && $@ =~ /on_connect must be a code reference; nothing was sent/, 'on_connect: a value that is not code is refused before any I/O: ' . die_text($@ // ''));
    # With no callback, connect works as before (fake).
    my ($port, $pid, $r) = fake();
    my $d = conn($port);
    check($d, 'on_connect: no callback, no change');
    $d->disconnect; report($pid, $r);
}
{
    # The DBI standard form: the connected callback of DBI.
    my ($port, $pid, $r) = fake();
    my $n = 0;
    my $d = dbh($port, { Callbacks => { connected => sub { $n++; $_[0]->do('SET search_path TO b'); return } } });
    check($d && $n == 1, 'DBI: the standard connected callback runs after the connect (this is why DBD has no on_connect)');
    $d->disconnect;
    my $seen = report($pid, $r);
    check(grep({ $_ eq 'SET search_path TO b' } @$seen) == 1, 'DBI: ... and its statements reach the server');
}

# ---- 8. the command tag ----------------------------------------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $c = conn($port);
    $c->query('insert a');
    check($c->status_message eq 'INSERT 0 1', 'status_message: INSERT gives the tag INSERT 0 1: ' . $c->status_message);
    $c->query('rows 3');
    check($c->status_message eq 'SELECT 3', 'status_message: a SELECT gives its tag: ' . $c->status_message);
    $c->query('insert b; rows 2');
    check($c->status_message eq 'SELECT 2', 'status_message: a text of two statements gives the tag of the last: ' . $c->status_message);
    eval { $c->query('select * from nosuch') };
    check(!defined $c->status_message, 'status_message: when the first statement fails there is no tag (never the tag of an earlier query)');
    eval { $c->query('insert c; select * from nosuch') };
    check($c->status_message eq 'INSERT 0 1', 'status_message: when a later statement fails it keeps the tag of the last that completed: ' . ($c->status_message // 'undef'));
    $c->disconnect;
    report($pid, $r);
}
{
    my ($port, $pid, $r) = fake();
    my $d = dbh($port);
    $d->do('insert a');
    check($d->{sw_statusmessage} eq 'INSERT 0 1', 'DBI: $dbh->{sw_statusmessage} after do: ' . ($d->{sw_statusmessage} // 'undef'));
    my $sth = $d->prepare('insert b');
    check(!defined $sth->{sw_statusmessage}, 'DBI: $sth->{sw_statusmessage} is undef before the execute');
    $sth->execute;
    check($sth->{sw_statusmessage} eq 'INSERT 0 1', 'DBI: $sth->{sw_statusmessage} after execute: ' . ($sth->{sw_statusmessage} // 'undef'));
    # A streamed result gives its tag when the last row is read.
    my $q = $d->prepare('rows 3');
    $q->execute;
    check(!defined $q->{sw_statusmessage}, 'DBI: a streamed result has no tag until the last row is read');
    1 while $q->fetchrow_arrayref;
    check(($q->{sw_statusmessage} // '') eq 'SELECT 3', 'DBI: ... then it has the tag: ' . ($q->{sw_statusmessage} // 'undef'));
    # The tag of this handle stays when another handle runs.
    $d->do('insert z');
    check($q->{sw_statusmessage} eq 'SELECT 3' && $sth->{sw_statusmessage} eq 'INSERT 0 1', 'DBI: each handle keeps its own tag');
    # A text of several statements (not streamed): the tag of the last.
    my $m = $d->prepare('rows 1; insert y');
    $m->execute;
    check($m->{sw_statusmessage} eq 'INSERT 0 1', 'DBI: a text of two statements gives the tag of the last');
    $d->disconnect; report($pid, $r);
}

# ---- 9. rownumber ------------------------------------------------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $d = dbh($port);
    my $sth = $d->prepare('rows 3');
    check(!defined $sth->{sw_rownumber}, 'rownumber: undef before the execute');
    $sth->execute;
    check($sth->{sw_rownumber} == 0, 'rownumber: 0 after execute of a streamed result');
    $sth->fetchrow_arrayref;
    check($sth->{sw_rownumber} == 1, 'rownumber: 1 after one row');
    $sth->fetchrow_arrayref; $sth->fetchrow_arrayref;
    check($sth->{sw_rownumber} == 3, 'rownumber: 3 after three rows');
    $sth->fetchrow_arrayref;    # the end
    check($sth->{sw_rownumber} == 3, 'rownumber: stays 3 at the end');
    my $m = $d->prepare('rows 2; rows 2');    # not streamed: a text of two statements
    $m->execute;
    check($m->{sw_rownumber} == 0, 'rownumber: 0 after execute of a buffered result');
    $m->fetchrow_arrayref;
    check($m->{sw_rownumber} == 1, 'rownumber: 1 after one row of a buffered result');
    my $i = $d->prepare('insert a');
    $i->execute;
    check(!defined $i->{sw_rownumber}, 'rownumber: undef for a statement with no result set');
    $d->disconnect; report($pid, $r);
}

# ---- 10. $dbh->func(sub, 'sw_transaction') -----------------------------------------------------------------
{
    my ($port, $pid, $r) = fake();
    my $d = dbh($port);
    my @res = $d->func(sub { my ($h) = @_; $h->do('insert a'); $h->do('insert b'); return ('x', 'y') }, 'sw_transaction');
    check("@res" eq 'x y', 'sw_transaction: returns what the code returns: ' . "@res");
    check($d->{AutoCommit}, 'sw_transaction: AutoCommit has its old value (on) after the block');
    check($d->selectrow_array('count') eq '2', 'sw_transaction: the work of the block is committed');
    my $ok = eval { $d->func(sub { $_[0]->do('insert c'); die "boom\n" }, 'sw_transaction'); 1 };
    check(!$ok && $@ eq "boom\n", 'sw_transaction: the error of the code goes on: ' . ($@ // ''));
    check($d->selectrow_array('count') eq '2' && $d->{AutoCommit}, 'sw_transaction: ... the row is rolled back and AutoCommit is on');
    # A caught failure: the end of the block fails with 40000.
    my $rv = $d->func(sub { my ($h) = @_; $h->do('insert d'); $h->do('select * from nosuch'); 1 }, 'sw_transaction');
    check(!defined $rv && ($d->state // '') eq '40000' && $d->errstr =~ /rolled back, not committed/, 'sw_transaction: a failed statement makes the end fail with 40000 (returns undef): ' . ($d->errstr // ''));
    check($d->selectrow_array('count') eq '2', 'sw_transaction: ... nothing of it is stored');
    {   # With RaiseError the same failure dies.
        local $d->{RaiseError} = 1;
        my $ok2 = eval { $d->func(sub { $_[0]->do('select * from nosuch') ; 1 }, 'sw_transaction'); 1 };
        $d->{RaiseError} = 0;
        check(!$ok2 && $@ =~ /rolled back, not committed/, 'sw_transaction: with RaiseError the failure dies');
    }
    # Nested block.
    my ($inner_rv, $inner_err);
    $d->func(sub { $inner_rv = $_[0]->func(sub { 1 }, 'sw_transaction'); $inner_err = $_[0]->errstr; 1 }, 'sw_transaction');
    check(!defined $inner_rv && $inner_err =~ /nested sw_transaction\(\)/, 'sw_transaction: a nested block is a DBI error: ' . ($inner_err // ''));
    # Open transaction.
    $d->begin_work;
    my $ran = 0;
    $rv = $d->func(sub { $ran++ }, 'sw_transaction');
    check(defined $rv && $ran == 1, 'sw_transaction: a block with AutoCommit off and no statement yet runs');
    $d->do('insert e');
    $rv = $d->func(sub { $ran++ }, 'sw_transaction');
    check(!defined $rv && $ran == 1 && $d->errstr =~ /a transaction is already open/, 'sw_transaction: a block over an open transaction is refused: ' . ($d->errstr // ''));
    $d->rollback;
    # Inside the block: commit, rollback, AutoCommit, COMMIT text.
    my %err;
    $d->func(sub {
        my ($h) = @_;
        $h->do('insert f');
        $h->commit;   $err{commit} = $h->errstr;
        $h->rollback; $err{rollback} = $h->errstr;
        $h->{AutoCommit} = 1; $err{auto} = $h->errstr;
        $h->do('commit'); $err{sql} = $h->errstr;
        $h->do('rollback'); $err{sql2} = $h->errstr;
        1;
    }, 'sw_transaction');
    check(($err{commit} // '') =~ /commit\(\) inside sw_transaction\(\)/, 'sw_transaction: commit inside the block fails: ' . ($err{commit} // 'undef'));
    check(($err{rollback} // '') =~ /rollback\(\) inside sw_transaction\(\)/, 'sw_transaction: rollback inside the block fails');
    check(($err{auto} // '') =~ /a change of AutoCommit inside sw_transaction\(\)/, 'sw_transaction: a change of AutoCommit inside the block fails');
    check(($err{sql} // '') =~ /COMMIT or ROLLBACK in the SQL text inside transaction\(\)/ && ($err{sql2} // '') =~ /COMMIT or ROLLBACK in the SQL text/, 'sw_transaction: COMMIT and ROLLBACK as SQL text inside the block fail');
    check($d->selectrow_array('count') eq '3', 'sw_transaction: the block with refused calls committed its own row at its end: ' . ($d->selectrow_array('count') // 'undef'));
    # AutoCommit off before and after.
    $d->{AutoCommit} = 0;
    $d->func(sub { $_[0]->do('insert g'); 1 }, 'sw_transaction');
    check(!$d->{AutoCommit}, 'sw_transaction: AutoCommit off stays off after the block');
    $d->rollback;
    check($d->func('nocode', 'sw_transaction') ? 0 : $d->errstr =~ /needs a code reference/, 'sw_transaction: a value that is not code is a DBI error');
    $d->disconnect;
    report($pid, $r);
}

print $fail ? "FAILED: $fail check(s)\n" : "all checks passed\n";
exit($fail ? 1 : 0);

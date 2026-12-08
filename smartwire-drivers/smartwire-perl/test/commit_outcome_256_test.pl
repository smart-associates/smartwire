#!/usr/bin/env perl
# Tests for #256: the outcome of a COMMIT.
#  - A COMMIT (DBI commit or SQL text) that the server answers with the tag
#    ROLLBACK must fail with SQLSTATE 40000 ("rolled back, not committed").
#  - A connection lost before the answer to COMMIT must fail with SQLSTATE
#    08007 ("commit outcome unknown"), and the driver must send nothing more.
#    A COMMIT tag that arrived before the loss means committed.
#  - DBI commit and rollback with no open transaction warn
#    "commit ineffective with AutoCommit enabled", as DBI drivers do.
#  - The statement count handles literals, nested comments and procedure
#    bodies, and may only miss a 40000, never invent one.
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
use Time::HiRes ();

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
                close $n;
                if ($rep->[1] eq 'CLOSE_CANCEL') {    # then take the cancel request
                    my $cc = $ls->accept;
                    my $got = '';
                    sysread($cc, $got, 16) if $cc;
                    print {$w} 'CANCEL:' . unpack('H*', $got) . "\n";
                }
                close $w; exit 0;
            }
            syswrite($n, $rep);
        }
    }
    close $w;
    exit 0;
}
our $LAST_FAKE_LOG = '';
sub seen { my ($pid, $r) = @_; waitpid($pid, 0); local $/; my $t = <$r> // ''; $LAST_FAKE_LOG = $t; return [ map { s/^SQL://r } grep { /^SQL:/ } split /\n/, $t ] }
sub client { Smart::Wire::Client->connect(host => '127.0.0.1', port => $_[0], database => 'D', user => 'u', password => 'p') }
sub post_login { my $all = shift; return [ @$all[2 .. $#$all] ] }    # drop the two SET texts

# 1. A text COMMIT answered with the tag ROLLBACK raises 40000.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), tag('ROLLBACK') . Z(), tag('SELECT') . Z());
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query('COMMIT'); 1 };
    check(!$ok && $@ =~ /rolled back, not committed/ && $@ =~ /40000/, "COMMIT answered with ROLLBACK raises 40000: $@");
    check($c->transaction_status eq 'idle', 'the state is idle after the rolled-back COMMIT');
    check(eval { $c->query('select 1'); 1 }, 'the connection still works after the 40000');
    $c->disconnect;
    seen($pid, $r);
}

# 2. The COMMIT is not the first statement of the text.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), tag('INSERT 0 1') . tag('ROLLBACK') . Z());
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query("INSERT INTO T VALUES (';'); /* ; /* nested ; */ ; */ commit work"); 1 };
    check(!$ok && $@ =~ /40000/, "INSERT; COMMIT answered INSERT, ROLLBACK raises 40000: $@");
    $c->disconnect;
    seen($pid, $r);
}

# 3. No invented 40000: COMMIT; ROLLBACK gets COMMIT, ROLLBACK.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), tag('COMMIT') . tag('ROLLBACK') . Z(),
        tag('CREATE PROCEDURE') . tag('ROLLBACK') . Z(),
        tag('SELECT') . tag('ROLLBACK') . Z());
    my $c = client($port);
    $c->query('BEGIN');
    check(eval { $c->query('COMMIT; ROLLBACK'); 1 }, "COMMIT; ROLLBACK answered COMMIT, ROLLBACK is no error: $@");
    # a COMMIT inside a procedure body is not a statement of the text
    my $proc = "CREATE OR REPLACE PROCEDURE P() RETURNS INT LANGUAGE NZPLSQL AS BEGIN_PROC\n"
             . "BEGIN COMMIT; RETURN 1; END; END_PROC; ROLLBACK";
    check(eval { $c->query($proc); 1 }, "a COMMIT in a procedure body gives no 40000: $@");
    # a quoted COMMIT and a commented COMMIT are not statements either
    check(eval { $c->query("SELECT 'x; COMMIT' /* ; COMMIT /* ; */ ; */ ; ROLLBACK -- ; COMMIT"); 1 },
          "a COMMIT in a literal or a comment gives no 40000: $@");
    $c->disconnect;
    seen($pid, $r);
}

# 4. The statement heads: literals, nested comments, procedure bodies.
{
    my $h = Smart::Wire::Client::_statement_heads("select 'a;b' ; /* x /* ; */ ; */ COMMIT; -- ;\n rollback");
    check($h && "@$h" eq 'SELECT COMMIT ROLLBACK', 'heads: ' . ($h ? "@$h" : 'undef'));
    $h = Smart::Wire::Client::_statement_heads("select 'it''s; \\'; commit");
    check($h && "@$h" eq 'SELECT COMMIT', 'heads: a backslash is not an escape: ' . ($h ? "@$h" : 'undef'));
    $h = Smart::Wire::Client::_statement_heads("CREATE PROCEDURE P() AS BEGIN_PROC BEGIN COMMIT; END; END_PROC; COMMIT");
    check($h && "@$h" eq 'CREATE COMMIT', 'heads: a procedure body is one statement: ' . ($h ? "@$h" : 'undef'));
    # uncertain texts give undef: never a guess
    check(!defined Smart::Wire::Client::_statement_heads("select 'open"), 'heads: an open literal is uncertain');
    check(!defined Smart::Wire::Client::_statement_heads("select 1 /* /* */"), 'heads: an open nested comment is uncertain');
    check(!defined Smart::Wire::Client::_statement_heads("select 1; BEGIN_PROC commit; END_PROC"),
          'heads: a procedure body outside CREATE PROCEDURE is uncertain');
}

# 4b. The lexer is linear: every query runs it, so a large INSERT text must
#     not stall (a pattern with a required substring scanned the rest of the
#     text at each step: quadratic).
{
    my $big = 'INSERT INTO T VALUES ' . join(',', map { "($_, 12345.678, 'abc$_')" } 1 .. 100000) . '; COMMIT';
    my $t0 = Time::HiRes::time();
    my $h = eval {
        local $SIG{ALRM} = sub { die "lexer timeout\n" };
        alarm 20;
        my $r = Smart::Wire::Client::_statement_heads($big);
        alarm 0;
        $r;
    };
    my $dt = Time::HiRes::time() - $t0;
    check($h && "@$h" eq 'INSERT COMMIT' && $dt < 3,
          sprintf('heads of a %d-byte text in %.2f s: %s', length $big, $dt, $h ? "@$h" : ($@ || 'undef')));
}

# 5. The connection is lost after COMMIT was sent: 08007, nothing more sent.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), ['', 'CLOSE']);
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query('COMMIT'); 1 };
    my $e = $@;
    check(!$ok && $e =~ /commit outcome unknown/ && $e =~ /08007/, "a lost link during COMMIT raises 08007: $e");
    check($e !~ /rolled back, not committed/, "08007 does not say rolled back: $e");
    check(!$c->closed_in_transaction, 'closed_in_transaction does not claim a rollback after 08007');
    $ok = eval { $c->query('COMMIT'); 1 };
    check(!$ok && $@ =~ /connection is closed/ && $@ !~ /08007/, "a later COMMIT on the closed connection says closed: $@");
    my $sent = post_login(seen($pid, $r));
    check("@$sent" eq 'BEGIN COMMIT', "nothing was sent after the loss: @$sent");
}

# 6. The COMMIT tag arrived, then the link was lost before 'Z': committed.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), [tag('COMMIT'), 'CLOSE']);
    my $c = client($port);
    $c->query('BEGIN');
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    my $ok = eval { $c->query('COMMIT'); 1 };
    check($ok, "a COMMIT tag before the loss reads as committed: $@");
    check($c->transaction_status eq 'idle', 'the state is idle');
    check(!$c->closed_in_transaction, 'closed_in_transaction is false: the COMMIT committed');
    check(scalar(grep { /was lost after the server answered every statement/ } @w), "the loss is logged: @w");
    seen($pid, $r);
}

# 7. The ROLLBACK tag arrived, then the link was lost: 40000 is kept.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), [tag('ROLLBACK'), 'CLOSE']);
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query('COMMIT'); 1 };
    check(!$ok && $@ =~ /40000/ && $@ !~ /08007/, "a ROLLBACK tag before the loss keeps 40000: $@");
    seen($pid, $r);
}

# 7b. Review of PR #295 (blocker): every tag arrived, but a new transaction
#     was open at the loss. The server rolled that one back: an error, and
#     closed_in_transaction is true.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(),
        [tag('INSERT 0 1') . tag('COMMIT') . tag('BEGIN') . tag('INSERT 0 1'), 'CLOSE']);
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query('INSERT INTO T VALUES (1); COMMIT; BEGIN; INSERT INTO T VALUES (2)'); 1 };
    check(!$ok, 'a transaction open at the loss is an error, not a commit');
    check($c->closed_in_transaction, 'closed_in_transaction is true for the open transaction');
    seen($pid, $r);
}

# 7c. Review of PR #295 (S1): the server answered COMMIT with an error, and
#     the link failed on the driver's own ROLLBACK. The outcome is known
#     (rolled back): no 08007.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), msg('E', "ERROR:  commit failed\n\0") . Z(), ['', 'CLOSE']);
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query('COMMIT'); 1 };
    check(!$ok && $@ !~ /08007/ && $@ =~ /rolled back/, "a failed COMMIT then a lost ROLLBACK is no 08007: $@");
    seen($pid, $r);
}

# 7d. Review of PR #295 (S2): a write to a peer that has closed gives an
#     error, and SIGPIPE does not kill the process.
{
    # the write itself, on a live client whose peer has gone
    my ($port, $pid, $r) = fake([tag('BEGIN') . Z(), 'CLOSE']);    # answers, then closes
    my $kid = fork // die $!;
    if (!$kid) {
        my $c = client($port);
        $c->query('BEGIN');
        Time::HiRes::sleep(0.3);    # the fake has closed its socket
        my $big = 'select ' . ('1' x (4 << 20));
        my $ok = eval { $c->query($big); 1 };
        exit($ok ? 3 : 0);
    }
    waitpid($kid, 0);
    my $st = $?;
    check(($st & 127) == 0 && ($st >> 8) == 0, sprintf('a write to a closed peer errors, no SIGPIPE death (signal %d, exit %d)', $st & 127, $st >> 8));
    seen($pid, $r);
}

# 7e. Review of PR #295 (N1): a lost link while the statement runs sends
#     the cancel request (no drain) before the close: after a TLS error or a
#     reset from a middlebox the server can still run the statement.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), ['', 'CLOSE_CANCEL']);
    my $c = client($port);
    $c->query('BEGIN');
    my $ok = eval { $c->query('COMMIT'); 1 };
    check(!$ok && $@ =~ /08007/, "the lost COMMIT still gives 08007: $@");
    seen($pid, $r);
    check($LAST_FAKE_LOG =~ /^CANCEL:(\w+)$/m && $1 eq unpack('H*', pack('l> l> l> l>', 16, 80877102, 7, 9)),
          "the cancel request with the session key reached the server: $LAST_FAKE_LOG");
}

# 8. DBI: commit with no open transaction warns; commit answered with
#    ROLLBACK sets state 40000; a lost commit sets state 08007.
{
    my ($port, $pid, $r) = fake(tag('BEGIN') . Z(), tag('ROLLBACK') . Z(), tag('BEGIN') . Z(), ['', 'CLOSE']);
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p',
                           { RaiseError => 0, PrintError => 0 });
    check($dbh, 'DBI connect: ' . ($DBI::errstr // ''));
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    my $rv = $dbh->commit;
    check(scalar(grep { /commit ineffective with AutoCommit enabled/ } @w) == 1,
          "commit with no transaction warns once: @w");
    @w = ();
    $dbh->rollback;
    check(scalar(grep { /rollback ineffective with AutoCommit enabled/ } @w) == 1,
          "rollback with no transaction warns once: @w");
    $dbh->do('BEGIN');
    check(!$dbh->commit && ($dbh->state // '') eq '40000', 'DBI commit answered with ROLLBACK: state '
          . ($dbh->state // '') . ': ' . ($dbh->errstr // ''));
    $dbh->do('BEGIN');
    check(!$dbh->commit && ($dbh->state // '') eq '08007', 'DBI commit with a lost link: state '
          . ($dbh->state // '') . ': ' . ($dbh->errstr // ''));
    seen($pid, $r);
}

print $fail ? "FAILED $fail\n" : "ok: commit_outcome_256_test\n";
exit($fail ? 1 : 0);

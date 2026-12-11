#!/usr/bin/env perl
# Test for #951 (part 3): the connection option char_varchar_encoding.
#
# It selects the decode of the CHAR, VARCHAR and VARFIXEDCHAR bytes of a
# table row: latin9 (the default), latin1 or utf8. NCHAR, NVARCHAR and JSON
# stay UTF-8. An unknown value fails at connect before any network I/O.
# Under utf8, bytes that are not valid UTF-8 raise an error that names the
# column (SQLSTATE 22021). The driver reads the server answer to its end
# first and sends no cancel, so the connection stays usable.
#
# Offline: the answers of a fake server go through a socket pair.
use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use Smart::Wire::Client;
use IO::Handle;
use Socket;

binmode STDERR, ':encoding(UTF-8)';
binmode STDOUT, ':encoding(UTF-8)';
my $f = 0;
sub check { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $f++; warn "FAILED: $msg\n" }
sub is_ {
    my ($got, $want, $msg) = @_;
    check(defined $got && $got eq $want, $msg . (defined $got && $got eq $want ? ''
        : ' (got [' . ($got // 'undef') . "] want [$want])"));
}

my $SW = 'Smart::Wire::Client';
my ($CHAR, $VARCHAR, $VFC, $NVARCHAR) =
    ($SW->SW_CHAR, $SW->SW_VARCHAR, $SW->SW_VARFIXEDCHAR, $SW->SW_NVARCHAR);

# ---- 1. the option values -----------------------------------------------------
my %want = (latin9 => 'latin9', 'latin-9' => 'latin9', 'iso-8859-15' => 'latin9',
            'LATIN9' => 'latin9', 'ISO-8859-15' => 'latin9',
            latin1 => 'latin1', latin => 'latin1', 'iso-8859-1' => 'latin1', 'Latin1' => 'latin1',
            utf8 => 'utf8', 'utf-8' => 'utf8', 'UTF-8' => 'utf8', ' utf8 ' => 'utf8');
for my $v (sort keys %want) {
    is_(scalar(eval { Smart::Wire::Client::_char_varchar_encoding($v) }), $want{$v}, "value '$v'");
}
is_(scalar(eval { Smart::Wire::Client::_char_varchar_encoding(undef) }), 'latin9', 'no value: latin9 (the default)');

# An unknown value fails at connect, before any network I/O.
for my $bad ('cp1252', 'latin2', 'utf16', 'utf-16', 'ascii', '', ' ') {
    my $dialed = 0;
    no warnings 'redefine';
    local *IO::Socket::INET::new = sub { $dialed++; die "network I/O\n" };
    my $ok = eval {
        Smart::Wire::Client->connect(host => '127.0.0.1', database => 'D', user => 'u',
            password => 'p', char_varchar_encoding => $bad);
        1;
    };
    my $e = $@ // '';
    check(!$ok && $e =~ /invalid char_varchar_encoding/ && $e =~ /no connection was opened/,
        "unknown value '$bad' refused: " . ($e =~ s/\n.*//sr));
    check(!$dialed, "unknown value '$bad': no network I/O");
}

# ---- 2. DBD::SmartWire: the DSN key and the sw_ attribute ---------------------
{
    my %got;
    no warnings 'redefine';
    my $real = \&Smart::Wire::Client::connect;
    local *Smart::Wire::Client::connect = sub { my ($c, %o) = @_; %got = %o;
        return bless {}, 'Smart::Wire::Client' };
    local *Smart::Wire::Client::disconnect = sub { 1 };
    my $dbh = DBI->connect('dbi:SmartWire:host=h;database=D;char_varchar_encoding=utf8', 'u', 'p',
        { RaiseError => 0, PrintError => 0 });
    check($dbh && ($got{char_varchar_encoding} // '') eq 'utf8',
        'DSN key char_varchar_encoding reaches the client' . ($dbh ? '' : ": $DBI::errstr"));
    %got = ();
    $dbh = DBI->connect('dbi:SmartWire:host=h;database=D', 'u', 'p',
        { RaiseError => 0, PrintError => 0, sw_char_varchar_encoding => 'latin1' });
    check($dbh && ($got{char_varchar_encoding} // '') eq 'latin1',
        'attribute sw_char_varchar_encoding reaches the client');
    # The real client connect refuses an unknown value through the DSN.
    *Smart::Wire::Client::connect = $real;
    $dbh = DBI->connect('dbi:SmartWire:host=127.0.0.1;database=D;char_varchar_encoding=cp1252',
        'u', 'p', { RaiseError => 0, PrintError => 0 });
    check(!$dbh && ($DBI::errstr // '') =~ /invalid char_varchar_encoding/,
        'DSN with an unknown value fails the connect: ' . ($DBI::errstr // ''));
}

# ---- 3. the row decode for each value ----------------------------------------
# One varying field (or a fixed CHAR) in a one-field dbos row.
sub desc1 {
    my ($type, $size, $fixed, $reclen) = @_;
    return pack('l>9', 0, 0, 0, 0, 0, 0, ($fixed ? $reclen : 2), 0, 1)
         . pack('l>9', $type, $size, 0, ($fixed ? 2 : 0), 0, 0, 0, ($fixed ? 1 : 0), 0);
}
sub varying { my $s = shift; my $v = pack('v', 2 + length $s) . $s; $v .= "\0" if length($v) % 2; $v }
sub decode1 {
    my ($type, $size, $bytes, $enc) = @_;
    my $fixed = $type == $CHAR;
    my $rec = "\0\0" . ($fixed ? $bytes : varying($bytes));
    my $d = Smart::Wire::Client::_dbos_parse(desc1($type, $size, $fixed, length $rec));
    return Smart::Wire::Client::_dbos_decode($d, pack('l>', length $rec) . $rec, 1, $enc)->[0];
}

my $L9    = "\xA4uro \xA6 \xB8 \xBD \xBE";               # the LATIN9 bytes of '€uro Š ž œ Ÿ'
my $TEXT  = '€uro Š ž œ Ÿ';
my $AS_L1 = '¤uro ¦ ¸ ½ ¾';
my $U8    = 'café ż €';
my $U8B   = $U8; utf8::encode($U8B);
for my $t ([$CHAR, 'CHAR'], [$VARCHAR, 'VARCHAR'], [$VFC, 'VARFIXEDCHAR']) {
    my ($type, $name) = @$t;
    is_(decode1($type, length $L9, $L9, undef), $TEXT, "$name, no option: LATIN9");
    is_(decode1($type, length $L9, $L9, 'latin9'), $TEXT, "$name latin9");
    my $l1 = decode1($type, length $L9, $L9, 'latin1');
    is_($l1, $AS_L1, "$name latin1");
    check(utf8::is_utf8($l1), "$name latin1 gives a character string (utf8 flag on)");
    my $u = decode1($type, length $U8B, $U8B, 'utf8');
    is_($u, $U8, "$name utf8");
    check(utf8::is_utf8($u), "$name utf8 gives a character string (utf8 flag on)");
}
# VARFIXEDCHAR keeps its padding to the declared size.
is_(decode1($VFC, 6, 'ab', 'utf8'), 'ab    ', 'VARFIXEDCHAR utf8 keeps the padding');
# NVARCHAR stays UTF-8 for every value.
for my $enc ('latin9', 'latin1', 'utf8') {
    my $b = $TEXT; utf8::encode($b);
    is_(decode1($NVARCHAR, 20, $b, $enc), $TEXT, "NVARCHAR under $enc stays UTF-8");
}

# ---- 4. invalid UTF-8 under utf8 ---------------------------------------------
my @bad = (
    ["caf\xE9",          3, 0xE9, 'a LATIN1 byte'],
    ["\x80abc",          0, 0x80, 'a lone continuation byte'],
    ["ab\xC3",           2, 0xC3, 'a truncated sequence'],
    ["\xC0\xAF",         0, 0xC0, 'an overlong form'],
    ["x\xED\xA0\x80",    1, 0xED, 'a surrogate'],
    ["\xF4\x90\x80\x80", 0, 0xF4, 'a code point above U+10FFFF'],
);
for my $b (@bad) {
    my ($bytes, $at, $byte, $what) = @$b;
    for my $type ($VARCHAR, $CHAR) {
        my $v = eval { decode1($type, length $bytes, $bytes, 'utf8') };
        my $e = $@;
        check(!defined $v && ref $e eq 'HASH' && $e->{col} == 0 && $e->{byte} == $byte
              && $e->{at} == $at, "utf8 refuses $what (type $type), byte and offset reported");
        # latin1 and latin9 read every byte value.
        check(defined eval { decode1($type, length $bytes, $bytes, 'latin1') }, "latin1 reads $what");
    }
}

# Long values: a valid value of 60000 bytes reads whole, and the offset of a
# bad byte at its end is exact (older Perl stops a quantified group at 32766).
for my $long (['a' x 59999, 'ASCII'], ["\xC3\xA9" x 29999 . 'a', 'two-byte'],
              ["\xC3\xA9a" x 19999 . 'aaa', 'mixed']) {
    my ($b, $what) = @$long;
    my $want = $b; utf8::decode($want);
    is_(scalar(eval { Smart::Wire::Client::_char_decode('utf8', $b, 0) }), $want,
        "long $what value of " . length($b) . ' bytes');
    my $v = eval { Smart::Wire::Client::_char_decode('utf8', $b . "\xFF", 0) };
    my $e = $@;
    check(!defined $v && ref $e eq 'HASH' && $e->{at} == length $b,
        "long $what value: the bad last byte is at offset " . length $b);
}

# ---- 5. a whole answer through a socket pair ---------------------------------
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub ready { msg('Z') }
# Row descriptor ('T') and dbos descriptor ('X') of the columns (name, type, size).
sub answer_rows {
    my ($cols, @rows) = @_;
    my $t = pack('n', scalar @$cols);
    $t .= "$_->[0]\0" . pack('l> n l> C', 1043, -1, -1, 0) for @$cols;
    my $x = pack('l>9', 0, 0, 0, 0, 0, 0, 2, 0, scalar @$cols);
    # Field i: type, size, offset = varying index i, physical index i, not fixed.
    for my $i (0 .. $#$cols) {
        $x .= pack('l>9', $cols->[$i][1], $cols->[$i][2], 0, $i, $i, 0, 0, 0, 0);
    }
    my $out = msg('T', $t) . msg('X', $x);
    for my $r (@rows) {
        my $rec = "\0\0" . join '', map { varying($_) } @$r;
        $out .= msg('Y', pack('l>', length $rec) . $rec);
    }
    return $out . msg('C', 'SELECT ' . scalar(@rows) . "\0") . ready();
}
my $one = msg('T', pack('n', 1) . "?COLUMN?\0" . pack('l> n l> C', 23, 4, -1, 0))
        . msg('D', "\x80" . pack('l>', 5) . '1') . msg('C', "SELECT 1\0") . ready();

my @PEERS;
# A client on one end of a socket pair. The answers are written before the
# queries, so the client reads them as from a server.
sub fake_client {
    my ($enc, @answers) = @_;
    socketpair(my $a, my $b, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
    $_->autoflush(1) for $a, $b;
    syswrite($b, join '', @answers) or die "write: $!";
    my $c = bless { s => $a, rbuf => '', rpos => 0, busy => 0, running => 0, host => 'fake',
                    last_update_count => -1, backend_pid => 4242, backend_key => 1,
                    char_varchar_encoding => $enc }, 'Smart::Wire::Client';
    push @PEERS, $b;    # the server end stays open to the end of the test
    return ($c, $b);
}

my $cols = [['ID', $VARCHAR, 8], ['NAME', $VARCHAR, 20]];
my $bad_answer = answer_rows($cols, ['1', 'ok'], ['2', "caf\xE9"], ['3', 'ok too']);
{
    my $cancels = 0;
    no warnings 'redefine';
    local *Smart::Wire::Client::_send_cancel = sub { $cancels++; 1 };
    my ($c, $peer) = fake_client('utf8', $bad_answer, $one);
    my $ok = eval { $c->query('SELECT * FROM T951'); 1 };
    my $e = $@;
    check(!$ok, 'utf8: a VARCHAR with invalid UTF-8 raises');
    check(ref $e && $e->can('sqlstate') && ($e->sqlstate // '') eq '22021', 'the error has SQLSTATE 22021');
    check("$e" =~ /column 2 \(NAME\)/ && "$e" =~ /not valid UTF-8/ && "$e" =~ /0xe9 at byte offset 3/
          && "$e" =~ /char_varchar_encoding/, "the error names the column and the byte: $e");
    check($cancels == 0, 'no cancel was sent: the driver read the answer to its end');
    check(!$c->{busy} && $c->{s}, 'the connection is idle and open');
    my $r = eval { $c->query('SELECT 1') };
    check($r && $r->{rows}[0][0] eq '1', 'the next query on the same connection works');
    check($c->transaction_status eq 'idle', 'no failed transaction is left');
}
{
    # The same bytes under latin1 read without an error: the guard is utf8 only.
    my ($c) = fake_client('latin1', $bad_answer);
    my $r = eval { $c->query('SELECT * FROM T951') };
    check($r && $r->{rows}[1][1] eq 'café' && @{ $r->{rows} } == 3, 'latin1 reads the same answer');
}
{
    # A stream gives the rows before the bad one, then the error, then the
    # connection works.
    my $cancels = 0;
    no warnings 'redefine';
    local *Smart::Wire::Client::_send_cancel = sub { $cancels++; 1 };
    my ($c) = fake_client('utf8', $bad_answer, $one);
    my $st = $c->query_stream('SELECT * FROM T951');
    my $r1 = $st->next_row;
    check($r1 && $r1->[1] eq 'ok', 'stream: the row before the bad one arrives');
    my $ok = eval { $st->next_row; 1 };
    my $e = $@;
    check(!$ok && ref $e && ($e->sqlstate // '') eq '22021', 'stream: the bad row raises 22021');
    check($cancels == 0, 'stream: no cancel was sent');
    my $r = eval { $c->query('SELECT 1') };
    check($r && $r->{rows}[0][0] eq '1', 'stream: the next query on the same connection works');
}
{
    # DBI: the state is 22021 and the handle works after it.
    no warnings 'redefine';
    local *Smart::Wire::Client::_send_cancel = sub { 1 };
    my ($c) = fake_client('utf8', $bad_answer, $one);
    local *Smart::Wire::Client::connect = sub { $c };
    local *Smart::Wire::Client::disconnect = sub { 1 };
    my $dbh = DBI->connect('dbi:SmartWire:host=h;database=D;char_varchar_encoding=utf8', 'u', 'p',
        { RaiseError => 1, PrintError => 0 });
    my $ok = eval { $dbh->selectall_arrayref('SELECT * FROM T951'); 1 };
    check(!$ok && ($dbh->state // '') eq '22021' && ($dbh->errstr // '') =~ /column 2 \(NAME\)/,
        'DBI: the fetch dies with state 22021: ' . ($dbh->errstr // ''));
    my ($one_v) = $dbh->selectrow_array('SELECT 1');
    check(($one_v // '') eq '1', 'DBI: the next statement works');
}

# ---- 6. the transaction rule (coordinator decision for #951) -----------------
# A client-side decode error (22021) never marks the transaction failed. Only
# a server error does; then the server error and its state win.
sub tag { msg('C', "$_[0]\0") . ready() }
# The SQL texts that the client sent, read from the server end.
sub sent_sql {
    my $peer = shift;
    my $buf = '';
    $peer->blocking(0);
    while (defined(my $n = sysread($peer, $buf, 65536, length $buf))) { last unless $n }
    $peer->blocking(1);
    return [ $buf =~ /P\xff\xff\xff\xff(.*?)\0/gs ];
}
{   # (a) BEGIN; a SELECT that raises 22021; the transaction stays active,
    # the next statement runs, and COMMIT commits.
    no warnings 'redefine';
    my $cancels = 0;
    local *Smart::Wire::Client::_send_cancel = sub { $cancels++; 1 };
    my ($c, $peer) = fake_client('utf8', tag('BEGIN'), $bad_answer, tag('INSERT 0 1'), tag('COMMIT'));
    $c->query('BEGIN');
    check($c->transaction_status eq 'active', 'tx: active after BEGIN');
    my $ok = eval { $c->query('SELECT * FROM T951'); 1 };
    my $e = $@;
    check(!$ok && ref $e && ($e->sqlstate // '') eq '22021', 'tx: the SELECT raises 22021');
    check($c->transaction_status eq 'active', 'tx: still active after the decode error (got '
        . $c->transaction_status . ')');
    my $ins = eval { $c->query('INSERT INTO T951 VALUES (4)'); 1 };
    check($ins, 'tx: the next statement runs' . ($ins ? '' : ": $@"));
    my $com = eval { $c->query('COMMIT'); 1 };
    check($com && $c->transaction_status eq 'idle', 'tx: COMMIT commits' . ($com ? '' : ": $@"));
    my $sql = sent_sql($peer);
    check("@$sql" eq 'BEGIN SELECT * FROM T951 INSERT INTO T951 VALUES (4) COMMIT',
        "tx: the client sent COMMIT, not ROLLBACK (sent: @$sql)");
    check($cancels == 0, 'tx: no cancel was sent');
}
{   # (b) a decode error, then a server error in the same answer: the server
    # error wins and the transaction is failed.
    my $div = msg('E', "ERROR:  Division by zero\n\0") . ready();
    my $answer = answer_rows($cols, ['1', 'ok'], ['2', "caf\xE9"]);
    $answer =~ s/C\xff\xff\xff\xff.*\z//s;    # the rows, then the error in place of the tag
    my ($c, $peer) = fake_client('utf8', tag('BEGIN'), $answer . $div, tag('ROLLBACK'), $one);
    $c->query('BEGIN');
    my $ok = eval { $c->query('SELECT * FROM T951'); 1 };
    my $e = $@;
    check(!$ok && "$e" =~ /Division by zero/ && "$e" !~ /char_varchar_encoding/
          && (!ref $e || ($e->sqlstate // '') ne '22021'),
        "tx + server error: the server error wins: $e");
    check($c->transaction_status eq 'failed', 'tx + server error: the transaction is failed (got '
        . $c->transaction_status . ')');
    my $next = eval { $c->query('SELECT 1'); 1 };
    check(!$next && $@ =~ /abort|roll back|rolled back/i, 'tx + server error: a statement is refused until ROLLBACK');
    $c->query('ROLLBACK');
    my $r = eval { $c->query('SELECT 1') };
    check($r && $r->{rows}[0][0] eq '1' && $c->transaction_status eq 'idle',
        'tx + server error: after ROLLBACK the connection works');
}
{   # Outside a transaction a decode error leaves the state idle.
    my ($c) = fake_client('utf8', $bad_answer, $one);
    eval { $c->query('SELECT * FROM T951') };
    check($c->transaction_status eq 'idle', 'no tx: the state stays idle after 22021');
}

# ---- 7. an early end never raises for rows the caller did not fetch ---------
my $tail_bad = answer_rows($cols, ['1', 'ok'], ['2', 'ok'], ['3', "caf\xE9"], ['4', "\xFF"]);
{   # finish after the first row: the unread bad rows are dropped, no error.
    no warnings 'redefine';
    my $cancels = 0;
    local *Smart::Wire::Client::_send_cancel = sub { $cancels++; 1 };
    my ($c) = fake_client('utf8', $tail_bad, $one);
    my $st = $c->query_stream('SELECT * FROM T951');
    my $r1 = $st->next_row;
    my $ok = eval { $st->finish; 1 };
    check($ok, 'stream finish: no error for unread bad rows' . ($ok ? '' : ": $@"));
    check($cancels == 0, 'stream finish: no cancel');
    my $r = eval { $c->query('SELECT 1') };
    check($r && $r->{rows}[0][0] eq '1', 'stream finish: the connection is usable');
}
{   # The stream goes out of scope: no error, no warning.
    my @w;
    my ($c) = fake_client('utf8', $tail_bad, $one);
    {
        local $SIG{__WARN__} = sub { push @w, @_ };
        my $st = $c->query_stream('SELECT * FROM T951');
        $st->next_row;
    }
    check(!@w, 'stream out of scope: no warning' . (@w ? ": @w" : ''));
    my $r = eval { $c->query('SELECT 1') };
    check($r && $r->{rows}[0][0] eq '1', 'stream out of scope: the connection is usable');
}
{   # A fetched bad row raises 22021 with the column name.
    my ($c) = fake_client('utf8', $tail_bad, $one);
    my $st = $c->query_stream('SELECT * FROM T951');
    my @got;
    my $ok = eval { while (my $row = $st->next_row) { push @got, $row->[0] } 1 };
    my $e = $@;
    check(!$ok && "@got" eq '1 2' && ref $e && ($e->sqlstate // '') eq '22021'
          && "$e" =~ /column 2 \(NAME\)/, "stream fetch to the bad row: rows 1 2, then 22021: $e");
    my $r = eval { $c->query('SELECT 1') };
    check($r && $r->{rows}[0][0] eq '1', 'stream fetch to the bad row: the connection is usable');
}
{   # DBI: finish after one row gives no error; a full fetch gives 22021.
    no warnings 'redefine';
    my ($c) = fake_client('utf8', $tail_bad, $one, $tail_bad, $one);
    local *Smart::Wire::Client::connect = sub { $c };
    local *Smart::Wire::Client::disconnect = sub { 1 };
    my $dbh = DBI->connect('dbi:SmartWire:host=h;database=D;char_varchar_encoding=utf8', 'u', 'p',
        { RaiseError => 1, PrintError => 0 });
    my $sth = $dbh->prepare('SELECT * FROM T951');
    $sth->execute;
    my $row = $sth->fetchrow_arrayref;
    my $fin = eval { $sth->finish; 1 };
    check($fin && $row && $row->[0] eq '1' && !$sth->err, 'DBI finish after one row: no error'
        . ($fin ? '' : ": $@"));
    my ($v) = $dbh->selectrow_array('SELECT 1');
    check(($v // '') eq '1', 'DBI finish: the next statement works');
    $sth = $dbh->prepare('SELECT * FROM T951');
    $sth->execute;
    my @ids;
    my $ok = eval { while (my $r = $sth->fetchrow_arrayref) { push @ids, $r->[0] } 1 };
    check(!$ok && "@ids" eq '1 2' && ($dbh->state // '') eq '22021'
          && ($dbh->errstr // '') =~ /column 2 \(NAME\)/, 'DBI fetch to the bad row: 22021 with the column');
    ($v) = $dbh->selectrow_array('SELECT 1');
    check(($v // '') eq '1', 'DBI fetch to the bad row: the next statement works');
}

print $f ? "$f FAILED\n" : "all passed\n";
exit($f ? 1 : 0);

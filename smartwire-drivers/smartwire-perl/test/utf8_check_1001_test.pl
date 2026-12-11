#!/usr/bin/env perl
# Test for #1001: NCHAR, NVARCHAR, JSON, JSONB, JSONPATH, an unknown varying
# type and every value of a text row (a query with no FROM) must be valid
# UTF-8 in every char_varchar_encoding mode. Invalid bytes fail the statement
# with SQLSTATE 22021 and an error that names the column. The driver reads the
# answer to ReadyForQuery first and sends no cancel, so the connection stays
# usable. The decode error does not mark a transaction failed; a server error
# in the same answer wins. Rows that the caller never fetches never raise.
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
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $f++; warn "FAILED: $msg\n" }
sub is_ {
    my ($got, $want, $msg) = @_;
    check(defined $got && $got eq $want, $msg . (defined $got && $got eq $want ? ''
        : ' (got [' . ($got // 'undef') . "] want [$want])"));
}

my $SW = 'Smart::Wire::Client';
my %TYPES = (NCHAR => $SW->SW_NCHAR, NVARCHAR => $SW->SW_NVARCHAR, JSON => $SW->SW_JSON,
             JSONB => $SW->SW_JSONB, JSONPATH => $SW->SW_JSONPATH, UNKNOWN => $SW->SW_UNKNOWN);

# ---- 1. the dbos decode of each type ------------------------------------------
sub desc1 {
    my ($type, $size) = @_;
    return pack('l>9', 0, 0, 0, 0, 0, 0, 2, 0, 1) . pack('l>9', $type, $size, 0, 0, 0, 0, 0, 0, 0);
}
sub varying { my $s = shift; my $v = pack('v', 2 + length $s) . $s; $v .= "\0" if length($v) % 2; $v }
sub decode1 {
    my ($type, $size, $bytes, $enc) = @_;
    my $rec = "\0\0" . varying($bytes);
    my $d = Smart::Wire::Client::_dbos_parse(desc1($type, $size));
    return Smart::Wire::Client::_dbos_decode($d, pack('l>', length $rec) . $rec, 1, $enc)->[0];
}

my $TEXT = '€uro Š ž œ Ÿ';
my $TEXTB = $TEXT; utf8::encode($TEXTB);
my @bad = (
    ["caf\xE9",          3, 0xE9, 'a LATIN1 byte'],
    ["\x80abc",          0, 0x80, 'a lone continuation byte'],
    ["ab\xC3",           2, 0xC3, 'a truncated sequence'],
    ["\xC0\xAF",         0, 0xC0, 'an overlong form'],
    ["x\xED\xA0\x80",    1, 0xED, 'a surrogate'],
    ["\xF4\x90\x80\x80", 0, 0xF4, 'a code point above U+10FFFF'],
);
for my $tn (sort keys %TYPES) {
    my $type = $TYPES{$tn};
    for my $enc (undef, 'latin9', 'latin1', 'utf8') {
        my $en = $enc // 'no option';
        my $want = $tn eq 'NCHAR' ? $TEXT . ' ' x (20 - length $TEXT) : $TEXT;
        is_(scalar(eval { decode1($type, 20, $TEXTB, $enc) }), $want, "$tn ($en): valid UTF-8 reads");
        for my $b (@bad) {
            my ($bytes, $at, $byte, $what) = @$b;
            my $v = eval { decode1($type, 20, $bytes, $enc) };
            my $e = $@;
            check(!defined $v && ref $e eq 'HASH' && $e->{col} == 0 && $e->{byte} == $byte
                  && $e->{at} == $at && defined $e->{kind},
                "$tn ($en) refuses $what: byte and offset reported");
        }
    }
}

# ---- 2. whole answers through a socket pair ----------------------------------
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub ready { msg('Z') }
sub tag { msg('C', "$_[0]\0") . ready() }
# Row descriptor ('T') and dbos descriptor ('X') of the columns (name, type, size).
sub answer_rows {
    my ($cols, @rows) = @_;
    my $t = pack('n', scalar @$cols);
    $t .= "$_->[0]\0" . pack('l> n l> C', 1043, -1, -1, 0) for @$cols;
    my $x = pack('l>9', 0, 0, 0, 0, 0, 0, 2, 0, scalar @$cols);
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
# A text row answer ('T' + 'D'): columns (name, oid), rows of byte values.
sub answer_text {
    my ($cols, @rows) = @_;
    my $t = pack('n', scalar @$cols);
    $t .= "$_->[0]\0" . pack('l> n l> C', $_->[1], -1, -1, 0) for @$cols;
    my $out = msg('T', $t);
    for my $r (@rows) {
        my $n = @$r;
        my $bm = "\0" x int(($n + 7) / 8);
        my $vals = '';
        for my $i (0 .. $n - 1) {
            next unless defined $r->[$i];
            vec($bm, int($i / 8) * 8 + (7 - $i % 8), 1) = 1;
            $vals .= pack('l>', 4 + length $r->[$i]) . $r->[$i];
        }
        $out .= msg('D', $bm . $vals);
    }
    return $out . msg('C', 'SELECT ' . scalar(@rows) . "\0") . ready();
}
my $one = answer_text([['?COLUMN?', 23]], ['1']);

my @PEERS;
sub fake_client {
    my ($enc, @answers) = @_;
    socketpair(my $a, my $b, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
    $_->autoflush(1) for $a, $b;
    syswrite($b, join '', @answers) or die "write: $!";
    my $c = bless { s => $a, rbuf => '', rpos => 0, busy => 0, running => 0, host => 'fake',
                    last_update_count => -1, backend_pid => 4242, backend_key => 1,
                    char_varchar_encoding => $enc }, 'Smart::Wire::Client';
    push @PEERS, $b;
    return ($c, $b);
}
sub sent_sql {
    my $peer = shift;
    my $buf = '';
    $peer->blocking(0);
    while (defined(my $n = sysread($peer, $buf, 65536, length $buf))) { last unless $n }
    $peer->blocking(1);
    return [ $buf =~ /P\xff\xff\xff\xff(.*?)\0/gs ];
}

my $ncols = [['ID', $SW->SW_VARCHAR, 8], ['NAME', $SW->SW_NVARCHAR, 20]];
my $nv_bad = answer_rows($ncols, ['1', $TEXTB], ['2', "caf\xE9"], ['3', 'ok']);
my $jcols = [['ID', $SW->SW_VARCHAR, 8], ['DOC', $SW->SW_JSON, 64]];
my $js_bad = answer_rows($jcols, ['1', '{"a":1}'], ['2', "{\"a\":\"\xFF\"}"]);
my $tcols = [['A', 23], ['B', 1043]];
my $tx_bad = answer_text($tcols, ['1', 'ok'], ['2', "ab\xC3"], ['3', 'ok']);

for my $case (['NVARCHAR table row', $nv_bad, qr/column 2 \(NAME\).*NCHAR, NVARCHAR or JSON.*0xe9 at byte offset 3/],
              ['JSON table row', $js_bad, qr/column 2 \(DOC\).*NCHAR, NVARCHAR or JSON.*0xff at byte offset 6/],
              ['text row', $tx_bad, qr/column 2 \(B\).*text-format.*0xc3 at byte offset 2/]) {
    my ($what, $answer, $re) = @$case;
    for my $enc ('latin9', 'utf8') {
        my $cancels = 0;
        no warnings 'redefine';
        local *Smart::Wire::Client::_send_cancel = sub { $cancels++; 1 };
        my ($c) = fake_client($enc, $answer, $one);
        my $ok = eval { $c->query('SELECT * FROM I1001'); 1 };
        my $e = $@;
        check(!$ok, "$what ($enc): invalid UTF-8 raises");
        check(ref $e && $e->can('sqlstate') && ($e->sqlstate // '') eq '22021', "$what ($enc): SQLSTATE 22021");
        check("$e" =~ $re, "$what ($enc): the error names the column and the byte: $e");
        check("$e" !~ /char_varchar_encoding/, "$what ($enc): the error does not blame char_varchar_encoding");
        check($cancels == 0, "$what ($enc): no cancel; the driver read the answer to its end");
        check(!$c->{busy} && $c->{s}, "$what ($enc): the connection is idle and open");
        my $r = eval { $c->query('SELECT 1') };
        check($r && $r->{rows}[0][0] eq '1', "$what ($enc): the next query works");
    }
}
{   # A valid text row reads unchanged, with the utf8 flag on.
    my ($c) = fake_client('latin9', answer_text($tcols, ['1', $TEXTB]));
    my $r = eval { $c->query('SELECT 1, N') };
    check($r && $r->{rows}[0][1] eq $TEXT && utf8::is_utf8($r->{rows}[0][1]), 'text row: valid UTF-8 reads');
}
{   # A stream gives the rows before the bad text row, then 22021.
    my ($c) = fake_client('latin9', $tx_bad, $one);
    my $st = $c->query_stream('SELECT 1, N');
    my $r1 = $st->next_row;
    check($r1 && $r1->[1] eq 'ok', 'stream text row: the row before the bad one arrives');
    my $ok = eval { $st->next_row; 1 };
    my $e = $@;
    check(!$ok && ref $e && ($e->sqlstate // '') eq '22021', 'stream text row: the bad row raises 22021');
    my $r = eval { $c->query('SELECT 1') };
    check($r && $r->{rows}[0][0] eq '1', 'stream text row: the next query works');
}

# ---- 3. the transaction rule ---------------------------------------------------
{   # BEGIN; a decode error; the transaction stays active and COMMIT commits.
    my ($c, $peer) = fake_client('latin9', tag('BEGIN'), $nv_bad, tag('INSERT 0 1'), tag('COMMIT'));
    $c->query('BEGIN');
    my $ok = eval { $c->query('SELECT * FROM I1001'); 1 };
    check(!$ok && ref $@ && ($@->sqlstate // '') eq '22021', 'tx: the SELECT raises 22021');
    check($c->transaction_status eq 'active', 'tx: still active after the decode error (got '
        . $c->transaction_status . ')');
    my $ins = eval { $c->query('INSERT INTO I1001 VALUES (4)'); 1 };
    check($ins, 'tx: the next statement runs' . ($ins ? '' : ": $@"));
    my $com = eval { $c->query('COMMIT'); 1 };
    check($com && $c->transaction_status eq 'idle', 'tx: COMMIT commits' . ($com ? '' : ": $@"));
    my $sql = sent_sql($peer);
    check("@$sql" eq 'BEGIN SELECT * FROM I1001 INSERT INTO I1001 VALUES (4) COMMIT',
        "tx: the client sent COMMIT, not ROLLBACK (sent: @$sql)");
}
{   # A decode error in a text row, then a server error: the server error wins.
    my $div = msg('E', "ERROR:  Division by zero\n\0") . ready();
    (my $answer = $tx_bad) =~ s/C\xff\xff\xff\xff.*\z//s;
    my ($c) = fake_client('latin9', tag('BEGIN'), $answer . $div, tag('ROLLBACK'), $one);
    $c->query('BEGIN');
    my $ok = eval { $c->query('SELECT 1, N'); 1 };
    my $e = $@;
    check(!$ok && "$e" =~ /Division by zero/ && "$e" !~ /22021/
          && (!ref $e || ($e->sqlstate // '') ne '22021'), "tx + server error: the server error wins: $e");
    check($c->transaction_status eq 'failed', 'tx + server error: the transaction is failed');
    $c->query('ROLLBACK');
    my $r = eval { $c->query('SELECT 1') };
    check($r && $c->transaction_status eq 'idle', 'tx + server error: after ROLLBACK the connection works');
}

# ---- 4. rows that the caller never fetches never raise -------------------------
for my $case (['NVARCHAR', answer_rows($ncols, ['1', 'ok'], ['2', 'ok'], ['3', "caf\xE9"])],
              ['text row', answer_text($tcols, ['1', 'ok'], ['2', 'ok'], ['3', "\xFF"])]) {
    my ($what, $answer) = @$case;
    my $cancels = 0;
    no warnings 'redefine';
    local *Smart::Wire::Client::_send_cancel = sub { $cancels++; 1 };
    my ($c) = fake_client('latin9', $answer, $one);
    my $st = $c->query_stream('SELECT * FROM I1001');
    $st->next_row;
    my $ok = eval { $st->finish; 1 };
    check($ok, "$what stream finish: no error for an unread bad row" . ($ok ? '' : ": $@"));
    check($cancels == 0, "$what stream finish: no cancel");
    my $r = eval { $c->query('SELECT 1') };
    check($r && $r->{rows}[0][0] eq '1', "$what stream finish: the connection is usable");
}

# ---- 5. DBI ---------------------------------------------------------------------
{
    no warnings 'redefine';
    my ($c) = fake_client('latin9', $nv_bad, $one, $tx_bad, $one);
    local *Smart::Wire::Client::connect = sub { $c };
    local *Smart::Wire::Client::disconnect = sub { 1 };
    my $dbh = DBI->connect('dbi:SmartWire:host=h;database=D', 'u', 'p', { RaiseError => 1, PrintError => 0 });
    for my $what ('NVARCHAR', 'text row') {
        my $ok = eval { $dbh->selectall_arrayref('SELECT * FROM I1001'); 1 };
        check(!$ok && ($dbh->state // '') eq '22021' && ($dbh->errstr // '') =~ /column 2 \((NAME|B)\)/,
            "DBI $what: the fetch dies with state 22021: " . ($dbh->errstr // ''));
        my ($v) = $dbh->selectrow_array('SELECT 1');
        check(($v // '') eq '1', "DBI $what: the next statement works");
    }
}

print $f ? "$f FAILED\n" : "all passed\n";
exit($f ? 1 : 0);

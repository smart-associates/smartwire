#!/usr/bin/env perl
# Test for #1063 (docs/session-settings.md 9.11): JSON, JSONB and JSONPATH
# values have no fixed wire encoding. NPS 11.2 sends LATIN9 bytes when every
# character of the value exists in LATIN9, and the UTF-8 bytes of the whole
# value otherwise. Before the fix the driver decoded them as strict UTF-8,
# so a JSON value with an accent that fits LATIN9 failed with 22021.
# The rule: decode UTF-8; if the bytes are not valid UTF-8, decode LATIN9;
# never raise 22021. The option json_encoding (auto, utf8, latin9) forces
# one decode. Offline: dbos decode calls and whole answers over a socket pair.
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

my $SW = 'Smart::Wire::Client';
my %TYPES = (JSON => [$SW->SW_JSON, 2652], JSONB => [$SW->SW_JSONB, 2653], JSONPATH => [$SW->SW_JSONPATH, 2654]);

# The bytes that NPS 11.2 sent for these values (#1063, measured live).
my $L9_BYTES   = "{\"a\":\"\xE9\xA4\"}";                       # é€ in LATIN9
my $L9_TEXT    = '{"a":"é€"}';
my $U8_TEXT    = '{"a":"é€ż"}';
(my $U8_BYTES  = $U8_TEXT) =~ s/(.)/$1/g; utf8::encode($U8_BYTES);
my $BOTH_BYTES = "\xC3\xA9";                                  # valid UTF-8, and 2 LATIN9 characters

# ---- 1. the option ------------------------------------------------------------
check(Smart::Wire::Client::_json_encoding(undef) eq 'auto', 'option: the default is auto');
for my $p (['AUTO', 'auto'], [' utf-8 ', 'utf8'], ['UTF8', 'utf8'], ['Latin9', 'latin9'],
           ['latin-9', 'latin9'], ['ISO-8859-15', 'latin9']) {
    check(Smart::Wire::Client::_json_encoding($p->[0]) eq $p->[1], "option: '$p->[0]' is $p->[1]");
}
for my $bad ('', 'latin1', 'utf16', 'x', []) {
    my $ok = eval { Smart::Wire::Client::_json_encoding($bad); 1 };
    check(!$ok && $@ =~ /invalid json_encoding .*no connection was opened/, "option: '$bad' is refused");
}
{   # An unknown value fails the connect before any I/O (no listener is needed).
    my $ok = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => 1, database => 'D',
                        user => 'u', password => 'p', json_encoding => 'ebcdic'); 1 };
    check(!$ok && $@ =~ /invalid json_encoding 'ebcdic'/, "connect: an unknown value fails before the connect ($@)");
    my $dbh = DBI->connect('dbi:SmartWire:host=127.0.0.1;port=1;database=D;json_encoding=ebcdic', 'u', 'p',
                           { RaiseError => 0, PrintError => 0 });
    check(!$dbh && ($DBI::errstr // '') =~ /invalid json_encoding 'ebcdic'/, 'DBI: the DSN key json_encoding reaches the driver');
    $dbh = DBI->connect('dbi:SmartWire:host=127.0.0.1;port=1;database=D', 'u', 'p',
                        { RaiseError => 0, PrintError => 0, sw_json_encoding => 'ebcdic' });
    check(!$dbh && ($DBI::errstr // '') =~ /invalid json_encoding 'ebcdic'/, 'DBI: the attribute sw_json_encoding reaches the driver');
}

# ---- 2. the dbos decode of each type -------------------------------------------
sub desc1 {
    my ($type, $size) = @_;
    return pack('l>9', 0, 0, 0, 0, 0, 0, 2, 0, 1) . pack('l>9', $type, $size, 0, 0, 0, 0, 0, 0, 0);
}
sub varying { my $s = shift; my $v = pack('v', 2 + length $s) . $s; $v .= "\0" if length($v) % 2; $v }
sub decode1 {
    my ($type, $bytes, $mode) = @_;
    my $rec = "\0\0" . varying($bytes);
    my $d = Smart::Wire::Client::_dbos_parse(desc1($type, 64));
    return Smart::Wire::Client::_dbos_decode($d, pack('l>', length $rec) . $rec, 1, 'latin9', $mode)->[0];
}
my @invalid = ("caf\xE9", "\x80abc", "ab\xC3", "\xC0\xAF", "x\xED\xA0\x80", "\xF4\x90\x80\x80", "\xFF");
for my $tn (sort keys %TYPES) {
    my $type = $TYPES{$tn}[0];
    for my $mode (undef, 'auto') {
        my $mn = $mode // 'no option';
        check(decode1($type, $U8_BYTES, $mode) eq $U8_TEXT, "$tn ($mn): UTF-8 bytes read as UTF-8");
        check(decode1($type, $L9_BYTES, $mode) eq $L9_TEXT, "$tn ($mn): LATIN9 bytes read as LATIN9 (é and €)");
        check(decode1($type, $BOTH_BYTES, $mode) eq 'é', "$tn ($mn): bytes valid in both read as UTF-8 (the documented limit)");
        check(decode1($type, '{"a":1}', $mode) eq '{"a":1}', "$tn ($mn): ASCII reads");
        for my $b (@invalid) {
            my $v = eval { decode1($type, $b, $mode) };
            check(defined $v && length($v) == length($b), "$tn ($mn): never raises for bytes " . unpack('H*', $b));
        }
    }
    check(decode1($type, $L9_BYTES, 'latin9') eq $L9_TEXT, "$tn (latin9): LATIN9 bytes read");
    check(decode1($type, $BOTH_BYTES, 'latin9') eq 'Ã©', "$tn (latin9): the option forces LATIN9");
    check(decode1($type, $U8_BYTES, 'utf8') eq $U8_TEXT, "$tn (utf8): UTF-8 bytes read");
    my $v = eval { decode1($type, $L9_BYTES, 'utf8') };
    my $e = $@;
    check(!defined $v && ref $e eq 'HASH' && $e->{byte} == 0xE9 && $e->{at} == 6
          && $e->{kind} =~ /JSON/ && $e->{hint} =~ /json_encoding/, "$tn (utf8): invalid bytes are refused with the byte and the offset");
}

# ---- 3. whole answers through a socket pair --------------------------------------
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub answer_rows {    # a table answer: 'T', 'X', 'Y' rows; columns (name, dbos type)
    my ($cols, @rows) = @_;
    my $t = pack('n', scalar @$cols);
    $t .= "$_->[0]\0" . pack('l> n l> C', 1043, -1, -1, 0) for @$cols;
    my $x = pack('l>9', 0, 0, 0, 0, 0, 0, 2, 0, scalar @$cols);
    $x .= pack('l>9', $cols->[$_][1], 64, 0, $_, $_, 0, 0, 0, 0) for 0 .. $#$cols;
    my $out = msg('T', $t) . msg('X', $x);
    for my $r (@rows) {
        my $rec = "\0\0" . join '', map { varying($_) } @$r;
        $out .= msg('Y', pack('l>', length $rec) . $rec);
    }
    return $out . msg('C', 'SELECT ' . scalar(@rows) . "\0") . msg('Z');
}
sub answer_text {    # a text-row answer: 'T', 'D' rows; columns (name, oid)
    my ($cols, @rows) = @_;
    my $t = pack('n', scalar @$cols);
    $t .= "$_->[0]\0" . pack('l> n l> C', $_->[1], -1, -1, 0) for @$cols;
    my $out = msg('T', $t);
    for my $r (@rows) {
        my $bm = "\0" x int((@$r + 7) / 8);
        my $vals = '';
        for my $i (0 .. $#$r) {
            vec($bm, int($i / 8) * 8 + (7 - $i % 8), 1) = 1;
            $vals .= pack('l>', 4 + length $r->[$i]) . $r->[$i];
        }
        $out .= msg('D', $bm . $vals);
    }
    return $out . msg('C', 'SELECT ' . scalar(@rows) . "\0") . msg('Z');
}
my $ONE = answer_text([['?COLUMN?', 23]], ['1']);
my @PEERS;
sub fake_client {
    my ($mode, @answers) = @_;
    socketpair(my $a, my $b, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
    $_->autoflush(1) for $a, $b;
    syswrite($b, join '', @answers) or die "write: $!";
    my $c = bless { s => $a, rbuf => '', rpos => 0, busy => 0, running => 0, host => 'fake',
                    last_update_count => -1, backend_pid => 4242, backend_key => 1,
                    char_varchar_encoding => 'latin9', json_encoding => $mode }, 'Smart::Wire::Client';
    push @PEERS, $b;
    return $c;
}
for my $tn (sort keys %TYPES) {
    my ($type, $oid) = @{ $TYPES{$tn} };
    my %answers = (
        'table row' => answer_rows([['ID', $SW->SW_VARCHAR], ['DOC', $type]], ['1', $L9_BYTES], ['2', $U8_BYTES]),
        'text row'  => answer_text([['ID', 23], ['DOC', $oid]], ['1', $L9_BYTES], ['2', $U8_BYTES]),
    );
    for my $path (sort keys %answers) {
        {   # auto: both rows read; nothing raises.
            my $c = fake_client('auto', $answers{$path});
            my $r = eval { $c->query('SELECT * FROM T') };
            check($r && $r->{rows}[0][1] eq $L9_TEXT && $r->{rows}[1][1] eq $U8_TEXT,
                "$tn $path (auto): the LATIN9 value and the UTF-8 value both read ($@)");
        }
        {   # utf8: the LATIN9 row raises 22021 at the end of the answer, with
            # no cancel; inside a transaction the transaction stays usable.
            my $cancels = 0;
            no warnings 'redefine';
            local *Smart::Wire::Client::_send_cancel = sub { $cancels++; 1 };
            my $c = fake_client('utf8', $answers{$path}, $ONE);
            @$c{qw(in_tx tx_failed)} = (1, 0);
            my $ok = eval { $c->query('SELECT * FROM T'); 1 };
            my $e = $@;
            check(!$ok && ref $e && ($e->sqlstate // '') eq '22021', "$tn $path (utf8): SQLSTATE 22021");
            check("$e" =~ /column 2 \(DOC\).*JSON, JSONB or JSONPATH.*0xe9 at byte offset 6.*json_encoding/
                  && "$e" !~ /char_varchar_encoding/, "$tn $path (utf8): the error names the column, the byte and the option: $e");
            check($cancels == 0 && !$c->{busy} && $c->{s}, "$tn $path (utf8): no cancel, the connection is idle and open");
            check($c->transaction_status eq 'active', "$tn $path (utf8): a decode error does not fail the transaction");
            my $r = eval { $c->query('SELECT 1') };
            check($r && $r->{rows}[0][0] eq '1', "$tn $path (utf8): the next query works");
        }
        {   # utf8, stream: a row that the caller never fetches never raises.
            my @rows = (['1', '{"a":"ok"}'], ['2', $L9_BYTES]);
            my $c = fake_client('utf8', ($path eq 'table row'
                ? answer_rows([['ID', $SW->SW_VARCHAR], ['DOC', $type]], @rows)
                : answer_text([['ID', 23], ['DOC', $oid]], @rows)), $ONE);
            my $st = $c->query_stream('SELECT * FROM T');
            my $r1 = $st->next_row;
            check($r1 && $r1->[1] eq '{"a":"ok"}', "$tn $path (utf8, stream): the first row arrives");
            check(eval { $st->finish; 1 }, "$tn $path (utf8, stream): a bad row that was never fetched does not raise ($@)");
        }
        {   # latin9: forced.
            my $c = fake_client('latin9', $answers{$path});
            my $r = eval { $c->query('SELECT * FROM T') };
            check($r && $r->{rows}[0][1] eq $L9_TEXT && $r->{rows}[1][1] ne $U8_TEXT,
                "$tn $path (latin9): every value is read as LATIN9");
        }
    }
}
{   # NVARCHAR stays strict UTF-8 in every json_encoding mode.
    my $c = fake_client('latin9', answer_rows([['ID', $SW->SW_VARCHAR], ['N', $SW->SW_NVARCHAR]], ['1', "caf\xE9"]), $ONE);
    my $ok = eval { $c->query('SELECT * FROM T'); 1 };
    check(!$ok && "$@" =~ /22021/ && "$@" =~ /NCHAR or NVARCHAR/, "NVARCHAR stays strict UTF-8: $@");
}

if ($f) { print "FAILED: $f check(s)\n"; exit 1 }
print "[OK] json_encoding_1063_test\n";

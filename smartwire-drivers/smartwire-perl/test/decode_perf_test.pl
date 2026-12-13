#!/usr/bin/env perl
# Decode-speed pass: the faster row decode must give the same values as
# before for every type, and the fast NUMERIC path must make no Math::BigInt
# object (that object cost about 90 us a value and was the main cost of a
# SELECT * over 1.5 million rows). The expected texts are fixed literals, and
# a reference (the old BigInt code) checks 2000 pseudo-random NUMERIC values.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Math::BigInt;
use Smart::Wire::Client;
my $f = 0;
sub is_ { my ($got, $want, $l) = @_; $got //= 'undef'; return if $got eq $want; warn "FAILED $l: got [$got] want [$want]\n"; $f++ }
sub C { my $n = "Smart::Wire::Client::$_[0]"; no strict 'refs'; return &$n() }

sub decode1 {
    my ($type, $size, $bytes, $fixed, $enc) = @_;
    my $desc = pack('l>9', 0, 0, 0, 0, 0, 0, ($fixed ? 2 + length $bytes : 2), 0, 1)
             . pack('l>9', $type, $size, 0, ($fixed ? 2 : 0), 0, 0, 0, ($fixed ? 1 : 0), 0);
    my $d = Smart::Wire::Client::_dbos_parse($desc);
    my $rec = "\0\0" . $bytes;
    return Smart::Wire::Client::_dbos_decode($d, pack('l>', length $rec) . $rec, 1, $enc)->[0];
}
sub varying { my $s = shift; return pack('v', 2 + length $s) . $s }

# ---- NUMERIC: words are 32-bit little-endian, most significant word first.
sub numw { my ($v, $words) = @_;     # $v is a Math::BigInt
    my $m = Math::BigInt->new(2)->bpow(32 * $words);
    my $u = $v->is_neg ? $v->copy->badd($m) : $v->copy;
    my @w;
    for (1 .. $words) { my $lo = $u->copy->bmod(4294967296); unshift @w, $lo->numify; $u->brsft(32) }
    return pack('V*', @w);
}
sub num { my ($digits, $prec, $scale) = @_;
    my $words = $prec <= 9 ? 1 : $prec <= 18 ? 2 : 4;
    decode1(C('SW_NUMERIC'), ($prec << 8) | $scale, numw(Math::BigInt->new($digits), $words), 1) }

is_(num('0', 18, 4), '0.0000', 'numeric zero');
is_(num('1', 18, 4), '0.0001', 'numeric 0.0001');
is_(num('-1', 18, 4), '-0.0001', 'numeric -0.0001');
is_(num('-5000000000', 18, 4), '-500000.0000', 'numeric -500000');
is_(num('999999999999999999', 18, 4), '99999999999999.9999', 'numeric 18 digits max');
is_(num('-999999999999999999', 18, 4), '-99999999999999.9999', 'numeric 18 digits min');
is_(num('999999999999999999', 18, 0), '999999999999999999', 'numeric scale 0');
is_(num('-2147483648', 18, 0), '-2147483648', 'numeric 2^31 negative (2 words)');
is_(num('2147483648', 18, 0), '2147483648', 'numeric 2^31 (2 words)');
is_(num('4294967296', 18, 0), '4294967296', 'numeric 2^32');
is_(num('-4294967297', 18, 2), '-42949672.97', 'numeric -2^32-1');
is_(num('123456789', 9, 2), '1234567.89', 'numeric 1 word');
is_(num('-999999999', 9, 3), '-999999.999', 'numeric 1 word negative');
is_(num('-5', 9, 3), '-0.005', 'numeric 1 word small negative');
is_(num('99999999999999999999999999999999999999', 38, 10), '9999999999999999999999999999.9999999999', 'numeric 38 digits');
is_(num('-99999999999999999999999999999999999999', 38, 0), '-99999999999999999999999999999999999999', 'numeric 38 digits negative');

# Reference: the old code, with Math::BigInt for every width.
sub ref_num { my ($acc, $scale) = @_; my $s = $acc->bstr; return $s unless $scale;
    my $neg = $s =~ s/^-//; $s = ('0' x ($scale + 1 - length $s)) . $s if length($s) <= $scale;
    my $sp = length($s) - $scale; return ($neg ? '-' : '') . substr($s, 0, $sp) . '.' . substr($s, $sp) }
my $seed = 12345; sub rnd { $seed = ($seed * 1103515245 + 12345) % 2147483648; $seed }
for my $n (1 .. 2000) {
    my $prec  = (9, 18, 12, 17)[$n % 4];
    my $scale = $n % 6;
    my $digits = join '', map { rnd() % 10 } 1 .. (1 + rnd() % $prec);
    $digits = "-$digits" if $n % 3 == 0;
    my $v = Math::BigInt->new($digits);
    is_(num($digits, $prec, $scale), ref_num($v, $scale), "numeric random $n [$digits p$prec s$scale]");
}

# ---- guard: no Math::BigInt object for up to 18 digits.
{
    my @enc = (numw(Math::BigInt->new('123456789012345678'), 2), numw(Math::BigInt->new('-42'), 1),
               numw(Math::BigInt->new('123456789012345678901234567890'), 4));
    my $made = 0;
    no warnings 'redefine';
    my $orig = \&Math::BigInt::new;
    local *Math::BigInt::new = sub { $made++; goto &$orig };
    decode1(C('SW_NUMERIC'), (18 << 8) | 4, $enc[0], 1);
    decode1(C('SW_NUMERIC'), (9 << 8) | 2, $enc[1], 1);
    is_($made, 0, 'NUMERIC up to 18 digits makes no Math::BigInt object');
    decode1(C('SW_NUMERIC'), (38 << 8) | 4, $enc[2], 1);
    is_($made > 0 ? 'bigint' : 'none', 'bigint', 'NUMERIC of 38 digits still uses Math::BigInt');
}

# ---- DATE and TIMESTAMP, also before 1970 and BC
my $j2000 = Smart::Wire::Client::_date2j(2000, 1, 1);
sub day { Smart::Wire::Client::_date2j(@_) - $j2000 }
sub date { decode1(C('SW_DATE'), 4, pack('l<', day(@_)), 1) }
my $DAY = 86_400_000_000;
sub ts { my ($y, $m, $d, $us) = @_; decode1(C('SW_TIMESTAMP'), 8, pack('q<', day($y, $m, $d) * $DAY + $us), 1) }
is_(date(1969, 12, 31), '1969-12-31', 'date 1969-12-31');
is_(date(1900, 1, 1), '1900-01-01', 'date 1900');
is_(date(1970, 1, 1), '1970-01-01', 'date 1970');
is_(date(2000, 1, 1), '2000-01-01', 'date 2000');
is_(date(2000, 1, 1), '2000-01-01', 'date again (cache)');
is_(date(9999, 12, 31), '9999-12-31', 'date max');
is_(date(-43, 3, 15), '0044-03-15 BC', 'date BC');
is_(ts(1969, 12, 31, 23 * 3600e6 + 59 * 60e6 + 59e6 + 999999), '1969-12-31 23:59:59.999999', 'timestamp before 1970 with microseconds');
is_(ts(1969, 12, 31, 0), '1969-12-31 00:00:00', 'timestamp midnight before 1970');
is_(ts(2000, 1, 1, 1), '2000-01-01 00:00:00.000001', 'timestamp 1 us');
is_(ts(2024, 2, 29, 123456), '2024-02-29 00:00:00.123456', 'timestamp leap day');
is_(ts(-43, 3, 15, 12 * 3600e6), '0044-03-15 12:00:00 BC', 'timestamp BC');
is_(decode1(C('SW_TIMESTAMP'), 8, pack('q<', -1), 1), '1999-12-31 23:59:59.999999', 'timestamp -1 us');

# ---- text: LATIN9 (the 8 changed bytes), UTF-8, ASCII
is_(decode1(C('SW_VARCHAR'), 40, varying("abc"), 0, 'latin9'), 'abc', 'latin9 ascii');
is_(decode1(C('SW_VARCHAR'), 40, varying("\xA4 \xA6\xA8\xB4\xB8\xBC\xBD\xBE \xE9"), 0, 'latin9'),
    "\x{20AC} \x{160}\x{161}\x{17D}\x{17E}\x{152}\x{153}\x{178} \x{e9}", 'latin9 changed bytes');
is_(decode1(C('SW_VARCHAR'), 40, varying("caf\xE9 \xFF \xA3"), 0, 'latin9'), "caf\x{e9} \x{ff} \x{a3}", 'latin9 other high bytes');
is_(decode1(C('SW_VARCHAR'), 40, varying("caf\xC3\xA9 \xE2\x82\xAC"), 0, 'utf8'), "caf\x{e9} \x{20ac}", 'varchar utf8');
is_(decode1(C('SW_VARCHAR'), 40, varying("plain ascii"), 0, 'utf8'), 'plain ascii', 'varchar utf8 ascii');
is_(utf8::is_utf8(decode1(C('SW_VARCHAR'), 40, varying("plain"), 0, 'utf8')) ? 1 : 0, 1, 'utf8 ascii value has the utf8 flag');
is_(decode1(C('SW_NVARCHAR'), 40, varying("\xE6\x97\xA5\xE6\x9C\xAC \xF0\x9F\x98\x80"), 0), "\x{65e5}\x{672c} \x{1f600}", 'nvarchar multibyte');
is_(decode1(C('SW_NVARCHAR'), 40, varying("nv123"), 0), 'nv123', 'nvarchar ascii');
is_(decode1(C('SW_VARCHAR'), 40, varying(""), 0, 'latin9'), '', 'empty varchar');
{
    my $r = eval { decode1(C('SW_NVARCHAR'), 40, varying("bad\xFF"), 0); 1 };
    is_($r ? 'no error' : (ref $@ eq 'HASH' ? 'hash error' : "other: $@"), 'hash error', 'invalid UTF-8 in NVARCHAR still dies with the column');
    $r = eval { decode1(C('SW_VARCHAR'), 40, varying("bad\xC3"), 0, 'utf8'); 1 };
    is_($r ? 'no error' : (ref $@ eq 'HASH' ? 'hash error' : "other: $@"), 'hash error', 'invalid UTF-8 in VARCHAR (utf8 mode) still dies');
}

# ---- numbers and boolean
is_(decode1(C('SW_INT'), 4, pack('l<', -2147483648), 1), '-2147483648', 'int min');
is_(decode1(C('SW_INT8'), 8, pack('q<', -9223372036854775807 - 1), 1), '-9223372036854775808', 'bigint min');
is_(decode1(C('SW_INT8'), 8, pack('q<', 9223372036854775807), 1), '9223372036854775807', 'bigint max');
is_(decode1(C('SW_DOUBLE'), 8, pack('d<', 1.0000000000000002), 1), '1.0000000000000002', 'double 17 digits');
is_(decode1(C('SW_BOOL'), 1, pack('C', 1), 1), 'true', 'boolean true');
is_(decode1(C('SW_BOOL'), 1, pack('C', 0), 1), 'false', 'boolean false');

# ---- NULL, by the bitmap of a row with nulls_allowed
{
    my $desc = pack('l>9', 0, 1, 0, 0, 0, 0, 12, 0, 2)
             . pack('l>9', C('SW_INT'), 4, 0, 4, 0, 0, 0, 1, 0)
             . pack('l>9', C('SW_INT'), 4, 0, 8, 1, 0, 0, 1, 0);
    my $d = Smart::Wire::Client::_dbos_parse($desc);
    my $rec = pack('v C x', 0, 0x02) . pack('l<', 7) . pack('l<', 99);    # field 1 (phys 1) is NULL
    my $row = Smart::Wire::Client::_dbos_decode($d, pack('l>', length $rec) . $rec, 2);
    is_(defined $row->[1] ? 'defined' : 'undef', 'undef', 'NULL field');
    is_($row->[0], '7', 'field before the NULL');
}
exit($f ? 1 : 0);

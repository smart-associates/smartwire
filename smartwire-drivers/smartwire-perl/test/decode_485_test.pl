#!/usr/bin/env perl
# Regression test (#485): the binary (dbos) row decode must give the same text
# as the server: NCHAR padded to n characters, BC dates, the sign of an
# INTERVAL, REAL as single precision and Infinity. The expected texts are the
# server's own ::varchar output on NPS 11.2.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
my $f = 0;
sub is_ { my ($got, $want, $l) = @_; $got //= 'undef'; return if $got eq $want; warn "FAILED $l: got [$got] want [$want]\n"; $f++ }

# One-row dbos body: descriptor with the given (type, size, fixed, offset)
# fields, then the record. No NULL bitmap (nulls_allowed 0).
sub decode1 {
    my ($type, $size, $bytes, $fixed) = @_;
    my $desc = pack('l>9', 0, 0, 0, 0, 0, 0, ($fixed ? 2 + length $bytes : 2), 0, 1)
             . pack('l>9', $type, $size, 0, ($fixed ? 2 : 0), 0, 0, 0, ($fixed ? 1 : 0), 0);
    my $d = Smart::Wire::Client::_dbos_parse($desc);
    my $rec = "\0\0" . $bytes;
    return Smart::Wire::Client::_dbos_decode($d, pack('l>', length $rec) . $rec, 1)->[0];
}
sub varying { my $s = shift; return pack('v', 2 + length $s) . $s }
my $DAY = 86_400_000_000;
sub iv { my ($us, $mon) = @_; decode1(Smart::Wire::Client::SW_INTERVAL(), 12, pack('q< l<', $us, $mon // 0), 1) }

is_(decode1(Smart::Wire::Client::SW_NCHAR(), 5,  varying('ab'), 0), 'ab   ', 'nchar(5)');
is_(decode1(Smart::Wire::Client::SW_NCHAR(), 20, varying('ab'), 0), 'ab' . ' ' x 18, 'nchar(20)');

my $j2000 = Smart::Wire::Client::_date2j(2000, 1, 1);
my $bc = Smart::Wire::Client::_date2j(-43, 3, 15) - $j2000;    # 44 BC is year -43
is_(decode1(Smart::Wire::Client::SW_DATE(), 4, pack('l<', $bc), 1), '0044-03-15 BC', 'BC date');
is_(decode1(Smart::Wire::Client::SW_DATE(), 4, pack('l<', 0), 1), '2000-01-01', 'AD date');
is_(decode1(Smart::Wire::Client::SW_TIMESTAMP(), 8, pack('q<', $bc * $DAY + 12 * 3600e6), 1),
    '0044-03-15 12:00:00 BC', 'BC timestamp');

is_(iv(-3600e6), '-01:00:00', '-1 hour');
is_(iv(-500_000), '-00:00:00.5', '-0.5 s');
is_(iv(-(2 * 24 + 3) * 3600e6), '-2 days -03:00:00', '-2 days -3 hours');
is_(iv((2 * 24 - 3) * 3600e6), '1 day 21:00:00', '2 days -3 hours');
is_(iv(-21 * 3600e6), '-21:00:00', '-1 day 3 hours');
is_(iv(0, -14), '-1 year -2 mons', '-14 months');
is_(iv(-(3 * 86400 + 4 * 3600 + 5 * 60 + 6) * 1e6, -14), '-1 year -2 mons -3 days -04:05:06', 'all negative');
is_(iv((86400 + 1) * 1e6, 13), '1 year 1 mon 1 day 00:00:01', 'singular forms');
is_(iv(3 * $DAY), '3 days', 'days only');
is_(iv(0), '00:00:00', 'zero');

is_(decode1(Smart::Wire::Client::SW_FLOAT(), 4, pack('f<', 0.1), 1), '0.1', 'real 0.1');
is_(decode1(Smart::Wire::Client::SW_FLOAT(), 4, pack('f<', -1.5e-10), 1), '-1.5e-10', 'real -1.5e-10');
is_(decode1(Smart::Wire::Client::SW_FLOAT(), 4, pack('f<', 2.5), 1), '2.5', 'real 2.5');
is_(decode1(Smart::Wire::Client::SW_FLOAT(), 4, pack('f<', 3), 1), '3', 'real 3');
is_(decode1(Smart::Wire::Client::SW_DOUBLE(), 8, pack('d<', 9**9**9), 1), 'Infinity', 'double infinity');
is_(decode1(Smart::Wire::Client::SW_DOUBLE(), 8, pack('d<', -9**9**9), 1), '-Infinity', 'double -infinity');
is_(decode1(Smart::Wire::Client::SW_DOUBLE(), 8, pack('d<', 0.1), 1), '0.1', 'double 0.1');
exit($f ? 1 : 0);

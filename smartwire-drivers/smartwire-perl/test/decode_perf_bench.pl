#!/usr/bin/env perl
# Timing of the row decode (NOT asserted by CI): one NUMERIC(18,4), DATE and
# TIMESTAMP, DOUBLE and VARCHAR row, decoded many times. Run by hand:
#   perl test/decode_perf_bench.pl [rows]
use strict; use warnings; use FindBin; use lib "$FindBin::Bin/../lib";
use Time::HiRes qw(time); use Smart::Wire::Client;
my $n = shift // 100_000;
my @f = ([Smart::Wire::Client::SW_INT8(), 8, pack('q<', 123456789)], [Smart::Wire::Client::SW_NUMERIC(), (18 << 8) | 4, pack('V2', 5, 7)],
         [Smart::Wire::Client::SW_DOUBLE(), 8, pack('d<', 1.37)], [Smart::Wire::Client::SW_DATE(), 4, pack('l<', 4000)],
         [Smart::Wire::Client::SW_TIMESTAMP(), 8, pack('q<', 4000 * 86_400_000_000 + 3661_000_123)]);
my ($desc, $rec, $off) = (pack('l>9', 0, 0, 0, 0, 0, 0, 2 + 8 + 8 + 8 + 4 + 8, 0, scalar @f), "\0\0", 2);
for my $i (0 .. $#f) { $desc .= pack('l>9', $f[$i][0], $f[$i][1], 0, $off, 0, 0, 0, 1, 0); $off += length $f[$i][2]; $rec .= $f[$i][2] }
my $d = Smart::Wire::Client::_dbos_parse($desc); my $body = pack('l>', length $rec) . $rec;
my $t = time; Smart::Wire::Client::_dbos_decode($d, $body, scalar @f) for 1 .. $n;
printf "%d rows, %.2f us/row\n", $n, (time - $t) / $n * 1e6;

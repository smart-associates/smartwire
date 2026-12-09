#!/usr/bin/env perl
# Regression test (#533): DOUBLE PRECISION must read back as the shortest text
# that gives the same double, and a bound Perl double must keep all digits.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
my $f = 0;
sub is_ { my ($got, $want, $l) = @_; return if $got eq $want; warn "FAILED $l: got [$got] want [$want]\n"; $f++ }
sub dec8 {
    my $x = shift;
    my $desc = pack('l>9', 0, 0, 0, 0, 0, 0, 10, 0, 1) . pack('l>9', 2, 8, 0, 2, 0, 0, 0, 1, 0);
    my $d = Smart::Wire::Client::_dbos_parse($desc);
    my $rec = "\0\0" . pack('d<', $x);
    return Smart::Wire::Client::_dbos_decode($d, pack('l>', length $rec) . $rec, 1)->[0];
}
is_(dec8(1.0000000000000002), '1.0000000000000002', 'read 1.0000000000000002');
is_(dec8(123456789012345.6), '123456789012345.6', 'read 123456789012345.6');
is_(dec8(0.1), '0.1', 'read 0.1');
is_(dec8(3), '3', 'read 3');
is_(dec8(1e300), '1e+300', 'read 1e300');
is_(dec8(0.1 + 0.2), '0.30000000000000004', 'read 0.1+0.2');
is_(Smart::Wire::Client::_literal(0.30000000000000004), " CAST('0.30000000000000004' AS DOUBLE PRECISION)", 'bind 0.30000000000000004');
is_(Smart::Wire::Client::_literal(0.5), " CAST('0.5' AS DOUBLE PRECISION)", 'bind 0.5');
is_(Smart::Wire::Client::_literal(-2.5e-300), " CAST('-2.5e-300' AS DOUBLE PRECISION)", 'bind -2.5e-300');
is_(Smart::Wire::Client::_literal(42), ' 42', 'bind integer');
exit($f ? 1 : 0);

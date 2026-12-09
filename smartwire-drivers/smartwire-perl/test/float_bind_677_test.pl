# Regression test (#677): a Perl double renders as
# CAST('<text>' AS DOUBLE PRECISION), as JDBC does (#268/#358).
# NPS reads a bare number as NUMERIC first; a 17-digit double with a large
# or small exponent failed with "make_const: numeric value out of range".
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
my $failures = 0;
sub check { my ($ok, $what) = @_; unless ($ok) { warn "FAILED $what\n"; $failures++ } }
for my $v (1.7976931348623157e308, 2.2250738585072014e-308, 1.2345678901234567e+38, 0.1, -2.5, 0.0) {
    my $got = Smart::Wire::Client::_literal($v);
    my ($text) = $got =~ /^ CAST\('([^']+)' AS DOUBLE PRECISION\)\z/;
    check(defined $text, "_literal($v) = [$got], want a double cast");
    check(defined $text && $text == $v, "text [" . ($text // '') . "] reads back as $v");
}
# number text with an exponent (typed number) also goes as the cast
check(Smart::Wire::Client::_literal({ value => '1.5e300', type => 'number' })
      eq " CAST('1.5e300' AS DOUBLE PRECISION)", 'typed number with an exponent');
# an integer and a plain decimal text stay bare: NUMERIC keeps its digits
check(Smart::Wire::Client::_literal(7) eq ' 7', 'integer stays bare');
check(Smart::Wire::Client::_literal({ value => '12.50', type => 'number' }) eq ' 12.50', 'plain decimal text stays bare');
# a string still goes quoted
check(Smart::Wire::Client::_literal('1e5') eq "'1e5'", 'string stays quoted');
exit 1 if $failures;
print "[OK] float_bind_677_test\n";

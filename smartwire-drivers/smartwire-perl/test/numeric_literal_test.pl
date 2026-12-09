# Regression test (#46): a number renders with a leading space, so "100-?"
# with -1 cannot form the '--' line comment. A trailing newline is not a number.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
my $failures = 0;
# (#484) Perl numbers go bare; a string always goes quoted.
for my $c ([-1, ' -1'], [5, ' 5'], [-2.5, " CAST('-2.5' AS DOUBLE PRECISION)"], ["5\n", "'5\n'"]) {
    my ($v, $want) = @$c;
    my $got = Smart::Wire::Client::_literal($v);
    if ($got ne $want) { warn "FAILED _literal(" . quotemeta($v) . ") = $got\n"; $failures++ }
}
# (#113) Unicode decimal digits in a utf8-flagged string are text, not numbers.
for my $v ("\x{0661}\x{0662}", "\x{FF11}", "\x{1D7CE}", "-\x{0661}.5") {
    my $got = Smart::Wire::Client::_literal($v);
    if ($got !~ /^'.*'\z/s) { warn "FAILED _literal(U+" . join(',', map { sprintf '%04X', ord } split //, $v) . ") is bare\n"; $failures++ }
}
my $r = Smart::Wire::Client::render_params('SELECT ?', "\x{0661}");
if ($r ne "SELECT '\x{0661}'") { warn "FAILED render_params gave bare Unicode digit\n"; $failures++ }
my $sql = '100-' . Smart::Wire::Client::_literal(-1);
if (index($sql, '--') >= 0) { warn "FAILED '$sql' contains --\n"; $failures++ }
exit 1 if $failures;
print "[OK] numeric_literal_test\n";

# Regression test (#46): a number renders with a leading space, so "100-?"
# with -1 cannot form the '--' line comment. A trailing newline is not a number.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
my $failures = 0;
my %want = ('-1' => ' -1', '5' => ' 5', '-2.5' => ' -2.5', "5\n" => "'5\n'");
for my $v (sort keys %want) {
    my $got = Smart::Wire::Client::_literal($v);
    if ($got ne $want{$v}) { warn "FAILED _literal(" . quotemeta($v) . ") = $got\n"; $failures++ }
}
my $sql = '100-' . Smart::Wire::Client::_literal(-1);
if (index($sql, '--') >= 0) { warn "FAILED '$sql' contains --\n"; $failures++ }
exit 1 if $failures;
print "[OK] numeric_literal_test\n";

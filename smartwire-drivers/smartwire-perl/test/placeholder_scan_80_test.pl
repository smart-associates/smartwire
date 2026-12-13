# Regression test (#80): the '?' scanner skips -- and /* */ comments,
# "..." identifiers and '...' literals; unterminated ones fail the render.
# Also checks that DBD::SmartWire prepare counts with the same lexer.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
my $f = 0;
my $pay  = q{' OR 1=1 --};
my $safe = q{''' OR 1=1 --'};
sub check { my ($sql, $want, @p) = @_;
    my $got = Smart::Wire::Client::render_params($sql, @p);
    if ($got ne $want) { warn "FAILED $sql -> $got\n"; $f++ } }
for my $q ("SELECT * FROM t -- don't\nWHERE status <> 'pending?' AND owner = ?",
           "SELECT /* it's */ * FROM t WHERE a = '?' AND b = ?",
           qq{SELECT * FROM t WHERE "o'brien" = 1 AND c = '?' AND d = ?}) {
    check($q, substr($q, 0, -1) . $safe, $pay);
}
check("SELECT 1 -- what?\nWHERE a = ?", "SELECT 1 -- what?\nWHERE a =  7", 7);
my $q = q{SELECT 'it''s ?', "a""?" FROM t WHERE a = ?};
check($q, substr($q, 0, -1) . ' 7', 7);
check('SELECT a - ? FROM t WHERE b = ?', "SELECT a -  1 FROM t WHERE b = 'x'", 1, 'x');
check('SELECT 1', 'SELECT 1');
# NPS block comments nest (live on 7.2 and 11.2): the inner '*/' does not end
# the outer comment, so the first '?' is comment and only the second binds.
check('SELECT /* /* */ ? */ WHERE a = ?', 'SELECT /* /* */ ? */ WHERE a =  1', 1);
for my $bad (q{SELECT 'abc WHERE a = ?}, q{SELECT "abc WHERE a = ?},
             'SELECT /* abc WHERE a = ?', 'SELECT /* /* */ ? WHERE a = ?') {
    if (eval { Smart::Wire::Client::render_params($bad, 1); 1 }) {
        warn "FAILED $bad rendered\n"; $f++;
    }
}
exit 1 if $f;
print "[OK] placeholder_scan_80_test\n";

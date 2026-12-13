#!/usr/bin/env perl
# Batch B2, item 1 (CATALOG-AND-LOAD.md 5.1 rule 9): every statement scanner
# of the driver ends a '--' comment at the first CR or LF, as NPS does (live
# on NPS 7.2 and 11.2: 'SELECT 1 AS a --x' CR ', 2 AS b' gives two columns).
# A scanner that waits for LF reads the code after a bare CR as comment.
# Scanners: the DDL fragment check (#944), the placeholder scan (#80), the
# SET DATESTYLE guard (#488), the first-keyword scan (#237), the statement
# splitter (#256) and the transaction text check of transaction().
# Offline: no server.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use Smart::Wire::Catalog;

my $failed = 0;
sub check($$) { my ($ok, $msg) = @_; print(($ok ? 'ok' : 'FAILED') . " - $msg\n"); $failed++ unless $ok }
my $CR = "\r";

# (a) The DDL fragment check: a ';' after '--c' CR is code, a second statement.
{
    my $ok = eval { Smart::Wire::Catalog::_check_fragment('adsrc', "x --c$CR; DROP TABLE t\n"); 1 };
    check(!$ok && "$@" =~ /holds a ';' outside a literal/, "fragment: 'x --c CR; DROP TABLE t' is refused (got: " . ($ok ? 'accepted' : "$@") . ')');
    # Control: LF ends the comment too, so the same text with LF is refused.
    my $ok2 = eval { Smart::Wire::Catalog::_check_fragment('adsrc', "x --c\n; DROP TABLE t\n"); 1 };
    check(!$ok2 && "$@" =~ /holds a ';'/, 'fragment: the same text with LF is refused');
    # A comment with no CR or LF after it still runs to the end of the text.
    my $ok3 = eval { Smart::Wire::Catalog::_check_fragment('adsrc', "1 --c"); 1 };
    check(!$ok3 && "$@" =~ /ends inside a '--' comment/, 'fragment: a trailing comment is refused');
    my $ok4 = eval { Smart::Wire::Catalog::_check_fragment('adsrc', "1 --c$CR"); 1 };
    check($ok4, 'fragment: a comment that a CR ends is a whole fragment');
}

# (b) The placeholder scan: a '?' after '--c' CR is bound.
{
    my $out = eval { Smart::Wire::Client::render_params("SELECT 1 --c$CR, ?", 5) };
    check(defined $out && $out eq "SELECT 1 --c$CR, " . Smart::Wire::Client::_literal(5), 'placeholder: a ? after --c CR is bound (got: ' . ($out // "$@") . ')');
    my @pos = eval { Smart::Wire::Client::_placeholder_positions("SELECT ? --?$CR, ?") };
    check("@pos" eq '7 15', "placeholder: the ? inside the comment does not count, the one after CR does (got @pos)");
}

# (c) The injection case: "SELECT 1 --'" CR ", '" LF " ?" with one bound
# value. The server reads the comment to the CR, then a literal ', ' ... that
# never ends. The driver must see the same: an unterminated literal, so it
# refuses and interpolates nothing. A scan to LF would bind the value
# outside any literal, where the server reads it inside one.
{
    my $sql = "SELECT 1 --'$CR, '\n ?";
    my $out = eval { Smart::Wire::Client::render_params($sql, "x' OR 1=1 --") };
    check(!defined $out && "$@" =~ /unterminated string literal/, 'injection: the value is not interpolated; unterminated literal (got: ' . ($out // "$@") . ')');
    my $c = bless { s => 1, notices => [] }, 'Smart::Wire::Client';
    my $sent = 0;
    no warnings 'redefine';
    local *Smart::Wire::Client::_run_query = sub { $sent++; return [] };
    my $ok = eval { $c->query_params($sql, 'v'); 1 };
    check(!$ok && !$sent, 'injection: query_params croaks and sends nothing');
}

# The SET DATESTYLE guard: a SET after '--x' CR ';' is refused.
{
    check(Smart::Wire::Client::_sets_datestyle("SELECT 1 --x$CR;SET DATESTYLE TO DMY"),
          'datestyle: SET DATESTYLE after --x CR ; is seen');
    check(!Smart::Wire::Client::_sets_datestyle("SELECT 1 --x;SET DATESTYLE TO DMY"),
          'datestyle: the same words inside a comment are not code');
}

# The first-keyword scan: the keyword after '--x' CR.
{
    check(Smart::Wire::Client::_first_keyword_is("--x${CR}COMMIT", 'COMMIT'), 'first keyword: COMMIT after --x CR');
    check(Smart::Wire::Client::_first_keyword_is("--x${CR}ROLLBACK", 'ROLLBACK'), 'first keyword: ROLLBACK after --x CR');
}

# The statement splitter: a statement after '--x' CR ';'.
{
    my $h = Smart::Wire::Client::_statement_heads("SELECT 1 --x$CR; DELETE FROM t");
    check($h && "@$h" eq 'SELECT DELETE', 'splitter: two statements (got ' . ($h ? "@$h" : 'undef') . ')');
}

# The transaction text check: COMMIT after '--x' CR inside transaction().
{
    check(Smart::Wire::Client::_ends_transaction("SELECT 1 --x$CR; COMMIT"), 'tx text: COMMIT after --x CR ends the transaction');
    my $c = bless { s => 1, tx_block => 1, notices => [] }, 'Smart::Wire::Client';
    my $sent = 0;
    no warnings 'redefine';
    local *Smart::Wire::Client::_run_query = sub { $sent++; return [] };
    my $ok = eval { $c->query("SELECT 1 --x$CR; COMMIT"); 1 };
    check(!$ok && "$@" =~ /COMMIT or ROLLBACK in the SQL text inside transaction/ && !$sent,
          'tx text: inside transaction() the text is refused and nothing is sent');
}

print $failed ? "$failed checks FAILED\n" : "all checks passed\n";
exit($failed ? 1 : 0);

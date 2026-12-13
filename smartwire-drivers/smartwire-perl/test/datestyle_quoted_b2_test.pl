#!/usr/bin/env perl
# Batch B2 (review of #1126, live on NPS 7.2 and 11.2): NPS accepts
# SET "DATESTYLE" TO 'SQL' and SET "datestyle" TO 'SQL'. Another DateStyle
# breaks the date decode of the driver (#488), so the SET DATESTYLE guard
# must read a double-quoted parameter name by its content (without regard to
# case, "" is one quote) as well as the plain word. Offline: no server.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;

my $failed = 0;
sub check($$) { my ($ok, $msg) = @_; print(($ok ? 'ok' : 'FAILED') . " - $msg\n"); $failed++ unless $ok }
my $G = \&Smart::Wire::Client::_sets_datestyle;

for my $sql (q{SET "DATESTYLE" TO 'SQL'}, q{SET "datestyle" TO 'SQL'}, q{set "DateStyle" to 'SQL'},
             q{SELECT 1; SET SESSION "datestyle" TO 'SQL'}, q{SET DATESTYLE TO 'SQL'},
             # Comments are blanks (review of Node #1114 and .NET #1122).
             q{SET/**/DATESTYLE TO 'SQL'}, qq{SET --x\n"DATESTYLE" TO 'SQL'}, qq{SET --x\r"datestyle" TO 'SQL'},
             q{SET/* a /* nested */ b */"DateStyle" TO 'SQL'}, q{/**/SET/**/SESSION/**/DATESTYLE/**/TO 'SQL'}) {
    check($G->($sql), "refused: $sql");
}
for my $sql (q{SELECT "datestyle" FROM t}, q{SET "DATE""STYLE" TO 'SQL'}, q{SELECT 'SET "datestyle" TO 1'},
             q{SET "datestyles" TO 1}) {
    check(!$G->($sql), "not refused: $sql");
}

# The entry point: query() refuses the text and sends nothing.
{
    my $c = bless { s => 1, notices => [] }, 'Smart::Wire::Client';
    my $sent = 0;
    no warnings 'redefine';
    local *Smart::Wire::Client::_run_query = sub { $sent++; return [] };
    my $ok = eval { $c->query(q{SET "datestyle" TO 'SQL'}); 1 };
    check(!$ok && "$@" =~ /SET DATESTYLE is refused/ && !$sent, 'query: SET "datestyle" croaks and sends nothing');
}

print $failed ? "$failed checks FAILED\n" : "all checks passed\n";
exit($failed ? 1 : 0);

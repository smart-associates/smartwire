#!/usr/bin/env perl
# Batch B2 (NAME TRIM, review of JDBC #1117): white space around a name is
# not part of the name, as in SQL. The ONE fold function trims it, so the
# catalog and the load read "id, name" as ID and NAME. Spaces inside double
# quotes stay. Offline: no server.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Catalog;

my $failed = 0;
sub check($$) { my ($ok, $msg) = @_; print(($ok ? 'ok' : 'FAILED') . " - $msg\n"); $failed++ unless $ok }
my $doc = Smart::Wire::Catalog::document();
my $f = sub { Smart::Wire::Catalog::fold_name($doc, $_[1] // 'UPPERCASE', $_[0]) };

check($f->(' name') eq 'NAME', 'a leading space goes: " name" -> NAME');
check($f->("id \t") eq 'ID', 'a trailing space and TAB go');
check($f->(' NAME ', 'LOWERCASE') eq 'name', 'LOWERCASE: " NAME " -> name');
check($f->(' "a b" ') eq 'a b', 'spaces around a quoted name go, the space inside stays');
check($f->('"  x "') eq '  x ', 'spaces inside the quotes stay');
check($f->('first name') eq 'FIRST NAME', 'a space inside a plain name stays');

# The catalog functions read a name through the same fold: a plain table
# name with spaces around it finds the same object as the bare name.
{
    my $c = bless { s => 1, catalog_nps_version => [11, 2, 1, 10], catalog_identifier_case => 'UPPERCASE' }, 'Smart::Wire::Client';
    my $p = Smart::Wire::Catalog::fold_params($c, { relation => ' orders ', schema => ' admin' });
    check($p->{relation} eq 'ORDERS' && $p->{schema} eq 'ADMIN', 'fold_params: " orders " and " admin" fold to ORDERS and ADMIN');
}

print $failed ? "$failed checks FAILED\n" : "all checks passed\n";
exit($failed ? 1 : 0);

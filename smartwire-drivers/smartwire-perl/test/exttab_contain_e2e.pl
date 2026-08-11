#!/usr/bin/env perl
# Live proof of external-table path containment (GH #5), both generations.
#
# Negative-paired: an allowed unload must still work, and a path outside the
# allowlist must be REFUSED with nothing written. The traversal and
# sibling-sharing-the-prefix cases are explicit, because a naive string-prefix
# check passes both.
#
#   SMARTWIRE_TEST_HOSTS="a,b" perl test/exttab_contain_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Path qw(make_path remove_tree);
use Smart::Wire::Client;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
unless (@hosts) { print "set SMARTWIRE_TEST_HOSTS\n"; exit 2 }
my $failures = 0;

for my $host (@hosts) {
    (my $tag = $host) =~ tr/./_/;
    my $allowed = "/tmp/sw_allowed_" . $$ . "_$tag";   # NB: "$$_" would parse as ${$_}
    my $sibling = "${allowed}evil";        # shares the prefix, is NOT inside
    make_path($allowed, $sibling);
    my $inside = "$allowed/unload.dat";

    my $c = Smart::Wire::Client->connect(
        host => $host, database => 'DEVELOPMENT', user => 'admin',
        password => 'password', local_data_dir => $allowed);
    eval { $c->query('DROP TABLE pl_contain_t') };
    $c->query('CREATE TABLE pl_contain_t (i int, v varchar(10))');
    $c->query("INSERT INTO pl_contain_t VALUES (1, 'a')");

    my $unload = sub {
        my $p = shift;
        "CREATE EXTERNAL TABLE '$p' USING (REMOTESOURCE 'odbc' DELIMITER '|' "
      . "ENCODING 'internal') AS SELECT i, v FROM pl_contain_t";
    };

    if (eval { $c->query($unload->($inside)); 1 }) {
        if (-s $inside) { print "[$host] [OK] unload inside local_data_dir -> written normally\n" }
        else { print "[$host] [FAIL] unload inside -> no data written\n"; $failures++ }
    } else { print "[$host] [FAIL] unload inside -> $@"; $failures++ }

    for my $case (['outside local_data_dir', "/tmp/sw_escape_$$.dat"],
                  ['sibling sharing the prefix', "$sibling/unload.dat"],
                  ['..-traversal', "$allowed/../sw_trav_$$.dat"]) {
        my ($label, $path) = @$case;
        unlink $path if -e $path;
        if (eval { $c->query($unload->($path)); 1 }) {
            print "[$host] [FAIL] $label -> the unload was ALLOWED\n"; $failures++;
        } elsif (index($@, 'outside the configured local_data_dir') >= 0) {
            if (-e $path) { print "[$host] [FAIL] $label -> refused but file created\n"; $failures++ }
            else { print "[$host] [OK] $label -> refused, nothing written\n" }
        } else { print "[$host] [FAIL] $label -> wrong error: $@"; $failures++ }
    }

    # the connection must still be in sync after refusals
    my $r = eval { $c->query('SELECT 1') };
    if ($r && $r->{rows}[0][0] eq '1') { print "[$host] [OK] connection still in sync after refusals\n" }
    else { print "[$host] [FAIL] connection unusable after refusals: $@\n"; $failures++ }

    eval { $c->query('DROP TABLE pl_contain_t') };
    $c->disconnect;
    remove_tree($allowed, $sibling);
}
print $failures == 0 ? "\nall checks passed\n" : "\n$failures CHECK(S) FAILED\n";
exit($failures == 0 ? 0 : 1);

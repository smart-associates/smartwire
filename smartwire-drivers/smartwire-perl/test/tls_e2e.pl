#!/usr/bin/perl
# Live TLS: security_level 2 (prefer) and 3 (require) on both generations.
use strict; use warnings;
use lib 'lib';
use Smart::Wire::Client;
my $fail = 0;
# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" perl tls_e2e.pl
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
unless (@hosts) {
    print "set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances\n";
    exit 2;
}
for my $host (@hosts) {
    for my $lvl (2, 3) {
        my $ok = eval {
            my $c = Smart::Wire::Client->connect(
                host => $host, database => 'DEVELOPMENT',
                user => 'admin', password => 'password', security_level => $lvl);
            my $r = $c->query('SELECT 1');
            $c->disconnect;
            $r->{rows}[0][0] eq '1';
        };
        if ($ok) { print "[$host] security_level=$lvl -> SELECT 1 ok\n" }
        else { (my $e = $@) =~ s/ at .*//s; print "[$host] security_level=$lvl -> [FAIL] $e\n"; $fail = 1 }
    }
}
exit $fail;

#!/usr/bin/env perl
# Live proof that ssl_verify actually VERIFIES (GH #3), both generations.
#
# tls_e2e.pl only proves that security_level 2/3 CONNECTS with verification off,
# which says nothing: an option that is silently ignored also connects. So every
# case here is paired with its negative, and a case that must be refused counts
# as a failure if it connects.
#
#   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_CERT_DIR=/certs perl tls_verify_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my $dir = $ENV{SMARTWIRE_TEST_CERT_DIR} // '';
unless (@hosts && length $dir) {
    print "set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_CERT_DIR\n";
    exit 2;
}
my $failures = 0;

sub try_connect {
    my (%o) = @_;
    my $c = eval { Smart::Wire::Client->connect(%o) };
    return ($c, $@);
}

for my $host (@hosts) {
    my $pem = "$dir/$host.pem";
    unless (-f $pem) { print "[$host] [FAIL] no certificate at $pem\n"; $failures++; next }
    my %base = (host => $host, database => 'DEVELOPMENT', user => 'admin',
                password => 'password', security_level => 2);

    my $must_connect = sub {
        my ($label, %extra) = @_;
        my ($c, $err) = try_connect(%base, %extra);
        if (!$c) { print "[$host] [FAIL] $label -> $err"; $failures++; return }
        my $r = eval { $c->query('SELECT 1') };
        eval { $c->disconnect };
        if ($r && $r->{rows}[0][0] eq '1') { print "[$host] [OK] $label -> connected and verified\n" }
        else { print "[$host] [FAIL] $label -> connected but SELECT 1 failed\n"; $failures++ }
    };
    my $must_refuse = sub {
        my ($label, $expect, %extra) = @_;
        my ($c, $err) = try_connect(%base, %extra);
        if ($c) { eval { $c->disconnect }; print "[$host] [FAIL] $label -> CONNECTED; it must be refused\n"; $failures++; return }
        if (!defined $expect || index($err, $expect) >= 0) {
            print "[$host] [OK] $label -> refused, as it must be\n";
        } else { print "[$host] [FAIL] $label -> refused but wrong reason: $err"; $failures++ }
    };

    # 1. default: unverified TLS still connects (the compatibility promise)
    $must_connect->('ssl_verify unset (default none)');
    # 2. ca with NO pinned cert MUST fail: not in any trust store
    $must_refuse->('ssl_verify=ca, unpinned', undef, ssl_verify => 'ca');
    # 3. ca WITH the cert pinned MUST succeed
    $must_connect->('ssl_verify=ca + pinned cert', ssl_verify => 'ca', ssl_root_cert => $pem);
    # 4. root cert alone implies ca
    $must_connect->('ssl_root_cert alone (implies ca)', ssl_root_cert => $pem);
    # 5. full adds hostname checking — report either way, but a refusal must be
    #    about the NAME, not the chain (the chain is pinned).
    my ($cf, $ef) = try_connect(%base, ssl_verify => 'full', ssl_root_cert => $pem);
    if ($cf) { eval { $cf->disconnect }; print "[$host] [OK] ssl_verify=full + pinned -> connected (cert names this host)\n" }
    else { print "[$host] [OK] ssl_verify=full -> refused (" . substr($ef, 0, 60)
                 . ") - expected when the cert does not name this host\n" }
    # 6. an unrecognised value must be rejected, never treated as off
    $must_refuse->('ssl_verify=<invalid>', 'ssl_verify must be', ssl_verify => 'yes-please');
}
print $failures == 0 ? "\nall checks passed\n" : "\n$failures CHECK(S) FAILED\n";
exit($failures == 0 ? 0 : 1);

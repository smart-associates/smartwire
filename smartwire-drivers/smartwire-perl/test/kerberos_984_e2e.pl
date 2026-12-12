#!/usr/bin/env perl
# Live #984 (Kerberos): login from the ticket cache on each appliance, with
# the native client and with DBI, and the error paths. It creates no object.
# The host names in SMARTWIRE_TEST_HOSTS must be the SPN host names.
#   KRB5CCNAME=FILE:/path SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. \
#   SMARTWIRE_TEST_KRB_USER=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl kerberos_984_e2e.pl
# It needs the Perl module GSSAPI and a valid ticket (kinit).
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my $db = $ENV{SMARTWIRE_TEST_DB};
my $kuser = $ENV{SMARTWIRE_TEST_KRB_USER};
my ($puser, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_KRB_USER, SMARTWIRE_TEST_USER "
  . "and SMARTWIRE_TEST_PASSWORD, and KRB5CCNAME\n"
    unless @hosts && defined $db && defined $kuser && defined $puser && defined $pass;

my ($passed, $failed) = (0, 0);
sub check($$) {
    my ($ok, $msg) = @_;
    if ($ok) { $passed++; print "  ok - $msg\n" } else { $failed++; print "  FAILED - $msg\n" }
}
# Error texts can hold the host name: print only the start of the reason.
sub reason { my $e = shift // ''; $e =~ s/ at \S+ line \d+.*//s; $e =~ s/\(.*//s; return $e }

for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my $c = eval { Smart::Wire::Client->connect(host => $h, database => $db, user => $kuser, kerberos => 1) };
    check($c, 'native: Kerberos login' . ($c ? '' : ': ' . reason($@)));
    if ($c) {
        my $r = $c->query('SELECT CURRENT_USER, 1')->{rows}[0];
        check(uc($r->[0]) eq uc($kuser) && $r->[1] eq '1', "native: the session user is the Kerberos user ($r->[0])");
        check($c->transaction_status eq 'idle', 'native: the state is idle');
        $c->disconnect;
    }
    my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db;kerberos=1", $kuser, undef,
        { RaiseError => 0, PrintError => 0 });
    check($dbh, 'DBI: Kerberos login' . ($dbh ? '' : ': ' . reason($DBI::errstr)));
    if ($dbh) {
        my ($one) = $dbh->selectrow_array('SELECT 1');
        check(($one // '') eq '1', 'DBI: SELECT 1');
        $dbh->disconnect;
    }
    # TLS and Kerberos together, where the appliance offers TLS (level 2).
    my $ct = eval { Smart::Wire::Client->connect(host => $h, database => $db, user => $kuser,
        kerberos => 1, security_level => 2) };
    check($ct, 'native: Kerberos login with security_level 2' . ($ct ? '' : ': ' . reason($@)));
    $ct->disconnect if $ct;

    # A Kerberos user without the option: the error names the option.
    my $ok = eval { Smart::Wire::Client->connect(host => $h, database => $db, user => $kuser,
        password => 'not-used'); 1 };
    check(!$ok && $@ =~ /asks for Kerberos login/ && $@ =~ /kerberos => 1/,
        'no kerberos option: the error names it: ' . reason($@));
    # The option for a password user: the server offers a password code.
    $ok = eval { Smart::Wire::Client->connect(host => $h, database => $db, user => $puser, kerberos => 1); 1 };
    check(!$ok && $@ =~ /not Kerberos-mapped/, 'kerberos for a password user fails: ' . reason($@));
    # A wrong SPN host: the KDC has no such service.
    $ok = eval { Smart::Wire::Client->connect(host => $h, database => $db, user => $kuser, kerberos => 1,
        krb_host => 'no-such-host.invalid'); 1 };
    check(!$ok && $@ =~ /not in the KDC/, 'a wrong krb_host fails with the SPN hint: ' . reason($@));
    # The connection after the failures: a normal password login still works.
    my $cp = eval { Smart::Wire::Client->connect(host => $h, database => $db, user => $puser, password => $pass) };
    check($cp && $cp->query('SELECT 1')->{rows}[0][0] eq '1', 'a password login still works');
    $cp->disconnect if $cp;
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

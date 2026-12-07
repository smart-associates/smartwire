#!/usr/bin/env perl
# Live #134 phase 2: forward-secrecy warning and require_forward_secrecy.
# For each host: connect at security_level 3 without the option (count the
# warnings, run SELECT 1), then with require_forward_secrecy => 1. A host
# that gave the warning must refuse with the option; a host without the
# warning must connect with the option. Light queries only.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   SMARTWIRE_TEST_DB=.. [SMARTWIRE_TEST_EXPECT="nofs,fs"] perl forward_secrecy_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SYSTEM';
my @expect = split /,/, ($ENV{SMARTWIRE_TEST_EXPECT} // '');
unless (@hosts && defined $user && defined $pass) {
    print "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n";
    exit 2;
}

my $failed = 0;
for my $i (0 .. $#hosts) {
    my $n = $i + 1;
    my $log = '';
    my $value = eval {
        local $SIG{__WARN__} = sub { $log .= $_[0] };
        my $c = Smart::Wire::Client->connect(host => $hosts[$i], database => $db,
            user => $user, password => $pass, security_level => 3);
        my $r = $c->query('SELECT 1');
        $c->disconnect;
        $r->{rows}[0][0];
    } // "error: $@";
    my $warnings = () = $log =~ /TLS session without forward secrecy/g;
    my $fs = $warnings == 0;
    print "host $n: default -> SELECT 1 = $value, forward-secrecy warnings = $warnings\n";
    $failed++ unless $value eq '1' && $warnings <= 1;
    if (defined $expect[$i] && $expect[$i] ne ($fs ? 'fs' : 'nofs')) {
        print "host $n: [FAIL] expected $expect[$i]\n";
        $failed++;
    }
    my $v = eval {
        my $c = Smart::Wire::Client->connect(host => $hosts[$i], database => $db,
            user => $user, password => $pass, security_level => 3,
            require_forward_secrecy => 1);
        my $r = $c->query('SELECT 1');
        $c->disconnect;
        $r->{rows}[0][0];
    };
    if (defined $v) {
        print "host $n: require_forward_secrecy -> connected, SELECT 1 = $v\n";
        $failed++ unless $fs;
    }
    else {
        (my $e = $@) =~ s/ at \S+ line \d+.*//s;
        print "host $n: require_forward_secrecy -> refused: $e\n";
        $failed++ if $fs || $e !~ /forward secrecy/;
    }
}
print $failed ? "FAIL ($failed)\n" : "PASS\n";
exit($failed ? 1 : 0);

#!/usr/bin/env perl
# Live #485: each column of a real table (binary row path) must read back as
# the server's own ::varchar text. It creates SW485_PL_T and drops it.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. perl decode_485_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $user && defined $pass;
my ($passed, $failed) = (0, 0);
my @iv = ('-1 hour', '-00:00:00.5', '-2 days -3 hours', '2 days -3 hours', '-1 day 3 hours',
          '-14 months', '-1 year -2 mons -3 days -04:05:06', '1 year 1 mon 1 day 00:00:01', '3 days', '0 seconds');
my @r4 = ('0.1', '-1.5e-10', '2.5', '3', '123456789', '1e30', '0.333333343267', '-7', '16777216', '0.5');
for my $i (0 .. $#hosts) {
    printf "host %d:\n", $i + 1;
    my $c = Smart::Wire::Client->connect(host => $hosts[$i], database => $db, user => $user, password => $pass);
    eval { $c->query('DROP TABLE SW485_PL_T') };
    $c->query('CREATE TABLE SW485_PL_T (K INT, IV INTERVAL, R4 REAL, NC5 NCHAR(5), NC20 NCHAR(20), D DATE, TS TIMESTAMP) DISTRIBUTE ON RANDOM');
    for my $k (0 .. $#iv) {
        my ($d, $ts) = $k % 2 ? ("'0044-03-15 BC'", "'0044-03-15 12:00:00 BC'") : ("'2024-02-29'", "'2024-02-29 01:02:03.5'");
        $c->query("INSERT INTO SW485_PL_T VALUES ($k, '$iv[$k]', $r4[$k], 'ab', 'ab', $d, $ts)");
    }
    my $bin = $c->query('SELECT K, IV, R4, NC5, NC20, D, TS FROM SW485_PL_T ORDER BY K')->{rows};
    my $txt = $c->query('SELECT K, IV::VARCHAR(60), R4::VARCHAR(30), NC5::NVARCHAR(5), NC20::NVARCHAR(20), D::VARCHAR(20) FROM SW485_PL_T ORDER BY K')->{rows};
    for my $k (0 .. $#$bin) {
        for my $col (1 .. 5) {
            my ($g, $w) = ($bin->[$k][$col], $txt->[$k][$col]);
            $w .= ' ' x (($col == 3 ? 5 : 20) - length $w) if $col == 3 || $col == 4;
            # the server prints REAL with 6 digits (lossy); the driver must give the
            # shortest text that reads back as the inserted single-precision value
            my $ok = $col == 2 ? pack("f", $g) eq pack("f", $r4[$k]) && length($g) <= 10 : $g eq $w;
            if ($ok) { $passed++ } else { $failed++; print "  FAIL row $k col $col: got [$g] server [$w]\n" }
        }
        my $want_ts = $k % 2 ? '0044-03-15 12:00:00 BC' : '2024-02-29 01:02:03.5';
        if ($bin->[$k][6] eq $want_ts) { $passed++ } else { $failed++; print "  FAIL row $k ts [$bin->[$k][6]]\n" }
    }
    print "  rows: ", join(' | ', map { "$_->[1] / $_->[2]" } @$bin), "\n";
    $c->query('DROP TABLE SW485_PL_T');
    $c->disconnect;
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

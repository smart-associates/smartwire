#!/usr/bin/env perl
# Live #1024: the connect announces CLIENT_VERSION first. On NPS 11.2 a table
# with JSON, JSONB and JSONPATH columns is readable with SELECT *. On NPS 7.2
# the login works and SHOW CLIENT_VERSION gives the release. Creates I1035_J
# (NPS 11.2 only; NPS 7.2 has no JSON type), and drops it at the end.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl client_version_1024_e2e.pl
# Small queries only: NPS 7.2 is fragile.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB};
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $db && defined $user && defined $pass;

my ($passed, $failed) = (0, 0);
sub check($$) { my ($ok, $m) = @_; if ($ok) { $passed++; print "  ok - $m\n" } else { $failed++; print "  FAILED - $m\n" } }

for my $i (0 .. $#hosts) {
    printf "host %d:\n", $i + 1;
    my $dbh = DBI->connect("dbi:SmartWire:host=$hosts[$i];database=$db", $user, $pass,
        { RaiseError => 1, PrintError => 0 });
    $dbh->do('SHOW CLIENT_VERSION');    # the server answers with a notice
    my $v = join ' ', @{ $dbh->{sw_notices} // [] };
    check(defined $v && $v =~ /12\.0\.5\.0/, 'SHOW CLIENT_VERSION: ' . ($v // 'undef'));
    my ($ver) = $dbh->selectrow_array('SELECT version()');
    my $is72 = ($ver // '') =~ /Release 7\./;
    if ($is72) { check(1, 'NPS 7.2: login works, no JSON type to test'); $dbh->disconnect; next }
    eval { $dbh->do('DROP TABLE I1035_J') };
    my $ok = eval {
        $dbh->do('CREATE TABLE I1035_J (ID INTEGER, J JSON) DISTRIBUTE ON RANDOM');
        $dbh->do('CREATE TABLE I1035_B (ID INTEGER, B JSONB) DISTRIBUTE ON RANDOM');
        $dbh->do('CREATE TABLE I1035_P (ID INTEGER, P JSONPATH) DISTRIBUTE ON RANDOM');
        $dbh->do(q{INSERT INTO I1035_J VALUES (1, '{"a":1}')});
        $dbh->do(q{INSERT INTO I1035_J VALUES (2, NULL)});
        $dbh->do(q{INSERT INTO I1035_B VALUES (1, '{"a":1}')});
        $dbh->do(q{INSERT INTO I1035_P VALUES (1, '$.a')});
        my $j = $dbh->selectall_arrayref('SELECT * FROM I1035_J ORDER BY ID');
        check($j->[0][1] eq '{"a":1}' && !defined $j->[1][1], 'JSON: value and NULL');
        my $b = $dbh->selectall_arrayref('SELECT * FROM I1035_B');
        check(($b->[0][1] // '') =~ /"a"\s*:\s*1/, 'JSONB: ' . ($b->[0][1] // 'undef'));
        my $p = $dbh->selectall_arrayref('SELECT * FROM I1035_P');
        check(($p->[0][1] // '') =~ /a/, 'JSONPATH: ' . ($p->[0][1] // 'undef'));
        1;
    };
    check($ok, "no error: " . ($@ || 'none')) unless $ok;
    eval { $dbh->do("DROP TABLE $_") } for qw(I1035_J I1035_B I1035_P);
    $dbh->disconnect;
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

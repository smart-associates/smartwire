#!/usr/bin/env perl
# Live #520: with local_data_dir set, a local-file load must succeed and the
# load log must land inside local_data_dir. It creates SW520_PL_T and drops it.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. perl load_log_520_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use File::Temp qw(tempdir);

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $user && defined $pass;
my ($passed, $failed) = (0, 0);
sub check { my ($ok, $l) = @_; if ($ok) { $passed++; print "  ok $l\n" } else { $failed++; print "  FAIL $l\n" } }
for my $i (0 .. $#hosts) {
    printf "host %d:\n", $i + 1;
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>', "$dir/u1.csv" or die; print {$fh} "1|a|2024-01-01\n2|b|2024-01-02\n3|c|2024-01-03\n"; close $fh;
    my $d = DBI->connect("dbi:SmartWire:host=$hosts[$i];database=$db;local_data_dir=$dir", $user, $pass,
                         { RaiseError => 0, PrintError => 0 });
    $d->do('DROP TABLE SW520_PL_T');
    $d->do('CREATE TABLE SW520_PL_T (ID INT, S VARCHAR(40), D DATE) DISTRIBUTE ON RANDOM') or die $d->errstr;
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    my $rv = $d->do("INSERT INTO SW520_PL_T SELECT * FROM EXTERNAL '$dir/u1.csv' (ID INT, S VARCHAR(40), D DATE) "
                  . "USING (REMOTESOURCE 'ODBC' DELIMITER '|')");
    check(defined $rv && $rv == 3, 'load returns 3 rows: ' . ($rv // 'undef') . ' ' . ($d->errstr // ''));
    my $n = $d->selectrow_array('SELECT COUNT(*) FROM SW520_PL_T');
    check($n == 3, "3 rows stored: $n");
    my @logs = glob("$dir/*.nzlog");
    check(@logs == 1, 'the load log is inside local_data_dir: ' . join(',', map { s/.*\///r } @logs));
    check("@w" =~ /log file.*inside local_data_dir/ || "@w" eq '', 'warning text: ' . ("@w" =~ s/\s+/ /gr =~ s/\/tmp\/\S+/<tmp>/gr));
    $d->do('DROP TABLE SW520_PL_T');
    $d->disconnect;
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

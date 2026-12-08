#!/usr/bin/env perl
# Live #292 (Perl part): a failed local-file load keeps the session. Creates
# SW292_PL_T in the test database and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
#   [SMARTWIRE_TEST_DB=SWTEST] perl extab_load_fail_292_e2e.pl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use File::Temp qw(tempdir);

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
unless (@hosts && defined $user && defined $pass) {
    print "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n";
    exit 2;
}
my $fail = 0;
sub check { my ($ok, $m) = @_; return if $ok; $fail++; print "FAILED: $m\n" }
my $tmp = tempdir(CLEANUP => 1);
open my $fh, '>', "$tmp/ok.dat" or die; print {$fh} "1\n2\n"; close $fh;

for my $host (@hosts) {
    my $c = Smart::Wire::Client->connect(host => $host, port => 5480, database => $db,
                                         user => $user, password => $pass);
    $c->query('DROP TABLE SW292_PL_T IF EXISTS');
    $c->query('CREATE TABLE SW292_PL_T (a INTEGER)');
    my $ld = sub { "INSERT INTO SW292_PL_T SELECT * FROM EXTERNAL '$_[0]' (a INTEGER) "
                 . "USING (REMOTESOURCE 'odbc' DELIMITER '|')" };
    my ($ok, $e);
    for my $case (['missing file', "$tmp/missing.dat", qr/No such file/],
                  ['read error (a directory)', $tmp, qr/cannot read/]) {
        my ($label, $path, $re) = @$case;
        $ok = eval { $c->query($ld->($path)); 1 }; $e = $@;
        check(!$ok && $e =~ /external table load failed/ && $e =~ $re && $e =~ /server: /,
              "$host $label: local reason with the server text: $e");
        check($c->{s}, "$host $label: the connection stays open");
        my $r = eval { $c->query('SELECT 1 AS n') };
        check($r && $r->{rows}[0][0] == 1, "$host $label: the next query runs on the same session: " . ($@ // ''));
        my ($n) = @{ $c->query('SELECT COUNT(*) FROM SW292_PL_T')->{rows}[0] };
        check($n == 0, "$host $label: no row stored ($n)");
        print "$host $label: $e";
    }
    $ok = eval { $c->query($ld->("$tmp/ok.dat")); 1 };
    check($ok, "$host control load of a real file: " . ($@ // ''));
    my ($n) = @{ $c->query('SELECT COUNT(*) FROM SW292_PL_T')->{rows}[0] };
    check($n == 2, "$host control load stored 2 rows ($n)");
    eval { $c->query('SELECT * FROM no_such_table_sw292') };
    check($@ !~ /external table load failed/, "$host an old load reason does not appear later: $@");
    $c->query('DROP TABLE SW292_PL_T');
    $c->disconnect;
    print "$host done\n";
}
print $fail ? "$fail failure(s)\n" : "[OK] extab_load_fail_292_e2e\n";
exit($fail ? 1 : 0);

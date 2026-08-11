#!/usr/bin/perl
# Live E2E against both appliance generations: connect+auth, typed
# real-table decode (dbos), NULL, injection-safe params, external tables.
use strict; use warnings; use utf8;
use lib 'lib';
use Smart::Wire::Client;
binmode STDOUT, ':utf8';

my $fail = 0;
# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" perl live_e2e.pl
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
unless (@hosts) {
    print "set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances\n";
    exit 2;
}
for my $host (@hosts) {
    eval { run($host); print "[$host] [OK]\n"; 1 } or do {
        (my $e = $@) =~ s/ at .*//s;
        print "[$host] [FAIL] $e\n"; $fail = 1;
    };
}
exit $fail;

sub run {
    my $host = shift;
    my $c = Smart::Wire::Client->connect(
        host => $host, database => 'DEVELOPMENT',
        user => 'admin', password => 'password');

    eval { $c->do('DROP TABLE perl_e2e_t') };   # may not exist; drained
    $c->do('CREATE TABLE perl_e2e_t (i1 byteint, i8 bigint, f8 double precision, '
         . 'num numeric(12,3), big numeric(30,5), b bool, d date, t time, ts timestamp, '
         . 'ch char(6), vc varchar(20), nvc nvarchar(20), nul int)');
    my $n = $c->do("INSERT INTO perl_e2e_t VALUES (7, 9000000000, 2.25, 1234.567, "
         . "1234567890123456789.98765, true, '2026-07-22', '13:45:06', "
         . "'2026-07-22 13:45:06.5', 'ab', 'café €', '数据 €', NULL)");
    die "insert count $n != 1\n" unless $n == 1;

    my $res = $c->query('SELECT * FROM perl_e2e_t') or die "no result\n";
    my $r = $res->{rows}[0];
    my @want = ('7', '9000000000', '2.25', '1234.567', '1234567890123456789.98765',
                'true', '2026-07-22', '13:45:06', '2026-07-22 13:45:06.5',
                'ab    ', 'café €', '数据 €');
    for my $i (0 .. $#want) {
        my $got = $r->[$i] // '<null>';
        die "col @{[$i+1]}: want [$want[$i]] got [$got]\n" unless $got eq $want[$i];
    }
    die "col13 expected NULL\n" if defined $r->[12];

    # injection-safe params
    my $p = $c->query_params("SELECT ?::varchar(40) AS a, ?::int AS b",
                             "o'brien; DROP TABLE x--", 2026);
    die "param str: $p->{rows}[0][0]\n"
        unless $p->{rows}[0][0] eq "o'brien; DROP TABLE x--";
    die "param int\n" unless $p->{rows}[0][1] eq '2026';

    # external tables round-trip
    (my $f = "/tmp/perl_exttab_$host.dat") =~ s/\./_/g while 0;
    $f = '/tmp/perl_exttab_' . ($host =~ s/\./_/gr) . '.dat';
    unlink $f;
    $c->do("CREATE EXTERNAL TABLE '$f' USING (REMOTESOURCE 'odbc' DELIMITER '|' "
         . "ENCODING 'internal') AS SELECT i8, nvc FROM perl_e2e_t");
    eval { $c->do('DROP TABLE perl_e2e_dst') };
    $c->do('CREATE TABLE perl_e2e_dst (i8 bigint, nvc nvarchar(20))');
    $c->do("INSERT INTO perl_e2e_dst SELECT * FROM EXTERNAL '$f' "
         . "(i8 bigint, nvc nvarchar(20)) USING (REMOTESOURCE 'odbc' DELIMITER '|' ENCODING 'internal')");
    my $back = $c->query('SELECT i8, nvc FROM perl_e2e_dst');
    die "exttab: $back->{rows}[0][0] $back->{rows}[0][1]\n"
        unless $back->{rows}[0][0] eq '9000000000' && $back->{rows}[0][1] eq '数据 €';
    unlink $f;

    $c->do('DROP TABLE perl_e2e_t');
    $c->do('DROP TABLE perl_e2e_dst');
    $c->disconnect;
}

#!/usr/bin/perl
# Live check for #488, #466 and #450: SET DATESTYLE is refused and a date
# stays ISO; two unloads (a relative and an absolute name) give the rows
# once; tcp_keepalive => 'no' connects. Creates only SW466_PL and drops it.
#   SMARTWIRE_TEST_HOSTS=a,b SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. perl test/unload_datestyle_466_live.pl
use strict; use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use Smart::Wire::Client;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
unless (@hosts) { print "SKIP: set SMARTWIRE_TEST_HOSTS\n"; exit 2 }
my $fail = 0;
my $i = 0;
for my $host (@hosts) {
    $i++;
    eval { run($host); print "host$i OK\n"; 1 } or do { (my $e = $@) =~ s/ at \S+ line .*//s; print "host$i FAIL $e\n"; $fail = 1 };
}
exit $fail;

sub run {
    my $host = shift;
    my $dir = tempdir(CLEANUP => 1);
    my $c = Smart::Wire::Client->connect(host => $host, database => $ENV{SMARTWIRE_TEST_DB} // 'SWTEST',
        user => $ENV{SMARTWIRE_TEST_USER}, password => $ENV{SMARTWIRE_TEST_PASSWORD},
        local_data_dir => $dir, tcp_keepalive => 'no');
    my $ok = eval { $c->query("SET DATESTYLE TO 'GERMAN'"); 1 };
    die "SET DATESTYLE was not refused\n" if $ok || $@ !~ /DATESTYLE/;
    my $d = $c->query("SELECT DATE '2024-03-04'")->{rows}[0][0];
    die "date after the refusal: $d\n" unless $d =~ /^2024-03-04/;
    eval { $c->do('DROP TABLE SW466_PL') };
    $c->do('CREATE TABLE SW466_PL (i INTEGER, v VARCHAR(20))');
    my $res = eval {
        $c->do("INSERT INTO SW466_PL VALUES ($_)") for ("1,'a'", '2,NULL', "3,'c,d'");
        for my $name ('rel.txt', "$dir/abs.txt") {
            $c->do("CREATE EXTERNAL TABLE '$name' USING (REMOTESOURCE 'odbc' DELIMITER '|' NULLVALUE 'NULL') "
                 . 'AS SELECT * FROM SW466_PL') for 1 .. 2;
            (my $b = $name) =~ s{.*/}{};
            open my $h, '<', "$dir/$b" or die "$b: not in local_data_dir\n";
            my @l = <$h>;
            die "$b: " . scalar(@l) . " lines, want 3\n" unless @l == 3;
        }
        1;
    };
    my $e = $@;
    $c->do('DROP TABLE SW466_PL');
    die $e unless $res;
}

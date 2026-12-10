#!/usr/bin/perl
# Live check for #862: an unload that the server refuses (a text value holds
# the delimiter) leaves no file, and the retry with ESCAPECHAR and the same
# name writes the rows. Creates only T862_PL and drops it.
#   SMARTWIRE_TEST_HOSTS=a,b SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. perl test/unload_cleanup_862_live.pl
use strict; use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use Smart::Wire::Client;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
unless (@hosts && $ENV{SMARTWIRE_TEST_DB}) { print "SKIP: set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_DB\n"; exit 2 }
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
    my $c = Smart::Wire::Client->connect(host => $host, database => $ENV{SMARTWIRE_TEST_DB},
        user => $ENV{SMARTWIRE_TEST_USER}, password => $ENV{SMARTWIRE_TEST_PASSWORD},
        local_data_dir => $dir);
    eval { $c->do('DROP TABLE T862_PL') };
    $c->do('CREATE TABLE T862_PL (i INTEGER, v VARCHAR(20))');
    my $res = eval {
        $c->do("INSERT INTO T862_PL VALUES (1, 'a|b')");
        my $f = "$dir/out862.csv";
        my $bad = eval {
            $c->do("CREATE EXTERNAL TABLE '$f' USING (REMOTESOURCE 'odbc' DELIMITER '|') AS SELECT * FROM T862_PL");
            1;
        };
        my $err = $@;
        die "the unload did not fail\n" if $bad;
        print "  server error: ", ($err =~ s/\s+at \S+ line .*//sr), "\n";
        die "the failed unload left the file '$f'\n" if -e $f;
        $c->do("CREATE EXTERNAL TABLE '$f' USING (REMOTESOURCE 'odbc' DELIMITER '|' ESCAPECHAR '\\') "
             . 'AS SELECT * FROM T862_PL');
        open my $h, '<', $f or die "retry: no file\n";
        my @l = <$h>;
        die 'retry: ' . scalar(@l) . " lines, want 1\n" unless @l == 1;
        print "  retry wrote: $l[0]";
        1;
    };
    my $e = $@;
    $c->do('DROP TABLE T862_PL');
    die $e unless $res;
}

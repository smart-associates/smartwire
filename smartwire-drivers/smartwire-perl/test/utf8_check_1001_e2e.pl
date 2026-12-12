#!/usr/bin/env perl
# Live #1001: the strict UTF-8 check of NCHAR, NVARCHAR and text rows must
# not refuse valid data. Both servers refuse to store invalid UTF-8 in
# NVARCHAR, so the invalid-data path is proven offline
# (utf8_check_1001_test.pl). It creates I1001_N and drops it at the end.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl utf8_check_1001_e2e.pl
# Small queries only: NPS 7.2 is fragile.
use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI;

binmode STDOUT, ':encoding(UTF-8)';
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB};
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $db && defined $user && defined $pass;

my @TEXTS = ('€uro Š ž œ Ÿ', 'café ż €');
my ($passed, $failed) = (0, 0);
sub check {
    my ($ok, $msg) = @_;
    if ($ok) { $passed++; print "  ok - $msg\n" } else { $failed++; print "  FAILED - $msg\n" }
}
sub pad { my ($s, $n) = @_; return $s . ' ' x ($n - length $s) }

for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my $c = Smart::Wire::Client->connect(host => $h, database => $db, user => $user, password => $pass);
    eval { $c->query('DROP TABLE I1001_N') };
    $c->query('CREATE TABLE I1001_N (K INT, N NVARCHAR(40), C NCHAR(20)) DISTRIBUTE ON RANDOM');
    $c->query("INSERT INTO I1001_N VALUES ($_, '$TEXTS[$_ - 1]', '$TEXTS[$_ - 1]')") for 1, 2;
    my $ok = eval {
        for my $enc ('latin9', 'latin1', 'utf8') {
            my $ce = Smart::Wire::Client->connect(host => $h, database => $db, user => $user,
                password => $pass, char_varchar_encoding => $enc);
            my $rows = $ce->query('SELECT K, N, C FROM I1001_N ORDER BY K')->{rows};
            for my $k (1, 2) {
                my $r = $rows->[$k - 1];
                check($r->[1] eq $TEXTS[$k - 1], "$enc table NVARCHAR row $k [$r->[1]]");
                check($r->[2] eq pad($TEXTS[$k - 1], 20), "$enc table NCHAR(20) row $k [$r->[2]]");
            }
            # A text row (no FROM): every value arrives as UTF-8 text.
            my $t = $ce->query("SELECT '$TEXTS[0]', '$TEXTS[1]'::NVARCHAR(20), 42")->{rows}[0];
            check($t->[0] eq $TEXTS[0] && $t->[1] eq $TEXTS[1] && $t->[2] eq '42',
                "$enc text row [$t->[0]] [$t->[1]] [$t->[2]]");
            check($ce->transaction_status eq 'idle', "$enc: the state is idle");
            $ce->disconnect;
        }
        # A stream and DBI read the same values.
        my $st = $c->query_stream('SELECT N FROM I1001_N ORDER BY K');
        my @got;
        while (my $r = $st->next_row) { push @got, $r->[0] }
        check("@got" eq "@TEXTS", "stream NVARCHAR [@got]");
        my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass,
            { RaiseError => 1, PrintError => 0 });
        my $all = $dbh->selectcol_arrayref('SELECT N FROM I1001_N ORDER BY K');
        check("@$all" eq "@TEXTS", "DBI NVARCHAR [@$all]");
        $dbh->disconnect;
        1;
    };
    check($ok, 'no unexpected error' . ($ok ? '' : ": $@"));
    $c->query('DROP TABLE I1001_N');
    $c->disconnect;
    print "  table dropped\n";
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

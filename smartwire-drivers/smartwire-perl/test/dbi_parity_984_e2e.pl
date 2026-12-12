#!/usr/bin/env perl
# Live #984 (DBI parity): server notices from RAISE NOTICE, more_results, the
# column attributes TYPE, PRECISION and SCALE, and the typmod header probe.
# It creates I984_T and the procedure I984_P, and drops them at the end.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl dbi_parity_984_e2e.pl
# Small queries only: NPS 7.2 is fragile.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI qw(:sql_types);
use Smart::Wire::Client;

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB};
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $db && defined $user && defined $pass;

my ($passed, $failed) = (0, 0);
sub check($$) {
    my ($ok, $msg) = @_;
    if ($ok) { $passed++; print "  ok - $msg\n" } else { $failed++; print "  FAILED - $msg\n" }
}
sub list { join ',', map { $_ // 'undef' } @{ $_[0] // [] } }

for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass,
        { RaiseError => 1, PrintError => 0 });
    my $c = $dbh->{sw_client};
    check(defined $c->typmod_header && $c->typmod_header =~ /\A(?:12|16)\z/,
        'the typmod probe gives a header (' . ($c->typmod_header // 'undef') . ')');
    eval { $dbh->do('DROP TABLE I984_T') };
    eval { $dbh->do('DROP PROCEDURE I984_P()') };
    my $ok = eval {
        # TYPE, PRECISION, SCALE of a table (streamed) and of a text of two statements.
        $dbh->do('CREATE TABLE I984_T (N NUMERIC(12,3), V VARCHAR(20), W NVARCHAR(7), C CHAR(5), '
            . 'D DATE, TS TIMESTAMP, B BOOLEAN, I INTEGER, BI BIGINT, BY BYTEINT, F DOUBLE PRECISION) '
            . 'DISTRIBUTE ON RANDOM');
        $dbh->do(q{INSERT INTO I984_T VALUES (1.5, 'v', 'w', 'c', '2026-12-11', '2026-12-11 10:00:00', }
            . q{true, 7, 8, 9, 1.25)});
        my $sth = $dbh->prepare('SELECT * FROM I984_T');
        $sth->execute;
        check(list($sth->{TYPE}) eq list([SQL_NUMERIC, SQL_VARCHAR, SQL_WVARCHAR, SQL_CHAR, SQL_TYPE_DATE,
            SQL_TYPE_TIMESTAMP, SQL_BOOLEAN, SQL_INTEGER, SQL_BIGINT, SQL_TINYINT, SQL_DOUBLE]),
            'TYPE: ' . list($sth->{TYPE}));
        check(list($sth->{PRECISION}) eq '12,20,7,5,10,26,1,10,19,3,15', 'PRECISION: ' . list($sth->{PRECISION}));
        check(list($sth->{SCALE}) eq '3,undef,undef,undef,0,6,0,0,0,0,undef', 'SCALE: ' . list($sth->{SCALE}));
        my $row = $sth->fetchrow_arrayref;
        check($row && $row->[0] eq '1.500' && $row->[7] eq '7', 'the row reads (' . ($row ? "$row->[0] $row->[7]" : 'none') . ')');
        $sth->finish;

        # more_results: two result sets and an INSERT between them.
        $sth = $dbh->prepare("SELECT 1 AS A; INSERT INTO I984_T (I) VALUES (2); SELECT 'x' AS B, 2 AS C");
        my $rv = $sth->execute;
        check($rv == 1, "multi: execute returns the INSERT count ($rv)");
        my @seen;
        my $sets = 0;
        do { $sets++; while (my $r = $sth->fetchrow_arrayref) { push @seen, join ':', @$r } } while ($sth->more_results);
        check($sets == 2 && "@seen" eq '1 x:2', "multi: two sets in order (@seen)");
        check(!$sth->{Active}, 'multi: not active after the last set');

        # Notices: RAISE NOTICE in a procedure, through DBI and the client.
        $dbh->do(<<'SQL');
CREATE OR REPLACE PROCEDURE I984_P() RETURNS INT4 LANGUAGE NZPLSQL AS
BEGIN_PROC
BEGIN
  RAISE NOTICE 'hello 984 one';
  RAISE NOTICE 'hello 984 two';
  RETURN 1;
END;
END_PROC;
SQL
        $sth = $dbh->prepare('CALL I984_P()');
        $sth->execute;
        $sth->fetchall_arrayref;
        my $n = $sth->{sw_notices};
        check(list($n) eq 'hello 984 one,hello 984 two', 'DBI notices of CALL: ' . list($n));
        $dbh->do('SELECT 1');
        check(list($dbh->{sw_notices}) eq '' && list($sth->{sw_notices}) eq 'hello 984 one,hello 984 two',
            'the next statement has no notices; the handle keeps its own');
        $c->query('CALL I984_P()');
        check(list($c->notices) eq 'hello 984 one,hello 984 two', 'client notices of CALL');
        check($c->transaction_status eq 'idle', 'the state is idle');
        1;
    };
    check($ok, 'no unexpected error' . ($ok ? '' : ": $@"));
    eval { $dbh->do('DROP TABLE I984_T') };
    eval { $dbh->do('DROP PROCEDURE I984_P()') };
    $dbh->disconnect;
    print "  objects dropped\n";
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

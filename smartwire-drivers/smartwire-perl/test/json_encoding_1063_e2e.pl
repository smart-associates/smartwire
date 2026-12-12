#!/usr/bin/env perl
# Live #1063 and the ST_GEOMETRY text path.
# 1. JSON, JSONB and JSONPATH: a value reads with LATIN9 bytes and with
#    UTF-8 bytes, from a table and from a text row; the option
#    json_encoding forces one decode. NPS 7.2 has no JSON types: there the
#    test shows that fact and runs only the geometry part.
# 2. ST_GEOMETRY: the text path (a cast) gives the same
#    bytes as the table path.
# It creates I1063_J, I1063_B, I1063_P and I1063_G and drops them at the end.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl json_encoding_1063_e2e.pl
# Small queries only: NPS 7.2 is fragile.
use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI;

binmode STDOUT, ':encoding(UTF-8)';
$| = 1;
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB};
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $db && defined $user && defined $pass;

my ($passed, $failed) = (0, 0);
sub check {
    my ($ok, $msg) = @_;
    if ($ok) { $passed++; print "  ok - $msg\n" } else { $failed++; print "  FAILED - $msg\n" }
}
sub conn {
    my ($h, @more) = @_;
    return Smart::Wire::Client->connect(host => $h, database => $db, user => $user, password => $pass, @more);
}
# The text 'é€' is 2 LATIN9 bytes that are not valid UTF-8: the server sends
# them as LATIN9. With 'ż' (not in LATIN9) the server sends UTF-8.
my $L9 = '{"a":"é€"}';
my $U8 = '{"a":"é€ż"}';

for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my $c = conn($h);
    my $ok = eval {
        # ---- ST_GEOMETRY ----
        eval { $c->query('DROP TABLE I1063_G') };
        $c->query('CREATE TABLE I1063_G (K INT, G ST_GEOMETRY(20)) DISTRIBUTE ON RANDOM');
        $c->query("INSERT INTO I1063_G VALUES (1, X'0102FF')");
        my $want = "\x01\x02\xFF";
        my $g = $c->query('SELECT G FROM I1063_G')->{rows}[0][0];
        check($g eq $want && !utf8::is_utf8($g), 'ST_GEOMETRY from a table: the 3 bytes [' . unpack('H*', $g) . ']');
        $g = $c->query("SELECT CAST(X'0102FF' AS ST_GEOMETRY(20))")->{rows}[0][0];
        check($g eq $want && !utf8::is_utf8($g), 'ST_GEOMETRY from a cast (text row): the same 3 bytes [' . unpack('H*', $g) . ']');
        my $st = $c->query_stream("SELECT CAST(X'0102FF' AS ST_GEOMETRY(20)), K FROM I1063_G");
        my $row = $st->next_row; $st->finish;
        check($row->[0] eq $want, 'ST_GEOMETRY from a stream: the same 3 bytes');
        my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass, { RaiseError => 1, PrintError => 0 });
        ($g) = $dbh->selectrow_array("SELECT CAST(X'0102FF' AS ST_GEOMETRY(20))");
        check($g eq $want, 'ST_GEOMETRY through DBI: the same 3 bytes');
        $dbh->disconnect;
        $c->query('DROP TABLE I1063_G');

        # ---- JSON ----
        # One table for each type: a row holds at most one value of the full size.
        eval { $c->query("DROP TABLE $_") } for qw(I1063_J I1063_B I1063_P);
        my $has_json = eval { $c->query('CREATE TABLE I1063_J (K INT, J JSON) DISTRIBUTE ON RANDOM'); 1 };
        unless ($has_json) {
            (my $e = (split /\n/, "$@")[0]) =~ s/ at \S+ line \d+\.?\z//;
            check($e =~ /type\W+JSON/i, "this NPS has no JSON types, the JSON part does not run [$e]");
            check($c->query('SELECT 7')->{rows}[0][0] == 7, 'the connection works after the refused CREATE TABLE');
            return 1;
        }
        $c->query('CREATE TABLE I1063_B (K INT, B JSONB) DISTRIBUTE ON RANDOM');
        $c->query('CREATE TABLE I1063_P (K INT, P JSONPATH) DISTRIBUTE ON RANDOM');
        $c->query("INSERT INTO I1063_J VALUES (1, '$L9')");
        $c->query("INSERT INTO I1063_J VALUES (2, '$U8')");
        $c->query("INSERT INTO I1063_B VALUES (1, '$L9')");
        $c->query("INSERT INTO I1063_B VALUES (2, '$U8')");
        $c->query("INSERT INTO I1063_P VALUES (1, '\$.\"é€\"')");
        $c->query("INSERT INTO I1063_P VALUES (2, '\$.\"é€ż\"')");
        my $r = [[1], [2]];
        for my $tc (['I1063_J', 'J'], ['I1063_B', 'B'], ['I1063_P', 'P']) {
            my $x = $c->query("SELECT $tc->[1] FROM $tc->[0] ORDER BY K")->{rows};
            push @{ $r->[$_] }, $x->[$_][0] for 0, 1;
        }
        check($r->[0][1] eq $L9, "auto, table, JSON with LATIN9 text [$r->[0][1]]");
        check($r->[0][2] =~ /\A\{"a": ?"é€"\}\z/, "auto, table, JSONB with LATIN9 text [$r->[0][2]]");
        check($r->[0][3] eq '$."é€"', "auto, table, JSONPATH with LATIN9 text [$r->[0][3]]");
        check($r->[1][1] eq $U8, "auto, table, JSON with text outside LATIN9 [$r->[1][1]]");
        check($r->[1][2] =~ /\A\{"a": ?"é€ż"\}\z/, "auto, table, JSONB with text outside LATIN9 [$r->[1][2]]");
        check($r->[1][3] eq '$."é€ż"', "auto, table, JSONPATH with text outside LATIN9 [$r->[1][3]]");
        $r = $c->query("SELECT '$L9'::JSON, '$U8'::JSON, '$L9'::JSONB, '\$.\"é€\"'::JSONPATH")->{rows}[0];
        check($r->[0] eq $L9 && $r->[1] eq $U8 && $r->[2] =~ /"é€"/ && $r->[3] eq '$."é€"',
            "auto, text row: JSON, JSONB, JSONPATH [$r->[0]|$r->[1]|$r->[2]|$r->[3]]");
        $st = $c->query_stream('SELECT J FROM I1063_J ORDER BY K');
        my @sv; while (my $x = $st->next_row) { push @sv, $x->[0] }
        check("@sv" eq "$L9 $U8", 'auto, stream: the 2 values');

        my $cl = conn($h, json_encoding => 'latin9');
        $r = $cl->query('SELECT J FROM I1063_J ORDER BY K')->{rows};
        check($r->[0][0] eq $L9 && $r->[1][0] ne $U8 && $r->[1][0] =~ /\A\{"a":"Ã/,
            "latin9: the LATIN9 value reads, the UTF-8 bytes read as LATIN9 characters [$r->[1][0]]");
        $cl->disconnect;
        my $cu = conn($h, json_encoding => 'utf8');
        $r = $cu->query('SELECT J FROM I1063_J WHERE K = 2')->{rows};
        check($r->[0][0] eq $U8, 'utf8: the UTF-8 value reads');
        my $res = eval { $cu->query('SELECT J FROM I1063_J WHERE K = 1') };
        my $e = "$@";
        check(!$res && $e =~ /22021/ && $e =~ /json_encoding/, 'utf8: the LATIN9 value is the error 22021 that names the option [' . (split /\n/, $e)[0] . ']');
        check($cu->query('SELECT 7')->{rows}[0][0] == 7, 'utf8: the connection works after the decode error');
        $cu->disconnect;
        $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db;json_encoding=latin9", $user, $pass, { RaiseError => 1, PrintError => 0 });
        my ($j) = $dbh->selectrow_array('SELECT J FROM I1063_J WHERE K = 2');
        check($j =~ /\A\{"a":"Ã/, "DBI: json_encoding=latin9 in the DSN [$j]");
        $dbh->disconnect;
        $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass, { RaiseError => 1, PrintError => 0, sw_json_encoding => 'latin9' });
        ($j) = $dbh->selectrow_array('SELECT J FROM I1063_J WHERE K = 2');
        check($j =~ /\A\{"a":"Ã/, 'DBI: the connect attribute sw_json_encoding');
        ($j) = $dbh->selectrow_array('SELECT J FROM I1063_J WHERE K = 1');
        check($j eq $L9, 'DBI: the LATIN9 value');
        $dbh->disconnect;
        1;
    };
    my $err = $@;
    eval { $c->query("DROP TABLE $_") } for qw(I1063_J I1063_B I1063_P I1063_G);
    eval { $c->disconnect };
    unless ($ok) { $failed++; print "  FAILED - host " . ($i + 1) . " stopped: $err\n" }
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

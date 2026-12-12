#!/usr/bin/env perl
# Live #951: the connection option char_varchar_encoding on real tables.
# It creates I951_ENC and I951_UTF8 and drops them at the end.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl char_encoding_951_e2e.pl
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

my $TEXT  = '€uro Š ž œ Ÿ';
my $AS_L1 = '¤uro ¦ ¸ ½ ¾';
my $U8    = 'café ż €';
my ($passed, $failed) = (0, 0);
sub check {
    my ($ok, $msg) = @_;
    if ($ok) { $passed++; print "  ok - $msg\n" } else { $failed++; print "  FAILED - $msg\n" }
}
sub pad { my ($s, $n) = @_; return $s . ' ' x ($n - length $s) }
sub conn {
    my $enc = shift;
    return Smart::Wire::Client->connect(host => $_[0], database => $db, user => $user,
        password => $pass, (defined $enc ? (char_varchar_encoding => $enc) : ()));
}

for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my $c9 = conn(undef, $h);
    eval { $c9->query("DROP TABLE $_") } for qw(I951_ENC I951_UTF8);
    $c9->query('CREATE TABLE I951_ENC (K INT, V VARCHAR(40), C CHAR(20), N NVARCHAR(40)) '
        . 'DISTRIBUTE ON RANDOM');
    $c9->query("INSERT INTO I951_ENC VALUES (1, '$TEXT', '$TEXT', '$TEXT')");
    # The UTF-8 bytes of 'café ż €', built byte by byte with chr().
    $c9->query('CREATE TABLE I951_UTF8 (K INT, V VARCHAR(40)) DISTRIBUTE ON RANDOM');
    $c9->query("INSERT INTO I951_UTF8 VALUES (1, 'caf' || chr(195) || chr(169) || ' ' || chr(197) "
        . "|| chr(188) || ' ' || chr(226) || chr(130) || chr(172))");

    my $ok = eval {
        # latin9 (the default): unchanged.
        my $r = $c9->query('SELECT V, C, N FROM I951_ENC')->{rows}[0];
        check($r->[0] eq $TEXT, "latin9 (default) VARCHAR [$r->[0]]");
        check($r->[1] eq pad($TEXT, 20), "latin9 (default) CHAR(20) [$r->[1]]");
        check($r->[2] eq $TEXT, "latin9 (default) NVARCHAR [$r->[2]]");
        my $c9x = conn('LATIN-9', $h);
        $r = $c9x->query('SELECT V FROM I951_ENC')->{rows}[0];
        check($r->[0] eq $TEXT, "latin9 (spelled LATIN-9) VARCHAR [$r->[0]]");
        $c9x->disconnect;

        # latin1: the 8 LATIN9 positions read as LATIN1; NVARCHAR unchanged.
        my $c1 = conn('latin1', $h);
        $r = $c1->query('SELECT V, C, N FROM I951_ENC')->{rows}[0];
        check($r->[0] eq $AS_L1, "latin1 VARCHAR [$r->[0]]");
        check($r->[1] eq pad($AS_L1, 20), "latin1 CHAR(20) [$r->[1]]");
        check($r->[2] eq $TEXT, "latin1 NVARCHAR [$r->[2]]");
        check(utf8::is_utf8($r->[0]), 'latin1 gives a character string');
        # The stored bytes of I951_UTF8 are the UTF-8 bytes (latin1 shows each byte).
        $r = $c1->query('SELECT V FROM I951_UTF8')->{rows}[0];
        my $want = $U8; utf8::encode($want);
        check($r->[0] eq $want, 'I951_UTF8 holds the UTF-8 bytes of the text');
        $c1->disconnect;

        # utf8: the LATIN9 bytes are not valid UTF-8, so the read fails with
        # 22021, and the same connection works after it.
        my $c8 = conn('utf8', $h);
        my $got = eval { $c8->query('SELECT K, V FROM I951_ENC'); 1 };
        my $e = $@;
        check(!$got && ref $e && ($e->sqlstate // '') eq '22021' && "$e" =~ /column 2 \(V\)/,
            "utf8 on LATIN9 bytes raises 22021: $e");
        $r = $c8->query('SELECT 1')->{rows}[0];
        check($r->[0] eq '1', 'utf8: SELECT 1 works on the same connection');
        check($c8->transaction_status eq 'idle', 'utf8: the transaction state is idle');
        # NVARCHAR is still UTF-8 under utf8.
        $r = $c8->query('SELECT N FROM I951_ENC')->{rows}[0];
        check($r->[0] eq $TEXT, "utf8 NVARCHAR [$r->[0]]");
        # The valid UTF-8 bytes read back exactly.
        $r = $c8->query('SELECT V FROM I951_UTF8')->{rows}[0];
        check($r->[0] eq $U8 && utf8::is_utf8($r->[0]), "utf8 I951_UTF8 [$r->[0]]");
        $c8->disconnect;

        # DBI: the DSN key, state 22021, and the handle works after it.
        my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db;char_varchar_encoding=utf8",
            $user, $pass, { RaiseError => 1, PrintError => 0 });
        my $dok = eval { $dbh->selectall_arrayref('SELECT V FROM I951_ENC'); 1 };
        check(!$dok && ($dbh->state // '') eq '22021', 'DBI utf8: state ' . ($dbh->state // 'none'));
        my ($v) = $dbh->selectrow_array('SELECT V FROM I951_UTF8');
        check(($v // '') eq $U8, "DBI utf8 I951_UTF8 [" . ($v // 'undef') . ']');
        $dbh->disconnect;

        # Transaction rule: a decode error (22021) does not fail the
        # transaction; the next statement runs and COMMIT commits.
        my $ct = conn('utf8', $h);
        $ct->query('BEGIN');
        my $tx_got = eval { $ct->query('SELECT V FROM I951_ENC'); 1 };
        my $te = $@;
        check(!$tx_got && ref $te && ($te->sqlstate // '') eq '22021', 'tx: the SELECT raises 22021');
        check($ct->transaction_status eq 'active', 'tx: still active after 22021 (got '
            . $ct->transaction_status . ')');
        # The LATIN9 bytes of '€uro', not valid UTF-8: the stream test below needs them.
        $ct->query("INSERT INTO I951_UTF8 VALUES (2, 'plain')");
        $ct->query("INSERT INTO I951_UTF8 VALUES (3, '€uro')");
        $ct->query("INSERT INTO I951_UTF8 VALUES (4, '€')");
        $ct->query('COMMIT');
        check($ct->transaction_status eq 'idle', 'tx: COMMIT ends the transaction');
        $ct->disconnect;
        my $n = $c9->query('SELECT COUNT(*) FROM I951_UTF8 WHERE K IN (2, 3, 4)')->{rows}[0][0];
        check($n == 3, "tx: the insert after 22021 is committed ($n rows seen from another session)");

        # Early end: unread bad rows never raise, and the connection works.
        my $cs = conn('utf8', $h);
        my $st = $cs->query_stream('SELECT K, V FROM I951_UTF8 ORDER BY K');
        my $first = $st->next_row;
        my $fin = eval { $st->finish; 1 };
        check($fin && $first && $first->[1] eq $U8, 'stream: finish after row 1 gives no error'
            . ($fin ? '' : ": $@"));
        check($cs->query('SELECT 1')->{rows}[0][0] eq '1', 'stream: SELECT 1 works after the finish');
        # A full fetch reaches the bad row K=3 and raises 22021 with the column.
        $st = $cs->query_stream('SELECT K, V FROM I951_UTF8 ORDER BY K');
        my @ks;
        my $full = eval { while (my $row = $st->next_row) { push @ks, $row->[0] } 1 };
        my $se = $@;
        check(!$full && "@ks" eq '1 2' && ref $se && ($se->sqlstate // '') eq '22021'
              && "$se" =~ /column 2 \(V\)/, "stream: rows 1 2, then 22021 at K=3: $se");
        check($cs->query('SELECT 1')->{rows}[0][0] eq '1', 'stream: SELECT 1 works after the error');
        $cs->disconnect;

        # DBI: finish after one row gives no error.
        $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db;char_varchar_encoding=utf8",
            $user, $pass, { RaiseError => 1, PrintError => 0 });
        my $sth = $dbh->prepare('SELECT K, V FROM I951_UTF8 ORDER BY K');
        $sth->execute;
        $sth->fetchrow_arrayref;
        my $dfin = eval { $sth->finish; 1 };
        check($dfin && !$sth->err, 'DBI: finish after one row gives no error');
        my ($one) = $dbh->selectrow_array('SELECT 1');
        check(($one // '') eq '1', 'DBI: SELECT 1 works after the finish');
        $dbh->disconnect;
        1;
    };
    check($ok, 'no unexpected error' . ($ok ? '' : ": $@"));
    $c9->query("DROP TABLE $_") for qw(I951_ENC I951_UTF8);
    $c9->disconnect;
    print "  tables dropped\n";
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

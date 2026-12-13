#!/usr/bin/env perl
# Live proof of batch B2, the bulk load (CATALOG-AND-LOAD.md section 7.4):
#  - load_rows: 3 rows that cover every kind into a new table; the types
#    come from the type rules and every value reads back equal;
#  - an existing table with VARCHAR and NVARCHAR columns: NULL, the empty
#    string, backslash, the delimiter, CR, LF, CRLF, the NULL marker text,
#    TAB and LATIN9 text read back exactly; a LATIN9 refusal names the row
#    and the column and loads nothing; CJK and an emoji into NVARCHAR;
#  - load_csv: a file with a header into a new table;
#  - one bad row fails the load with max_errors 0 (BadRowsError, the row and
#    the column named, nothing loaded, the connection still works) and is
#    counted with max_errors 1;
#  - the rollback cases: a failed load in its own transaction leaves no
#    table; in the caller's transaction (transaction(), BEGIN, DBI
#    AutoCommit off) the load never commits, and ROLLBACK removes the table;
#  - the name rule: a plain lower-case name loads into the upper-case
#    table; a plain name with the sharp s creates ICX_PERL_B2_STRA<sharp s>E;
#  - local_data_dir: the load works and leaves the directory empty;
#  - DBI: sw_load_rows and sw_load_csv.
# It creates ICX_PERL_B2_* tables in the current schema, drops them at the
# end, and checks that none is left. The loads are a few rows only: NPS 7.2
# restarts when a client closes its socket during a running statement.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl bulk_load_b2_e2e.pl
# Run it on NPS 11.2 first, then on NPS 7.2 under flock.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use File::Temp ();
use JSON::PP ();
use Math::BigFloat;
use Math::BigInt;
use Smart::Wire::Client;
use Smart::Wire::Catalog;
use Smart::Wire::Load;

$| = 1;
binmode STDOUT, ':encoding(UTF-8)';
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass, $db) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD SMARTWIRE_TEST_DB)};
unless (@hosts && defined $db && defined $user && defined $pass) {
    print "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n";
    exit 2;
}
my $port = $ENV{SMARTWIRE_TEST_PORT} // 5480;

my ($passed, $failed) = (0, 0);
sub check($$) { my ($ok, $msg) = @_; if ($ok) { $passed++; print "  ok - $msg\n" } else { $failed++; print "  FAILED - $msg\n" } }
sub short { my $e = shift // ''; $e = "$e"; $e =~ s/ at \S+ line \d+\.?\n?\z//; $e =~ s/\s+\z//; return substr($e, 0, 200) }
my $J = JSON::PP->new->canonical->allow_nonref;
sub show { my $v = shift; my $s = $J->encode($v); return length $s > 300 ? substr($s, 0, 300) . '...' : $s }
my $L   = 'Smart::Wire::Load';
my $CAT = 'Smart::Wire::Catalog';
sub load_rows { $L->can('load_rows')->(@_) }
sub load_csv  { $L->can('load_csv')->(@_) }
sub caught { my $code = shift; my $r = eval { $code->(); 1 }; return $r ? undef : ($@ || 'unknown error') }

my $SS = "ICX_PERL_B2_STRA\x{df}E";
my @TABLES = (qw(ICX_PERL_B2_NEW ICX_PERL_B2_TXT ICX_PERL_B2_CSV ICX_PERL_B2_ERR ICX_PERL_B2_RB1 ICX_PERL_B2_RB2
                 ICX_PERL_B2_RB3 ICX_PERL_B2_RB4 ICX_PERL_B2_RB5 ICX_PERL_B2_CASE ICX_PERL_B2_DBI1 ICX_PERL_B2_DBI2
                 ICX_PERL_B2_DBI3 ICX_PERL_B2_LDD), $SS);
sub qname { my $n = shift; $n =~ s/"/""/g; my $s = qq{"$n"}; utf8::upgrade($s); return $s }
sub exists_table {
    my ($c, $name) = @_;
    my $sql = "SELECT count(*) FROM _v_table WHERE tablename = '$name'";
    utf8::upgrade($sql);
    return $c->query($sql)->{rows}[0][0] == 1;
}
sub cleanup {
    my $c = shift;
    eval { $c->query('ROLLBACK') } if $c->transaction_status ne 'idle';
    for my $t (@TABLES) { eval { $c->query('DROP TABLE ' . qname($t)) } }
}
sub leftovers {
    my $c = shift;
    my $r = $CAT->can('tables')->($c, pattern => '"ICX\\_PERL\\_B2\\_%"', include_system => 0);
    print '  left: ' . show($r) . "\n" if @$r;
    return scalar @$r;
}
sub rows_of { my ($c, $t, $order) = @_; return $c->query('SELECT * FROM ' . qname($t) . ' ORDER BY ' . ($order // '1'))->{rows} }
# The rows as JSON text with every value as a string: the driver gives an
# integer column as a Perl number.
sub text_of { my $rows = shift; return $J->encode([ map { [ map { defined $_ ? "$_" : undef } @$_ ] } @$rows ]) }
my $SCHEMA;
sub types_of { my ($c, $t) = @_; return [ map { $_->{format_type} } @{ $CAT->can('columns')->($c, qname($t), schema => qname($SCHEMA)) } ] }
sub usable { my $c = shift; my $r = eval { $c->query('SELECT 42 AS X')->{rows}[0][0] }; return defined $r && $r == 42 && $c->transaction_status eq 'idle' }

my @TEXTS = (undef, '', "\\", '|', "\r", "\n", "\r\n", "\\N", "\\\\N", 'NULL', "\t", ' a ', "x\r\ny", "\x{20ac}\x{160}", "a\\|b");

for my $i (0 .. $#hosts) {
    my $host = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my $c = Smart::Wire::Client->connect(host => $host, port => $port, database => $db, user => $user, password => $pass);
    my $ok = eval {
        $SCHEMA = $c->query('SELECT current_schema')->{rows}[0][0];
        cleanup($c);

        # ---- 1. a new table from 3 rows that cover every kind ----
        my @rows = (
            [1, 1.5, Math::BigFloat->new('12.345'), JSON::PP::true, { type => 'date', value => '2024-01-02' },
             { type => 'timestamp', value => '2024-01-02 03:04:05.000006' }, { type => 'time', value => '03:04:05.5' },
             "a|b\\N\n\x{20ac}", { type => 'bytes', value => "\x01|\\\n\xff" }, Math::BigInt->new('123456789012345678901234')],
            [-9000000000, 1e-07, Math::BigFloat->new('-0.5'), JSON::PP::false, { type => 'date', value => '0001-01-01' },
             { type => 'timestamp', value => '1999-12-31 23:59:59' }, { type => 'time', value => '00:00:00' },
             "\x{4f60}\x{597d}", { type => 'bytes', value => '' }, 5],
            [(undef) x 10],
        );
        my $res = load_rows($c, 'ICX_PERL_B2_NEW', \@rows, columns => [qw(I F D B DT TS TM T BY BIG)]);
        check($res->sent == 3 && $res->inserted == 3 && $res->rejected == 0 && $res->created, 'new table: sent 3, inserted 3, rejected 0, created');
        my $types = types_of($c, 'ICX_PERL_B2_NEW');
        check("@$types" eq 'BIGINT DOUBLE PRECISION NUMERIC(5,3) BOOLEAN DATE TIMESTAMP TIME NATIONAL CHARACTER VARYING(7) BINARY VARYING(5) NUMERIC(24,0)',
            'new table: the types come from type_rules (' . show($types) . ')');
        my $got = rows_of($c, 'ICX_PERL_B2_NEW', 'I NULLS LAST');
        check(@$got == 3, 'new table: 3 rows read back');
        my %r = map { (defined $_->[0] ? $_->[0] : 'null') => $_ } @$got;
        my $r1 = $r{1} // [];
        check(($r1->[1] // '') == 1.5 && ($r1->[2] // '') eq '12.345' && ($r1->[3] // '') =~ /\A(?:t|true|1)\z/i
              && ($r1->[4] // '') eq '2024-01-02' && ($r1->[5] // '') eq '2024-01-02 03:04:05.000006'
              && ($r1->[6] // '') eq '03:04:05.5' && ($r1->[7] // '') eq "a|b\\N\n\x{20ac}"
              && ($r1->[9] // '') eq '123456789012345678901234',
            'new table: row 1 reads back equal (' . show($r1) . ')');
        my $by = $r1->[8] // '';
        check($by eq "\x01|\\\n\xff" || lc($by) eq "x'017c5c0aff'" || lc($by) eq '017c5c0aff',
            'new table: the bytes of row 1 read back equal (' . show($by) . ')');
        my $r2 = $r{-9000000000} // [];
        check(($r2->[1] // 0) == 1e-07 && ($r2->[2] // '') eq '-0.500' && ($r2->[3] // '') =~ /\A(?:f|false|0)\z/i
              && ($r2->[4] // '') eq '0001-01-01' && ($r2->[5] // '') eq '1999-12-31 23:59:59' && ($r2->[6] // '') eq '00:00:00'
              && ($r2->[7] // '') eq "\x{4f60}\x{597d}" && defined $r2->[8] && $r2->[8] =~ /\A(?:|x'')\z/i && ($r2->[9] // '') eq '5',
            'new table: row 2 reads back equal (' . show($r2) . ')');
        check(!grep({ defined } @{ $r{null} // [1] }), 'new table: the NULL row reads back as 10 NULLs');

        # ---- 2. an existing table: the escape and NULL rule, LATIN9 and UTF-8 ----
        $c->query('CREATE TABLE ICX_PERL_B2_TXT (ID INTEGER, V VARCHAR(20), NV NVARCHAR(20)) DISTRIBUTE ON RANDOM');
        $res = load_rows($c, 'ICX_PERL_B2_TXT', [ map { [$_, $TEXTS[$_], $TEXTS[$_]] } 0 .. $#TEXTS ]);
        check($res->inserted == @TEXTS && !$res->created, 'existing table: inserted = rows, not created');
        $got = rows_of($c, 'ICX_PERL_B2_TXT', 'ID');
        my @bad = grep {
            my $g = $got->[$_];
            !$g || (defined $TEXTS[$_] ? !(defined $g->[1] && defined $g->[2] && $g->[1] eq $TEXTS[$_] && $g->[2] eq $TEXTS[$_])
                                       : (defined $g->[1] || defined $g->[2]));
        } 0 .. $#TEXTS;
        check(!@bad && @$got == @TEXTS, 'escape rule: NULL, empty, backslash, |, CR, LF, CRLF, \\N, NULL, TAB, euro read back exactly in VARCHAR and NVARCHAR'
            . (@bad ? ' (bad ' . show([ map { [$_, $got->[$_]] } @bad ]) . ')' : ''));
        my $err = caught(sub { load_rows($c, 'ICX_PERL_B2_TXT', [[99, "secret \x{4f60}", 'x']]) });
        check($err && "$err" =~ /row 1, column V/ && "$err" !~ /secret/ && @{ rows_of($c, 'ICX_PERL_B2_TXT') } == @TEXTS,
            'LATIN9 refusal: row 1 and column V named, no value, nothing loaded (' . short($err) . ')');
        load_rows($c, 'ICX_PERL_B2_TXT', [[100, undef, "\x{4f60}\x{1F600}"]]);
        check(($c->query('SELECT NV FROM ICX_PERL_B2_TXT WHERE ID = 100')->{rows}[0][0] // '') eq "\x{4f60}\x{1F600}",
            'NVARCHAR: CJK and an emoji read back equal');

        # ---- 3. a CSV file with a header into a new table ----
        my $dir = File::Temp::tempdir(CLEANUP => 1);
        my $csv = "$dir/in.csv";
        open my $fh, '>:raw', $csv or die "open $csv: $!";
        print $fh "ID,CODE,AMOUNT,NOTE,WHEN\r\n"
                . qq{1,00123,1.50,"a, ""q""\nline",2024-01-02 03:04:05\r\n}
                . "2,77,-12.5,,2024-02-29 00:00:00.25\r\n"
                . qq{3,78,0.25,"",2024-03-01 10:00:00\r\n};
        close $fh;
        $res = load_csv($c, 'ICX_PERL_B2_CSV', $csv);
        check($res->inserted == 3 && $res->created, 'CSV: 3 rows inserted, created');
        $types = types_of($c, 'ICX_PERL_B2_CSV');
        check("@$types" eq 'BIGINT NATIONAL CHARACTER VARYING(5) NUMERIC(4,2) NATIONAL CHARACTER VARYING(11) TIMESTAMP',
            'CSV: the types come from every row (' . show($types) . ')');
        $got = rows_of($c, 'ICX_PERL_B2_CSV', 'ID');
        check(($got->[0][1] // '') eq '00123' && ($got->[0][2] // '') eq '1.50' && ($got->[0][3] // '') eq qq{a, "q"\nline}
              && !defined $got->[1][3] && defined $got->[2][3] && $got->[2][3] eq ''
              && ($got->[1][4] // '') eq '2024-02-29 00:00:00.25',
            'CSV: the values, NULL (empty field) and the empty string ("") read back (' . show($got) . ')');

        # ---- 4. one bad row: max_errors 0 fails, max_errors 1 counts it ----
        $c->query('CREATE TABLE ICX_PERL_B2_ERR (I INTEGER, T VARCHAR(1)) DISTRIBUTE ON RANDOM');
        my @three = ([1, 'a'], [2, 'toolong'], [3, 'c']);
        $err = caught(sub { load_rows($c, 'ICX_PERL_B2_ERR', \@three) });
        my $b0 = ref $err && $err->can('bad_rows') ? $err->bad_rows->[0] : undef;
        check(ref $err && $err->isa('Smart::Wire::Load::BadRowsError') && $b0 && $b0->{row} == 2 && $b0->{column} eq 'T'
              && "$err" !~ /toolong/,
            'max_errors 0: one bad row fails the load, row 2 and column T named, no value in the text (' . short($err) . ')');
        check(usable($c), 'max_errors 0: the connection still works after the parser abort, no open transaction');
        check(@{ rows_of($c, 'ICX_PERL_B2_ERR') } == 0, 'max_errors 0: nothing was loaded');
        $res = load_rows($c, 'ICX_PERL_B2_ERR', \@three, max_errors => 1);
        check($res->inserted == 2 && $res->rejected == 1 && @{ $res->bad_rows } == 1 && $res->bad_rows->[0]{row} == 2
              && text_of(rows_of($c, 'ICX_PERL_B2_ERR')) eq '[["1","a"],["3","c"]]',
            'max_errors 1: inserted 2, rejected 1, row 2 named, rows 1 and 3 loaded');
        $err = caught(sub { load_rows($c, 'ICX_PERL_B2_ERR', [[4, 'a'], [5, 'toolong'], [6, 'toolong']], max_errors => 1) });
        check(ref $err && $err->isa('Smart::Wire::Load::BadRowsError') && @{ rows_of($c, 'ICX_PERL_B2_ERR') } == 2,
            'max_errors 1 with 2 bad rows: the load fails, nothing more loaded (' . short($err) . ')');
        check(usable($c), 'the connection still works after the second parser abort');

        # ---- 5. the rollback cases ----
        $err = caught(sub { load_rows($c, 'ICX_PERL_B2_RB1', [[1, 'a'], [2, 'toolong']], columns => [['I', 'INTEGER'], ['T', 'VARCHAR(1)']]) });
        check(ref $err && $err->isa('Smart::Wire::Load::BadRowsError') && !exists_table($c, 'ICX_PERL_B2_RB1') && $c->transaction_status eq 'idle',
            'own transaction: a failed load into a new table leaves no table');
        $err = caught(sub { $c->transaction(sub { load_rows($_[0], 'ICX_PERL_B2_RB2', [[1], [2]], columns => ['I']); die "caller stops\n" }) });
        check($err && $err eq "caller stops\n" && !exists_table($c, 'ICX_PERL_B2_RB2'),
            'transaction(): the load does not commit; the block error rolls back the table');
        $c->query('BEGIN');
        $res = load_rows($c, 'ICX_PERL_B2_RB3', [[1], [2]], columns => ['I']);
        my $still = $c->transaction_status;
        $c->query('ROLLBACK');
        check($res->inserted == 2 && $still eq 'active' && !exists_table($c, 'ICX_PERL_B2_RB3'),
            "BEGIN: the load stays in the caller's transaction ($still); ROLLBACK removes the table and the rows");
        $c->query('BEGIN');
        $err = caught(sub { load_rows($c, 'ICX_PERL_B2_RB4', [[1, 'toolong']], columns => [['I', 'INTEGER'], ['T', 'VARCHAR(1)']]) });
        $still = $c->transaction_status;
        eval { $c->query('ROLLBACK') };
        check(ref $err && $err->isa('Smart::Wire::Load::BadRowsError') && !exists_table($c, 'ICX_PERL_B2_RB4') && $c->transaction_status eq 'idle',
            "BEGIN: a failed load ($still), ROLLBACK, no table");
        $c->query('BEGIN');
        load_rows($c, 'ICX_PERL_B2_RB5', [[7]], columns => ['I']);
        $c->query('COMMIT');
        check(exists_table($c, 'ICX_PERL_B2_RB5') && text_of(rows_of($c, 'ICX_PERL_B2_RB5')) eq '[["7"]]',
            'BEGIN: COMMIT keeps the table and the row');

        # ---- 6. the name rule ----
        $c->query('CREATE TABLE ICX_PERL_B2_CASE (ID INTEGER, NAME VARCHAR(10)) DISTRIBUTE ON RANDOM');
        $res = load_rows($c, 'icx_perl_b2_case', [[1, 'a']], columns => [qw(id name)]);
        check(!$res->created && $res->inserted == 1 && text_of(rows_of($c, 'ICX_PERL_B2_CASE')) eq '[["1","a"]]',
            'name rule: the plain name icx_perl_b2_case loads into ICX_PERL_B2_CASE');
        $res = load_rows($c, "icx_perl_b2_stra\x{df}e", [[1]], columns => ['id']);
        check($res->created && $res->inserted == 1 && exists_table($c, $SS),
            'name rule: the plain name with the sharp s creates ICX_PERL_B2_STRA<sharp s>E, as the catalog folds it');
        $res = load_rows($c, "icx_perl_b2_stra\x{df}e", [[2]], columns => ['id']);
        check(!$res->created && $res->inserted == 1, 'name rule: the second load finds that table');

        # ---- 7. local_data_dir: the work directory is inside it and is removed ----
        my $root = File::Temp::tempdir(CLEANUP => 1);
        my $c2 = Smart::Wire::Client->connect(host => $host, port => $port, database => $db, user => $user, password => $pass,
            local_data_dir => $root);
        $res = load_rows($c2, 'ICX_PERL_B2_LDD', [[1, 'x']], columns => [qw(I T)]);
        opendir my $dh, $root or die "opendir: $!";
        my @left = grep { !/\A\.\.?\z/ } readdir $dh;
        closedir $dh;
        check($res->inserted == 1 && !@left, 'local_data_dir: the load works and the directory is empty after (' . show(\@left) . ')');
        $c2->disconnect;

        # ---- 8. DBI: sw_load_rows and sw_load_csv, AutoCommit on and off ----
        my $dbh = DBI->connect("dbi:SmartWire:host=$host;port=$port;database=$db", $user, $pass, { RaiseError => 0, PrintError => 0 });
        my $r = $dbh->func('ICX_PERL_B2_DBI1', [[1, 'a'], [2, 'b']], columns => [qw(I T)], 'sw_load_rows');
        check($r && $r->inserted == 2, 'DBI AutoCommit on: sw_load_rows inserts 2');
        $r = $dbh->func('ICX_PERL_B2_DBI1', [[3, 'toolong value that is too long']], 'sw_load_rows');
        check(!$r && $dbh->err && ref $dbh->{sw_load_error} && @{ $dbh->{sw_load_error}->bad_rows } == 1,
            'DBI: a bad row gives undef, the DBI error and sw_load_error with bad_rows (' . short($dbh->errstr) . ')');
        $dbh->{AutoCommit} = 0;
        $r = $dbh->func('ICX_PERL_B2_DBI2', [[1]], columns => ['I'], 'sw_load_rows');
        $dbh->rollback;
        my $cnt = $c->query(q{SELECT count(*) FROM _v_table WHERE tablename = 'ICX_PERL_B2_DBI2'})->{rows}[0][0];
        check($r && $r->inserted == 1 && $cnt == 0, 'DBI AutoCommit off: the load does not commit; rollback removes the table');
        $r = $dbh->func('ICX_PERL_B2_DBI3', $csv, 'sw_load_csv');
        $dbh->commit;
        check($r && $r->inserted == 3 && exists_table($c, 'ICX_PERL_B2_DBI3'), 'DBI AutoCommit off: sw_load_csv, commit keeps the table');
        $dbh->disconnect;
        1;
    };
    unless ($ok) { print '  ERROR - ' . short($@) . "\n"; $failed++ }
    eval { cleanup($c) };
    my $left = eval { leftovers($c) };
    check(defined $left && $left == 0, 'no ICX_PERL_B2_* table is left' . (defined $left ? " ($left)" : ': ' . short($@)));
    eval { $c->disconnect };
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

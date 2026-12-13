#!/usr/bin/env perl
# Live proof of batch B1 (CATALOG-AND-LOAD.md 5.1, #944, 6):
#  - names: a plain lower-case schema and table name find the upper-case
#    object; a quoted name keeps its case; the quoted '"admin"' form finds no
#    schema; a lower-case name with the German sharp s finds the table that
#    NPS stored as ICX_PERL_B1_STRA<sharp s>E; keys() of a missing table is a
#    not-found error; the generic query() does not fold; the DBI standard
#    methods do not fold and sw_columns does;
#  - #944: a column default with a quote, a backslash and a semicolon stays
#    data and comes back as the same data after a drop and a re-create; real
#    catalog rows with another user's hostile text are refused. NPS rewrites a
#    view and refuses a procedure body with END_PROC inside, so a hostile
#    definition cannot be stored. The refusal is therefore proved on real rows
#    of the server with one field replaced;
#  - section 6: transaction() commit and rollback, a caught failure (40000),
#    sw_transaction, on_connect, status_message and sw_rownumber.
# It creates ICX_PERL_B1_* objects in the current schema, drops them at the
# end, and checks that none is left.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl names_b1_e2e.pl
# Small queries only: NPS 7.2 is fragile. Run it on NPS 7.2 under flock.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use Smart::Wire::Client;
use Smart::Wire::Catalog;

$| = 1;
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass, $db) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD SMARTWIRE_TEST_DB)};
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $db && defined $user && defined $pass;

my ($passed, $failed) = (0, 0);
sub check { my ($ok, $msg) = @_; if ($ok) { $passed++; print "  ok - $msg\n" } else { $failed++; print "  FAILED - $msg\n" } }
sub short { my $e = shift // ''; $e =~ s/ at \S+ line \d+\.?\n?\z//; $e =~ s/\s+\z//; return substr($e, 0, 160) }
my $CAT = 'Smart::Wire::Catalog';
my $SS  = "STRA\x{df}E";    # the sharp s
my $T   = 'ICX_PERL_B1_T';
my $TS  = "ICX_PERL_B1_$SS";
my $TM  = 'ICX_PERL_B1_Mixed';
my @DROPS = ("DROP TABLE $T", "DROP TABLE $TS", qq{DROP TABLE "$TM"});
utf8::upgrade($_) for @DROPS;    # a character string with the sharp s must go as UTF-8
sub cleanup { my $c = shift; eval { $c->query('ROLLBACK') } if $c->transaction_status ne 'idle'; eval { $c->query($_) } for @DROPS }
sub leftovers { my $c = shift; return scalar @{ $CAT->can('tables')->($c, pattern => '"ICX\\_PERL\\_B1\\_%"', include_system => 0) } }
sub quote { my $n = shift; $n =~ s/"/""/g; return qq{"$n"} }
sub not_found { my ($code) = @_; my $ok = eval { $code->(); 1 }; return !$ok && ref $@ && $@->can('not_found') && $@->not_found }

for my $i (0 .. $#hosts) {
    printf "host %d:\n", $i + 1;
    my $c = Smart::Wire::Client->connect(host => $hosts[$i], database => $db, user => $user, password => $pass);
    my $ok = eval {
        my $S = $c->query('SELECT current_schema')->{rows}[0][0];
        my $s = lc $S;
        check($CAT->can('identifier_case')->($c) eq 'UPPERCASE', 'identifier_case is UPPERCASE');
        cleanup($c);
        $c->query("CREATE TABLE $T (ID INTEGER NOT NULL, NAME VARCHAR(30) DEFAULT 'it''s \\ ; x', CONSTRAINT ICX_PERL_B1_T_PK PRIMARY KEY (ID)) DISTRIBUTE ON (ID)");
        # The driver sends a character string with the utf8 flag as UTF-8, and a byte string as it is.
        my $create_ss = "CREATE TABLE icx_perl_b1_stra\x{df}e (id integer) DISTRIBUTE ON RANDOM";
        utf8::upgrade($create_ss);
        $c->query($create_ss);
        $c->query(qq{CREATE TABLE "$TM" (X INTEGER) DISTRIBUTE ON RANDOM});

        # ---- names ----
        my $cols = $CAT->can('columns')->($c, lc $T, schema => $s);
        check(@$cols == 2 && $cols->[0]{relation} eq $T && $cols->[0]{schema} eq $S, "columns(lower-case table, lower-case schema) finds $T in $S");
        $cols = $CAT->can('columns')->($c, "icx_perl_b1_stra\x{df}e", schema => $s);
        check(@$cols == 1 && $cols->[0]{relation} eq $TS, 'a lower-case name with the sharp s finds the table that NPS stored as ICX_PERL_B1_STRA<sharp s>E');
        check($TS ne "ICX_PERL_B1_STRASSE", 'the fold keeps the sharp s (the stored name has no SS)');
        check(@{ $CAT->can('columns')->($c, quote($TM), schema => quote($S)) } == 1, 'a quoted name keeps its case: ICX_PERL_B1_Mixed is found');
        check(not_found(sub { $CAT->can('columns')->($c, lc $TM, schema => $s) }), 'the plain name icx_perl_b1_mixed folds to upper case and is not found (not-found error)');
        check(not_found(sub { $CAT->can('columns')->($c, lc $T, schema => quote($s)) }), 'a quoted lower-case schema keeps its case and is not found');
        my $k = $CAT->can('keys')->($c, lc $T, schema => $s);
        check(@{ $k->{primary_key} } == 1 && $k->{primary_key}[0]{attname} eq 'ID', 'keys(lower-case table) finds the primary key');
        check(not_found(sub { $CAT->can('keys')->($c, 'icx_perl_b1_nosuch', schema => $s) }), 'keys() of a table that does not exist is a not-found error');
        my $none = eval { $CAT->can('keys')->($c, quote($TM), schema => $s) };
        check($none && !@{ $none->{primary_key} }, 'keys() of an existing table with no key gives empty lists, not an error');
        my $tabs = $CAT->can('tables')->($c, pattern => 'icx\\_perl\\_b1\\_%', schema_pattern => $s);
        check(@$tabs == 3, 'tables(plain lower-case pattern) lists the 3 test tables: ' . scalar(@$tabs));
        check(@{ $CAT->can('tables')->($c, pattern => '"icx\\_perl\\_b1\\_%"', schema_pattern => $s) } == 0, 'tables(quoted lower-case pattern) keeps its case and lists none');
        check(not_found(sub { $CAT->can('query')->($c, 'columns', relation => lc $T, schema => $s) }), 'the generic query() does not fold: lower-case names find nothing');
        check(@{ $CAT->can('query')->($c, 'columns', relation => $T, schema => $S) } == 2, 'the generic query() takes names as NPS stores them');
        check($CAT->can('ddl')->($c, 'table', lc $T, schema => $s) =~ /\ACREATE TABLE "\Q$S\E"\."\Q$T\E"/, 'ddl(lower-case table) renders the upper-case table');
        check(not_found(sub { $CAT->can('ddl')->($c, 'table', 'icx_perl_b1_nosuch', schema => $s) }), 'ddl() of a missing table is a not-found error');
        # export_ddl
        my $x1 = $CAT->can('export_ddl')->($c, $s, objects => ['table']);
        my $x2 = $CAT->can('export_ddl')->($c, $S, objects => ['table']);
        my $x3 = $CAT->can('export_ddl')->($c, quote($S), objects => ['table']);
        check(@$x1 && "@$x1" eq "@$x2" && "@$x2" eq "@$x3", "export_ddl(c, '$s') gives the same statements as export_ddl(c, '$S') and export_ddl(c, '\"$S\"'): " . scalar(@$x1));
        check((grep { /\Q"$T"\E/ } @$x1) >= 1, 'the export holds the test table');
        my $e = eval { $CAT->can('export_ddl')->($c, quote($s)); 1 } ? undef : $@;
        check($e && $e->not_found && $e =~ /found no schema '\Q$s\E'/, "export_ddl(c, '\"$s\"') finds no schema (a quoted lower-case schema): " . short($e));
        # DBI
        my $dbh = DBI->connect("dbi:SmartWire:host=$hosts[$i];database=$db", $user, $pass, { RaiseError => 0, PrintError => 0 });
        my $sth = $dbh->table_info(undef, $S, $TM, 'TABLE');
        my $rows = $sth ? $sth->fetchall_arrayref : [];
        check(@$rows == 1 && $rows->[0][2] eq $TM, 'DBI table_info takes the stored name: ICX_PERL_B1_Mixed is found');
        $sth = $dbh->table_info(undef, $S, uc $TM, 'TABLE');
        check($sth && @{ $sth->fetchall_arrayref } == 0, 'DBI table_info does not fold (ICX_PERL_B1_MIXED finds no table)');
        my $r = $dbh->func(lc $T, schema => $s, 'sw_columns');
        check($r && @$r == 2, 'DBI sw_columns folds a plain name');
        $dbh->disconnect;

        # ---- #944 ----
        my $ddl = $CAT->can('ddl_statements')->($c, 'table', $T, schema => quote($S));
        check($ddl->[0] =~ /\Q'it''s \E\\\Q ; x'\E/, "the default 'it''s \\ ; x' is rendered as data: " . join(' ', grep { /DEFAULT/ } split /\n/, $ddl->[0]));
        my @before = map { $_->{coldefault} } @{ $CAT->can('columns')->($c, quote($T), schema => quote($S)) };
        $c->query("DROP TABLE $T");
        $c->query($_) for @$ddl;
        my @after = map { $_->{coldefault} } @{ $CAT->can('columns')->($c, quote($T), schema => quote($S)) };
        check(join('|', map { $_ // '' } @before) eq join('|', map { $_ // '' } @after), 'the default is the same data after a drop and a re-create from the DDL');
        # Real rows with one field replaced by hostile text of another user: refused.
        my $doc = $CAT->can('document')->();
        my $version = $CAT->can('server_version')->($c);
        for my $hostile ('0; DROP TABLE ICX_PERL_B1_T', '0 -- x', "'abc", '0 /* a /* b */ ; */ , 1', '0 /* open') {
            my $res = eval {
                $CAT->can('render')->($doc, 'table', $version, { schema => $S, relation => $T }, sub {
                    my ($key, $p) = @_;
                    my $rows = $CAT->can('_fetch')->($c, $doc, $key, $version, $p);
                    if ($key eq 'columns') { $_->{coldefault} = $hostile for grep { $_->{attname} eq 'NAME' } @$rows }
                    return $rows;
                });
            };
            my $nested = $hostile =~ /\A0 \/\* a \/\* b \*\/ ; \*\//;
            if ($nested) { check($res && $res->[0] =~ /DEFAULT \Q$hostile\E/, 'a ; inside a nested comment of real rows stays data (the depth is counted)') }
            else { check(!$res && "$@" =~ /DDL field 'coldefault'/, "hostile default [$hostile] of real rows is refused: " . short($@)) }
        }
        check(@{ $CAT->can('columns')->($c, quote($T), schema => quote($S)) } == 2, 'the table is intact: nothing of the hostile text ran');

        # ---- section 6 ----
        $c->query("DELETE FROM $T");
        $c->transaction(sub { $_[0]->query("INSERT INTO $T (ID) VALUES (1)"); $_[0]->query("INSERT INTO $T (ID) VALUES (2)") });
        check($c->query("SELECT COUNT(*) FROM $T")->{rows}[0][0] == 2, 'transaction(): the block commits');
        check($c->status_message eq 'SELECT', 'status_message after SELECT is the tag: ' . ($c->status_message // 'undef'));
        $c->query("INSERT INTO $T (ID) VALUES (3)");
        check($c->status_message eq 'INSERT 0 1', 'status_message after INSERT: ' . ($c->status_message // 'undef'));
        my $died = eval { $c->transaction(sub { $_[0]->query("INSERT INTO $T (ID) VALUES (4)"); die "my error\n" }); 1 } ? undef : $@;
        check($died && $died eq "my error\n" && $c->query("SELECT COUNT(*) FROM $T")->{rows}[0][0] == 3, 'transaction(): a die rolls back and the error goes on');
        my $caught = eval {
            $c->transaction(sub { $_[0]->query("INSERT INTO $T (ID) VALUES (5)"); eval { $_[0]->query('SELECT * FROM ICX_PERL_B1_NOSUCH') }; 1 });
            1;
        } ? undef : $@;
        check($caught && $caught =~ /rolled back, not committed/ && $caught =~ /40000/ && $c->query("SELECT COUNT(*) FROM $T")->{rows}[0][0] == 3,
            'transaction(): a caught failure ends in "rolled back, not committed" (40000); the row is not stored: ' . short($caught));
        check($c->transaction_status eq 'idle', 'the session is idle after each block');
        my $nested = eval { $c->transaction(sub { $_[0]->transaction(sub { 1 }) }); 1 } ? undef : $@;
        check($nested && $nested =~ /nested transaction\(\)/ && $c->transaction_status eq 'idle', 'a nested block is refused and the outer block rolls back: ' . short($nested));
        my $inblock = eval { $c->transaction(sub { $_[0]->query('COMMIT') }); 1 } ? undef : $@;
        check($inblock && $inblock =~ /COMMIT or ROLLBACK in the SQL text inside transaction\(\)/ && $c->transaction_status eq 'idle', 'COMMIT as SQL text inside the block is refused: ' . short($inblock));
        my $dh = DBI->connect("dbi:SmartWire:host=$hosts[$i];database=$db", $user, $pass, { RaiseError => 0, PrintError => 0 });
        $dh->func(sub { $_[0]->do("INSERT INTO $T (ID) VALUES (10)"); 1 }, 'sw_transaction');
        check($dh->selectrow_array("SELECT COUNT(*) FROM $T") == 4, 'sw_transaction: the block commits');
        check($dh->{sw_statusmessage} eq 'SELECT', 'DBI sw_statusmessage after SELECT: ' . ($dh->{sw_statusmessage} // 'undef'));
        my $d2 = eval { $dh->func(sub { $_[0]->do("INSERT INTO $T (ID) VALUES (11)"); die "dbi error\n" }, 'sw_transaction'); 1 } ? undef : $@;
        check($d2 eq "dbi error\n" && $dh->selectrow_array("SELECT COUNT(*) FROM $T") == 4, 'sw_transaction: a die rolls back');
        my $sth2 = $dh->prepare("SELECT ID FROM $T ORDER BY ID");
        $sth2->execute;
        check(($sth2->{sw_rownumber} // -1) == 0, 'sw_rownumber is 0 after execute');
        $sth2->fetchrow_arrayref; $sth2->fetchrow_arrayref;
        check(($sth2->{sw_rownumber} // -1) == 2, 'sw_rownumber is 2 after two rows');
        1 while $sth2->fetchrow_arrayref;
        check(($sth2->{sw_statusmessage} // '') eq 'SELECT', 'sth sw_statusmessage after the last row: ' . ($sth2->{sw_statusmessage} // 'undef'));
        $dh->disconnect;
        # on_connect
        my $seen;
        my $oc = Smart::Wire::Client->connect(host => $hosts[$i], database => $db, user => $user, password => $pass,
            on_connect => sub { $seen = $_[0]->query('SELECT 1 AS ONE')->{rows}[0][0] });
        check($seen == 1 && $oc->transaction_status eq 'idle', 'on_connect runs a query before connect returns');
        $oc->disconnect;
        my $oc2 = eval { Smart::Wire::Client->connect(host => $hosts[$i], database => $db, user => $user, password => $pass,
            on_connect => sub { $_[0]->query('SELECT * FROM ICX_PERL_B1_NOSUCH') }) };
        check(!$oc2 && $@ =~ /ICX_PERL_B1_NOSUCH|does not exist|relation/i, 'on_connect: a failing statement fails the connect: ' . short($@));
        my $oc3 = eval { Smart::Wire::Client->connect(host => $hosts[$i], database => $db, user => $user, password => $pass,
            on_connect => sub { $_[0]->query('BEGIN') }) };
        check(!$oc3 && $@ =~ /on_connect left a transaction open/, 'on_connect: a transaction left open fails the connect');
        1;
    };
    print "  ERROR - $@" unless $ok;
    $failed++ unless $ok;
    eval { cleanup($c) };
    my $left = eval { leftovers($c) };
    check(defined $left && $left == 0, 'no ICX_PERL_B1_* object is left' . (defined $left ? '' : ": $@"));
    eval { $c->disconnect };
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

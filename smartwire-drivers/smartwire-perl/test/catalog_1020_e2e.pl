#!/usr/bin/env perl
# Live #1020: the catalog API and the DDL reconstruction on real objects.
# It creates I1020_P, I1020_T, I1020_V, I1020_S, I1020_Y and I1020_PROC,
# reads them through Smart::Wire::Catalog and through DBI, takes the DDL,
# drops the objects, runs the DDL and takes the DDL again: the two texts
# must be equal. It drops all objects at the end.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl catalog_1020_e2e.pl
# Small queries only: NPS 7.2 is fragile.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use Smart::Wire::Catalog;
use DBI;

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
my $CAT = 'Smart::Wire::Catalog';
my @DROPS = ('DROP VIEW I1020_V', 'DROP SYNONYM I1020_Y', 'DROP TABLE I1020_T', 'DROP TABLE I1020_P',
             'DROP SEQUENCE I1020_S', 'DROP PROCEDURE I1020_PROC(INTEGER)');
my $PROC = "CREATE OR REPLACE PROCEDURE I1020_PROC(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS\n"
         . "BEGIN_PROC\nBEGIN\n  RETURN \$1 + 1; -- it's a 'quoted' text\nEND;\nEND_PROC";

for my $i (0 .. $#hosts) {
    my $h = $hosts[$i];
    printf "host %d:\n", $i + 1;
    my $c = Smart::Wire::Client->connect(host => $h, database => $db, user => $user, password => $pass);
    my $ok = eval {
        my $ver = join '.', @{ Smart::Wire::Catalog::server_version($c) };
        check($ver =~ /\A\d+\.\d+/, "server_version: $ver");
        my $schema = $c->query('SELECT current_schema')->{rows}[0][0];
        my $cur_db = $c->query('SELECT current_catalog')->{rows}[0][0];
        eval { $c->query($_) } for @DROPS;
        $c->query('CREATE TABLE I1020_P (PCUST VARCHAR(20) NOT NULL, NAME NVARCHAR(30), '
            . 'CONSTRAINT I1020_P_PK PRIMARY KEY (PCUST)) DISTRIBUTE ON (PCUST)');
        $c->query('CREATE TABLE I1020_T (ID INTEGER NOT NULL, CUST VARCHAR(20) DEFAULT \'x\', '
            . 'AMT NUMERIC(10,2), D DATE, "Mixed Col" BIGINT, '
            . 'CONSTRAINT I1020_T_PK PRIMARY KEY (ID), CONSTRAINT I1020_T_UQ UNIQUE (CUST, ID), '
            . 'CONSTRAINT I1020_T_FK FOREIGN KEY (CUST) REFERENCES I1020_P (PCUST)) '
            . 'DISTRIBUTE ON (CUST, ID) ORGANIZE ON (AMT)');
        $c->query("COMMENT ON TABLE I1020_T IS 'it''s the #1020 table'");
        $c->query("COMMENT ON COLUMN I1020_T.CUST IS 'the customer'");
        $c->query('CREATE VIEW I1020_V AS SELECT ID, CUST FROM I1020_T WHERE AMT > 0');
        $c->query('CREATE SEQUENCE I1020_S AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE');
        $c->query('CREATE SYNONYM I1020_Y FOR I1020_T');
        my $has_proc = eval { $c->query($PROC); 1 };
        print "  NOTE - CREATE PROCEDURE refused, the procedure checks do not run: $@" unless $has_proc;

        # ---- the lists ----
        my @s = (schema_pattern => Smart::Wire::Catalog::escape_like($schema));
        my $dbs = Smart::Wire::Catalog::databases($c);
        check(scalar(grep { $_->{database} eq $cur_db } @$dbs), 'databases: the current database is in the list (' . scalar(@$dbs) . ' rows)');
        my $schemas = Smart::Wire::Catalog::schemas($c);
        check(scalar(grep { $_->{schema} eq $schema } @$schemas), 'schemas: the current schema is in the list');
        my $t = Smart::Wire::Catalog::tables($c, pattern => 'I1020\\_%', @s);
        check(join(',', map { $_->{tablename} } @$t) eq 'I1020_P,I1020_T' && $t->[1]{objtype} eq 'TABLE'
              && $t->[1]{description} eq "it's the #1020 table" && !defined $t->[0]{description},
              'tables: the 2 tables, the type, the comment, NULL for no comment');
        check(!@{ Smart::Wire::Catalog::tables($c, pattern => 'I1020XT', @s) }, "tables: '_' is escaped by escape_like, 'I1020XT' matches nothing")
            if $c->query('SELECT 1')->{rows}[0][0];
        check(!@{ Smart::Wire::Catalog::tables($c, pattern => "x' OR '1'='1") }, 'tables: a pattern with quotes is a value, it matches nothing');
        my $t2 = Smart::Wire::Catalog::tables($c, pattern => 'I1020\\_T', database => $cur_db, @s);
        check(@$t2 == 1, 'tables: the database option reads the catalog of the named database');
        my $v = Smart::Wire::Catalog::views($c, pattern => 'I1020\\_%', @s);
        check(@$v == 1 && $v->[0]{viewname} eq 'I1020_V', 'views: the view');
        my $q = Smart::Wire::Catalog::sequences($c, pattern => 'I1020\\_%', @s);
        check(@$q == 1 && $q->[0]{seqname} eq 'I1020_S', 'sequences: the sequence');
        my $y = Smart::Wire::Catalog::synonyms($c, pattern => 'I1020\\_%', @s);
        check(@$y == 1 && $y->[0]{synonym_name} eq 'I1020_Y' && $y->[0]{refobjname} eq 'I1020_T', 'synonyms: the synonym and its target');
        if ($has_proc) {
            my $p = Smart::Wire::Catalog::procedures($c, pattern => 'I1020\\_%', @s);
            check(@$p == 1 && $p->[0]{procedure} eq 'I1020_PROC' && $p->[0]{arguments} eq '(INTEGER)',
                'procedures: the procedure and its arguments [' . ($p->[0] ? $p->[0]{arguments} : '') . ']');
        }
        my $cols = Smart::Wire::Catalog::columns($c, 'I1020_T', schema => $schema);
        check(join(',', map { $_->{attname} } @$cols) eq 'ID,CUST,AMT,D,Mixed Col', 'columns: the 5 columns in order');
        check($cols->[0]{format_type} eq 'INTEGER' && $cols->[1]{format_type} eq 'CHARACTER VARYING(20)'
              && $cols->[2]{format_type} eq 'NUMERIC(10,2)' && $cols->[1]{description} eq 'the customer',
              "columns: the types and the comment [$cols->[0]{attnotnull}|$cols->[1]{coldefault}]");
        my $vc = Smart::Wire::Catalog::columns($c, 'I1020_V', schema => $schema);
        check(@$vc == 2, 'columns: the columns of a view');
        my $k = Smart::Wire::Catalog::keys($c, 'I1020_T', schema => $schema);
        check(@{ $k->{primary_key} } == 1 && $k->{primary_key}[0]{attname} eq 'ID'
              && join(',', map { $_->{attname} } @{ $k->{unique_keys} }) eq 'CUST,ID'
              && @{ $k->{foreign_keys} } == 1 && $k->{foreign_keys}[0]{pkrelation} eq 'I1020_P'
              && !@{ $k->{referencing_keys} }, 'keys: the primary, unique and foreign key of I1020_T');
        my $kp = Smart::Wire::Catalog::keys($c, 'I1020_P', schema => $schema);
        check(@{ $kp->{referencing_keys} } == 1 && $kp->{referencing_keys}[0]{relation} eq 'I1020_T', 'keys: the key that refers to I1020_P');

        # ---- not found is an error, never an empty answer ----
        for my $case (['columns', sub { Smart::Wire::Catalog::columns($c, 'I1020_NONE', schema => $schema) }],
                      ['keys',    sub { Smart::Wire::Catalog::keys($c, 'I1020_NONE', schema => $schema) }],
                      ['ddl',     sub { Smart::Wire::Catalog::ddl($c, 'table', 'I1020_NONE', schema => $schema) }]) {
            my $r = eval { $case->[1]->(); 1 };
            check(!$r && ref $@ && $@->can('not_found') && $@->not_found, "$case->[0]: an object that does not exist raises not_found");
        }
        {   # A failed read is the server error.
            my $r = eval { Smart::Wire::Catalog::tables($c, database => 'I1020_NO_SUCH_DB'); 1 };
            check(!$r && ref $@ eq 'Smart::Wire::Client::Error', 'tables: a database that does not exist is the server error [' . (split /\n/, "$@")[0] . ']');
            check($c->query('SELECT 7')->{rows}[0][0] == 7, 'the connection works after the error');
        }

        # ---- DBI ----
        my $dbh = DBI->connect("dbi:SmartWire:host=$h;database=$db", $user, $pass, { RaiseError => 1, PrintError => 0 });
        my $rows = $dbh->table_info(undef, $schema, 'I1020\\_%', undef)->fetchall_arrayref;
        check(join('|', map { "$_->[2]:$_->[3]" } @$rows) eq 'I1020_S:SEQUENCE|I1020_Y:SYNONYM|I1020_P:TABLE|I1020_T:TABLE|I1020_V:VIEW',
            'DBI table_info: ' . join('|', map { "$_->[2]:$_->[3]" } @$rows));
        check(join(',', map { $_->[2] } @{ $dbh->table_info(undef, $schema, 'I1020\\_%', 'TABLE')->fetchall_arrayref }) eq 'I1020_P,I1020_T', 'DBI table_info: the type TABLE');
        check(join(',', sort grep { /I1020_/ } $dbh->tables(undef, $schema, 'I1020\\_%', 'VIEW')) =~ /I1020_V/, 'DBI tables: the view');
        $rows = $dbh->column_info(undef, $schema, 'I1020\\_T', '%')->fetchall_arrayref({});
        check(@$rows == 5 && $rows->[1]{COLUMN_NAME} eq 'CUST' && $rows->[1]{DATA_TYPE} == DBI::SQL_VARCHAR() && $rows->[1]{COLUMN_SIZE} == 20
              && $rows->[0]{NULLABLE} == 0 && $rows->[2]{DECIMAL_DIGITS} == 2 && $rows->[3]{DATA_TYPE} == DBI::SQL_TYPE_DATE()
              && $rows->[4]{DATA_TYPE} == DBI::SQL_BIGINT(), 'DBI column_info: the 5 columns with their types');
        check(join(',', $dbh->primary_key(undef, $schema, 'I1020_T')) eq 'ID', 'DBI primary_key: ID');
        $rows = $dbh->foreign_key_info(undef, $schema, 'I1020_P', undef, $schema, 'I1020_T')->fetchall_arrayref({});
        check(@$rows == 1 && $rows->[0]{PKCOLUMN_NAME} eq 'PCUST' && $rows->[0]{FKCOLUMN_NAME} eq 'CUST' && $rows->[0]{FK_NAME} eq 'I1020_T_FK',
            'DBI foreign_key_info: the foreign key');
        check(!@{ $dbh->column_info(undef, $schema, 'I1020\\_NONE', '%')->fetchall_arrayref }, 'DBI column_info: no such table gives no rows');
        my $func_ddl = $dbh->func('table', 'I1020_T', schema => $schema, 'sw_ddl');
        $dbh->disconnect;

        # ---- DDL: take it, drop, run it, take it again ----
        my %ddl;
        my @kinds = (['table', 'I1020_P'], ['table', 'I1020_T'], ['view', 'I1020_V'], ['sequence', 'I1020_S', database => $cur_db],
                     ['synonym', 'I1020_Y'], ($has_proc ? ['procedure', 'I1020_PROC', arguments => '(INTEGER)'] : ()));
        for my $kd (@kinds) {
            my ($kind, $name, @more) = @$kd;
            $ddl{$name} = Smart::Wire::Catalog::ddl_statements($c, $kind, $name, schema => $schema, @more);
            print "    $_\n" for map { split /\n/ } @{ $ddl{$name} };
        }
        check($func_ddl eq join("\n", @{ $ddl{I1020_T} }), 'DBI func sw_ddl: the same text as Smart::Wire::Catalog::ddl');
        my $tt = join "\n", @{ $ddl{I1020_T} };
        check($tt =~ /"ID" INTEGER NOT NULL/ && $tt =~ /"CUST" CHARACTER VARYING\(20\) DEFAULT 'x'/ && $tt =~ /"Mixed Col" BIGINT/
              && $tt =~ /CONSTRAINT "I1020_T_PK" PRIMARY KEY \("ID"\)/ && $tt =~ /CONSTRAINT "I1020_T_UQ" UNIQUE \("CUST", "ID"\)/
              && $tt =~ /FOREIGN KEY \("CUST"\) REFERENCES "\Q$schema\E"\."I1020_P" \("PCUST"\)/
              && $tt =~ /DISTRIBUTE ON \("CUST", "ID"\)/ && $tt =~ /ORGANIZE ON \("AMT"\)/
              && $tt =~ /COMMENT ON TABLE "\Q$schema\E"\."I1020_T" IS 'it''s the #1020 table';/
              && $tt =~ /COMMENT ON COLUMN "\Q$schema\E"\."I1020_T"\."CUST" IS 'the customer';/,
              'ddl table: columns, NOT NULL, DEFAULT, keys, DISTRIBUTE ON, ORGANIZE ON, comments');
        eval { $c->query($_) } for @DROPS;
        check(!@{ Smart::Wire::Catalog::tables($c, pattern => 'I1020\\_%', @s) }, 'the objects are dropped');
        for my $kd (@kinds) {
            for my $st (@{ $ddl{ $kd->[1] } }) {
                (my $sql = $st) =~ s/;\s*\z//;
                $c->query($sql);
            }
        }
        for my $kd (@kinds) {
            my ($kind, $name, @more) = @$kd;
            my $again = Smart::Wire::Catalog::ddl_statements($c, $kind, $name, schema => $schema, @more);
            check(join("\n", @$again) eq join("\n", @{ $ddl{$name} }), "ddl $kind $name: the server accepts the DDL, and the new object gives the same DDL");
        }
        if ($has_proc) { check($c->query('CALL I1020_PROC(41)')->{rows}[0][0] == 42, 'the procedure made from the DDL works') }
        1;
    };
    my $err = $@;
    eval { $c->query('ROLLBACK') };
    eval { $c->query($_) } for @DROPS;
    my $left = eval { scalar @{ Smart::Wire::Catalog::tables($c, pattern => 'I1020\\_%') } };
    check(defined $left && $left == 0, 'no I1020 table is left');
    eval { $c->disconnect };
    unless ($ok) { $failed++; print "  FAILED - host " . ($i + 1) . " stopped: $err\n" }
}
print "passed $passed, failed $failed\n";
exit($failed ? 1 : 0);

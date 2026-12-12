#!/usr/bin/env perl
# Test for #1020: the catalog API and the DDL reconstruction read every
# query and DDL rule from catalog-queries.json. Offline:
# 1. the shipped file is a byte copy of the shared file;
# 2. the Perl reader builds the same SQL and values, and renders the same
#    DDL text, as the reference reader packaging/catalog_queries.py
#    (catalog_1020_expected.json, written by catalog_1020_fixture.py);
# 3. values go through the literal API of the driver, identifiers are
#    checked and quoted, a failed read raises and never gives an empty list;
# 4. the DBI methods table_info, column_info, primary_key_info and
#    foreign_key_info, and the driver methods through $dbh->func.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP;
use DBI;
use Smart::Wire::Client;
use Smart::Wire::Catalog;

$| = 1;
my $f = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $f++; warn "FAILED: $msg\n" }
sub slurp { open my $fh, '<:raw', $_[0] or die "$_[0]: $!"; local $/; my $t = <$fh>; return $t }
my $CAT = 'Smart::Wire::Catalog';
sub fails(&$$) {    # the code must die with an error that matches
    my ($code, $re, $msg) = @_;
    my $ok = eval { $code->(); 1 };
    check(!$ok && "$@" =~ $re, "$msg (got: " . ($ok ? 'no error' : "$@") . ')');
    return $@;
}

# ---- 1. the shipped file ----------------------------------------------------------
my $shipped = "$FindBin::Bin/../lib/Smart/Wire/catalog-queries.json";
my $master  = "$FindBin::Bin/../../catalog-queries.json";
check(-f $shipped, 'the driver ships catalog-queries.json next to Smart::Wire::Catalog');
if (-f $master) { check(slurp($shipped) eq slurp($master), 'the shipped file is a byte copy of the shared file') }
else { print "skip - the shared file is not here (an installed driver)\n" }
my $doc = Smart::Wire::Catalog::document();
check(ref $doc eq 'HASH' && $doc == Smart::Wire::Catalog::document(), 'the shipped file loads once per process');

{   # No catalog SQL and no DDL text in the code: the file holds them.
    for my $pm ('Smart/Wire/Catalog.pm', 'DBD/SmartWire.pm') {
        my $code = slurp("$FindBin::Bin/../lib/$pm");
        $code =~ s/^__END__.*\z//ms;
        $code =~ s/^\s*#.*$//mg;
        my @hits = $code =~ /(\b_v_[a-z]+\w*|\bSELECT\s+\w+.*\bFROM\b|\bCREATE\s+(?:TABLE|VIEW|SEQUENCE|SYNONYM)\b|\bDISTRIBUTE ON\b)/g;
        @hits = grep { !/\A_v_\z/ && $_ ne '_v_x' } @hits;
        check(!@hits, "$pm holds no catalog SQL: @hits");
    }
}

# A damaged or newer file is an error at load time.
my $tmp = "$FindBin::Bin/catalog_1020_tmp_$$.json";
sub with_doc {
    my ($change, $re, $msg) = @_;
    my $d = JSON::PP->new->utf8->decode(slurp($shipped));
    $change->($d);
    open my $fh, '>:raw', $tmp or die $!;
    print {$fh} ref $d ? JSON::PP->new->utf8->canonical->encode($d) : $d;
    close $fh;
    fails { Smart::Wire::Catalog::document($tmp) } $re, $msg;
}
with_doc(sub { $_[0]{version} = 2 }, qr/file version '2' is not supported/, 'file: a newer layout version is refused');
with_doc(sub { $_[0]{queries} = [] }, qr/'queries' must be a non-empty list/, 'file: no queries is refused');
with_doc(sub { $_[0]{queries}[3]{view} = '_v_table; DROP TABLE x' }, qr/'view' must be a _v_ view name/, 'file: a view that is not a _v_ name is refused');
with_doc(sub { delete $_[0]{queries}[2]{empty_means} }, qr/needs rule_order, is_active, sql and empty_means/, 'file: a row with no empty_means is refused');
with_doc(sub { $_[0]{queries}[2]{params}[0]{kind} = 'raw' }, qr/each param needs a name and a kind/, 'file: an unknown parameter kind is refused');
with_doc(sub { delete $_[0]{ddl}{statement_terminator} }, qr/'ddl' needs objects and statement_terminator/, 'file: no terminator is refused');
with_doc(sub { delete $_[0]{ddl}{objects}[0]{clauses}{create}{template} }, qr/clause 'create' needs a template/, 'file: a clause with no template is refused');
with_doc(sub { $_[0] = '{"version": 1, ' }, qr/cannot read /, 'file: text that is not JSON is refused');
fails { Smart::Wire::Catalog::document("$tmp.missing") } qr/cannot read /, 'file: a missing file is refused';
unlink $tmp;

# ---- 2. the same SQL and DDL as the reference reader --------------------------------
my $exp_path = "$FindBin::Bin/catalog_1020_expected.json";
my $expected = JSON::PP->new->utf8->decode(slurp($exp_path));
{   # Drift: when the reference reader is here, the fixture must be current.
    my $gen = "$FindBin::Bin/catalog_1020_fixture.py";
    my $now = (-f "$FindBin::Bin/../../../packaging/catalog_queries.py") ? `python3 "$gen" --print 2>/dev/null` : '';
    if (length $now) { check($now eq slurp($exp_path), 'the fixture is what the reference reader gives now') }
    else { print "skip - python3 or the reference reader is not here\n" }
}
my ($nb, $nd) = (0, 0);
for my $case (@{ $expected->{build} }) {
    my $what = "build $case->{key} " . JSON::PP->new->canonical->encode($case->{params}) . " on $case->{version}";
    my @got = eval { Smart::Wire::Catalog::build(
        Smart::Wire::Catalog::_query_row($doc, $case->{key}, $case->{version}), $case->{params}) };
    if ($case->{error}) { check(!@got && ref $@ eq 'Smart::Wire::Catalog::Error', "$what: an error, as the reference"); next }
    my $same = @got && $got[0] eq $case->{sql} && @{ $got[1] } == @{ $case->{values} }
        && !grep { "$got[1][$_]" ne $case->{values}[$_] } 0 .. $#{ $got[1] };
    $nb++ if $same;
    check($same, "$what: the SQL and the values of the reference" . ($same ? '' : " (got: " . ($got[0] // $@) . ')'));
}
for my $case (@{ $expected->{ddl} }) {
    my $what = "ddl $case->{kind} on $case->{version}";
    my $rows = $case->{rows};
    my $got = eval { Smart::Wire::Catalog::render($doc, $case->{kind}, $case->{version}, $case->{params},
        sub { my $r = $rows->{ $_[0] }; my $q = Smart::Wire::Catalog::_query_row($doc, $_[0], $case->{version});
              Smart::Wire::Catalog::_not_found('no row') if !@$r && $q->{empty_means} eq 'not_found'; $r }) };
    if ($case->{error}) { check(!$got && ref $@ eq 'Smart::Wire::Catalog::Error', "$what: an error, as the reference ($@)"); next }
    my $same = $got && join("\n--\n", @$got) eq join("\n--\n", @{ $case->{statements} });
    $nd++ if $same;
    check($same, "$what: the DDL text of the reference" . ($same ? '' : ' (got: ' . ($got ? join("\n", @$got) : $@) . ')'));
}
check($nb >= 40 && $nd >= 16, "the reference comparison ran ($nb SQL texts, $nd DDL texts)");

# ---- 3. the reader -----------------------------------------------------------------
check(join('.', @{ Smart::Wire::Catalog::parse_version('Release 7.2.1.11-P2 [Build 7]') }) eq '7.2.1.11', 'version: NPS 7.2 text');
check(join('.', @{ Smart::Wire::Catalog::parse_version('Release 11.2.1.10 [Build 300]') }) eq '11.2.1.10', 'version: NPS 11.2 text');
fails { Smart::Wire::Catalog::parse_version('no digits') } qr/no NPS version/, 'version: text with no number is an error';
check(Smart::Wire::Catalog::quote_identifier('a"b') eq '"a""b"', 'identifier: a double quote is doubled');
fails { Smart::Wire::Catalog::quote_identifier('') } qr/must not be empty/, 'identifier: empty is refused';
fails { Smart::Wire::Catalog::quote_identifier("a\0b") } qr/NUL/, 'identifier: a NUL is refused';
fails { Smart::Wire::Catalog::quote_identifier(undef) } qr/must be text/, 'identifier: undef is refused';
fails { Smart::Wire::Catalog::quote_identifier(['x']) } qr/must be text/, 'identifier: a reference is refused';
check(Smart::Wire::Catalog::escape_like('I1020_T%\\') eq 'I1020\\_T\\%\\\\', 'escape_like: _ % and backslash get a backslash');
check(join(',', Smart::Wire::Catalog::ddl_kinds()) eq 'table,view,procedure,synonym,sequence,external_table', 'ddl_kinds: the kinds of the file');
{
    my $row = Smart::Wire::Catalog::_query_row($doc, 'schemas', '11.2');
    fails { Smart::Wire::Catalog::build($row, { min_schemaid => '1; DROP' }) } qr/must be an integer/, 'build: an int parameter that is not a number is refused';
    fails { Smart::Wire::Catalog::build($row, { schema_pattern => "a\0b" }) } qr/NUL/, 'build: a NUL in a value is refused';
    fails { Smart::Wire::Catalog::build($row, { schema_pattern => ['x'] }) } qr/must be text/, 'build: a reference as a value is refused';
    fails { Smart::Wire::Catalog::build($row, { database => '' }) } qr/must not be empty/, 'build: an empty database is refused, it never means the current database';
}
{   # Rows are data: a new row changes the behaviour with no code change.
    my $d = JSON::PP->new->utf8->decode(slurp($shipped));
    my ($old) = grep { $_->{key} eq 'tables' } @{ $d->{queries} };
    my %new = (%$old, rule_order => 5, min_nps => '11', view => '_v_table_new');
    push @{ $d->{queries} }, \%new;
    check(Smart::Wire::Catalog::_query_row($d, 'tables', '11.2.1.10')->{view} eq '_v_table_new', 'rows are data: a new row with a lower rule_order wins on NPS 11.2');
    check(Smart::Wire::Catalog::_query_row($d, 'tables', '7.2.1.11')->{view} eq '_v_table', 'rows are data: its min_nps keeps it off NPS 7.2');
    $new{is_active} = JSON::PP::false;
    check(Smart::Wire::Catalog::_query_row($d, 'tables', '11.2.1.10')->{view} eq '_v_table', 'rows are data: an inactive row is not used');
    $new{is_active} = JSON::PP::true; $new{min_nps} = undef; $new{max_nps} = '7.2';
    check(Smart::Wire::Catalog::_query_row($d, 'tables', '7.2.1.11')->{view} eq '_v_table_new', "rows are data: max_nps '7.2' holds 7.2.1.11");
    check(Smart::Wire::Catalog::_query_row($d, 'tables', '11.2.1.10')->{view} eq '_v_table', "rows are data: max_nps '7.2' does not hold 11.2");
    $_->{is_active} = JSON::PP::false for $old, \%new;
    fails { Smart::Wire::Catalog::_query_row($d, 'tables', '11.2') } qr/no active row for query 'tables'/, 'rows are data: no active row is an error';
}

# A fake client: the real class, with query() replaced. It keeps each SQL
# text that would go to the server and answers from %ANSWER (a regex of the
# view name => rows in the column order of the query row).
our (@SENT, %ANSWER, $DIE);
sub fake_client {
    my $c = bless { catalog_nps_version => undef }, 'Smart::Wire::Client';
    return $c;
}
{
    no warnings 'redefine';
    *Smart::Wire::Client::query = sub {
        my ($self, $sql) = @_;
        push @SENT, $sql;
        die $DIE if $DIE;
        return { columns => [{ name => 'VERSION' }], rows => [['Release 11.2.1.10 [Build 300]']] }
            if $sql =~ /version\(\)/;
        my ($list) = $sql =~ /\ASELECT (.*?) FROM /s or die "fake: no column list in $sql";
        my @cols;
        {   # the column list, split at commas outside parentheses
            my ($depth, $cur) = (0, '');
            for my $ch (split //, $list) {
                $depth++ if $ch eq '('; $depth-- if $ch eq ')';
                if ($ch eq ',' && !$depth) { push @cols, $cur; $cur = ''; next }
                $cur .= $ch;
            }
            push @cols, $cur;
        }
        @cols = map { my $x = $_; $x =~ s/^\s+|\s+$//g; $x =~ s/^.*\sAS\s+//is; $x =~ s/^\w+\.//; { name => uc $x } } @cols;
        for my $re (sort keys %ANSWER) {
            next unless $sql =~ /$re/;
            my $rows = $ANSWER{$re};
            # An equality test of the WHERE clause filters the fake rows.
            while ($sql =~ /\b(\w+) = '((?:[^']|'')*)'/g) {
                my ($k, $v) = ($1, $2);
                $rows = [ grep { !exists $_->{$k} || (defined $_->{$k} && $_->{$k} eq $v) } @$rows ];
            }
            return { columns => \@cols, rows => [ map { my $r = $_; [ map { $r->{ lc $_->{name} } } @cols ] } @$rows ] };
        }
        return { columns => \@cols, rows => [] };
    };
}
my $c = fake_client();
my $T_ROW = { database => 'DB', schema => 'ADMIN', tablename => 'I1020_T', objtype => 'TABLE', owner => 'ADMIN', description => 'a table', objid => 300001 };
my $E_ROW = { %$T_ROW, tablename => 'I1020_E', objtype => 'EXTERNAL TABLE', description => undef };
my $V_ROW = { database => 'DB', schema => 'ADMIN', viewname => 'I1020_V', owner => 'ADMIN', description => undef, objid => 300002 };
my @COLS = map { { database => 'DB', schema => 'ADMIN', relation => 'I1020_T', relation_type => 'TABLE', %$_ } } (
    { attnum => 1, attname => 'ID', format_type => 'INTEGER', attnotnull => 'true', coldefault => undef, description => undef, atttypid => 23, attcolleng => 4 },
    { attnum => 2, attname => 'CUST', format_type => 'CHARACTER VARYING(20)', attnotnull => 'false', coldefault => "'x'", description => 'the customer', atttypid => 1043, attcolleng => 20 },
    { attnum => 3, attname => 'AMT', format_type => 'NUMERIC(10,2)', attnotnull => 'false', coldefault => undef, description => undef, atttypid => 1700, attcolleng => 8 });
my @PK = ({ database => 'DB', schema => 'ADMIN', relation => 'I1020_T', constraintname => 'I1020_T_PK', conseq => 1, attname => 'ID', deferrable => 'NOT DEFERRABLE', deferred => 'INITIALLY IMMEDIATE' });
my @FK = ({ database => 'DB', schema => 'ADMIN', relation => 'I1020_T', constraintname => 'FK1', conseq => 1, attname => 'CUST',
            pkdatabase => 'DB', pkschema => 'ADMIN', pkrelation => 'I1020_P', pkattname => 'PCUST', pkconseq => 1,
            updt_type => 'NO ACTION', del_type => 'CASCADE', match_type => 'SIMPLE', deferrable => 'NOT DEFERRABLE',
            deferred => 'INITIALLY IMMEDIATE', refconstrname => 'I1020_P_PK' });
%ANSWER = ('_v_table WHERE' => [$T_ROW, $E_ROW], '_v_view WHERE' => [$V_ROW], '_v_relation_column' => \@COLS,
           q{contype = 'p'} => \@PK, q{contype = 'f' AND schema} => \@FK);

{   # server_version: one read for each connection.
    @SENT = ();
    my $v = Smart::Wire::Catalog::server_version($c);
    Smart::Wire::Catalog::server_version($c);
    check(join('.', @$v) eq '11.2.1.10' && @SENT == 1, 'server_version: read once and kept on the connection');
}
{   # A value goes through the literal API: quoted, each quote doubled.
    @SENT = ();
    my $rows = Smart::Wire::Catalog::tables($c, pattern => "x' OR '1'='1", schema_pattern => 'ADMIN', database => 'Od"d?');
    check($SENT[0] =~ /FROM "Od""d\?"\.\._v_table WHERE schema LIKE 'ADMIN' AND tablename LIKE 'x'' OR ''1''=''1' AND objtype LIKE '%' AND objid >  200000 /,
        "tables: values are literals with doubled quotes, the database is a quoted identifier: $SENT[0]");
    check(@$rows == 2 && $rows->[0]{tablename} eq 'I1020_T' && exists $rows->[1]{description} && !defined $rows->[1]{description},
        'tables: rows are hashes with lower-case keys; NULL is undef');
    @SENT = ();
    Smart::Wire::Catalog::tables($c, include_system => 1);
    check($SENT[0] =~ /objid >  0 /, 'tables: include_system lists the system objects');
    fails { Smart::Wire::Catalog::tables($c, pattern => "a\0b") } qr/NUL/, 'tables: a NUL in a pattern is refused';
    my $n = @SENT;
    fails { Smart::Wire::Catalog::tables($c, database => '') } qr/must not be empty/, 'tables: an empty database is refused';
    fails { Smart::Wire::Catalog::tables($c, schema => 'ADMIN') } qr/tables has no option schema/, 'tables: an unknown option is refused';
    check(@SENT == $n, 'tables: a refused call sends nothing');
}
{   # A failed read raises; it never gives an empty list.
    local $DIE = Smart::Wire::Client::Error->new("ERROR:  Permission denied on \"_V_TABLE\".\n");
    my $e = fails { Smart::Wire::Catalog::tables($c) } qr/Permission denied/, 'failed read: the server error comes through';
    check(ref $e eq 'Smart::Wire::Client::Error', 'failed read: the error object of the driver, unchanged');
}
{   # not_found and empty follow the file.
    local %ANSWER = ();
    my $none = Smart::Wire::Catalog::tables($c, pattern => 'NONE');
    check(ref $none eq 'ARRAY' && !@$none, "empty_means 'empty': no table is an empty list");
    my $e = fails { Smart::Wire::Catalog::columns($c, 'NONE', schema => 'ADMIN') } qr/found no row: no such object relation='NONE', schema='ADMIN'/,
        "empty_means 'not_found': no such relation raises";
    check(ref $e && $e->not_found && $e->sqlstate eq '42704', 'not found: ->not_found is true, SQLSTATE 42704');
    fails { Smart::Wire::Catalog::keys($c, 'NONE', schema => 'ADMIN') } qr/query 'table' found no row/, 'keys: no such table raises; it is never "no keys"';
    fails { Smart::Wire::Catalog::columns($c, undef, schema => 'ADMIN') } qr/needs the parameter 'relation'/, 'columns: a missing name is an error, never a NULL bind';
    fails { Smart::Wire::Catalog::ddl($c, 'table', 'NONE', schema => 'ADMIN') } qr/no such object/, 'ddl: no such table raises; never empty DDL';
}
{   # The server gives other columns than the file names: an error.
    no warnings 'redefine';
    my $orig = \&Smart::Wire::Client::query;
    local *Smart::Wire::Client::query = sub { my $r = $orig->(@_); shift @{ $r->{columns} } if $_[1] !~ /version/; $r };
    fails { Smart::Wire::Catalog::tables($c) } qr/the server gave the columns schema, .* and the catalog file names database, schema/, 'columns of the answer differ from the file: an error';
    local *Smart::Wire::Client::query = sub { undef };
    fails { Smart::Wire::Catalog::tables($c) } qr/gave no result set/, 'no result set: an error';
}
{   # keys and ddl through the fake.
    my $k = Smart::Wire::Catalog::keys($c, 'I1020_T', schema => 'ADMIN');
    check(@{ $k->{primary_key} } == 1 && @{ $k->{foreign_keys} } == 1 && !@{ $k->{unique_keys} } && !@{ $k->{referencing_keys} },
        'keys: the four lists');
    my $ddl = Smart::Wire::Catalog::ddl($c, 'TABLE', 'I1020_T', schema => 'ADMIN');
    check($ddl =~ /\ACREATE TABLE "ADMIN"\."I1020_T"\n\(\n    "ID" INTEGER NOT NULL,\n    "CUST" CHARACTER VARYING\(20\) DEFAULT 'x',\n    "AMT" NUMERIC\(10,2\),\n    CONSTRAINT "I1020_T_PK" PRIMARY KEY \("ID"\),\n    CONSTRAINT "FK1" FOREIGN KEY \("CUST"\) REFERENCES "ADMIN"\."I1020_P" \("PCUST"\) ON UPDATE NO ACTION ON DELETE CASCADE\n\)\nDISTRIBUTE ON RANDOM;\nCOMMENT ON TABLE "ADMIN"\."I1020_T" IS 'a table';\nCOMMENT ON COLUMN "ADMIN"\."I1020_T"\."CUST" IS 'the customer';\z/,
        "ddl: the table text: $ddl");
    my $st = Smart::Wire::Catalog::ddl_statements($c, 'table', 'I1020_T', schema => 'ADMIN');
    check(@$st == 3 && !grep({ !/;\z/ } @$st), 'ddl_statements: 3 statements, each with its terminator');
    {
        local $ANSWER{'_v_table WHERE'} = [$E_ROW];
        fails { Smart::Wire::Catalog::ddl($c, 'table', 'I1020_E', schema => 'ADMIN') } qr/objtype is 'EXTERNAL TABLE': only a permanent table/, 'ddl: the guard of the file refuses an external table';
    }
    fails { Smart::Wire::Catalog::ddl($c, 'index', 'X', schema => 'ADMIN') } qr/no active row for DDL object 'index'/, 'ddl: an unknown kind is an error';
    fails { Smart::Wire::Catalog::ddl($c, 'table', 'T', schema => 'ADMIN', arguments => '()') } qr/has no option arguments/, 'ddl: an option that the kind does not have is refused';
    fails { Smart::Wire::Catalog::ddl($c, 'sequence', 'S', schema => 'ADMIN') } qr/needs the identifier 'database'/, 'ddl: a sequence needs the database';
    fails { Smart::Wire::Catalog::tables({}) } qr/first argument must be/, 'a wrong connection argument is refused';
}

# ---- 4. DBI ------------------------------------------------------------------------
my $drh = DBI->install_driver('SmartWire');
my ($dbh, $inner) = DBI::_new_dbh($drh, { Name => 'fake' });
$inner->STORE(Active => 0);
$inner->{sw_client} = $c;
$dbh->{RaiseError} = 0; $dbh->{PrintError} = 0;
{
    my $sth = $dbh->table_info(undef, 'ADMIN', '%', undef);
    my $rows = $sth->fetchall_arrayref;
    check("@{ $sth->{NAME} }" eq 'TABLE_CAT TABLE_SCHEM TABLE_NAME TABLE_TYPE REMARKS', 'table_info: the DBI column names');
    check(join('|', map { "$_->[2]:$_->[3]" } @$rows) eq 'I1020_E:EXTERNAL TABLE|I1020_T:TABLE|I1020_V:VIEW', 'table_info: tables and views, by type, schema and name');
    check($rows->[1][0] eq 'DB' && $rows->[1][1] eq 'ADMIN' && $rows->[1][4] eq 'a table', 'table_info: catalog, schema and remarks');
    $rows = $dbh->table_info('', '', 'I1020%', "'TABLE', VIEW")->fetchall_arrayref;
    check(join('|', map { $_->[2] } @$rows) eq 'I1020_T|I1020_V', 'table_info: the type list filters (quotes and blanks allowed)');
    @SENT = ();
    $rows = $dbh->table_info('OTHER', undef, undef, 'SEQUENCE')->fetchall_arrayref;
    check(!@$rows && @SENT == 1 && $SENT[0] =~ /FROM "OTHER"\.\._v_sequence /, 'table_info: a type asks only its own catalog view, in the named database');
    $rows = $dbh->table_info('', '', '', '%')->fetchall_arrayref;
    check(join(',', map { $_->[3] } @$rows) eq 'TABLE,EXTERNAL TABLE,TEMP TABLE,VIEW,SYNONYM,SEQUENCE', 'table_info: the list of table types');
    local $ANSWER{'_v_database'} = [{ database => 'DB' }, { database => 'OTHER' }];
    local $ANSWER{'_v_schema'} = [{ database => 'DB', schema => 'ADMIN' }];
    $rows = $dbh->table_info('%', '', '')->fetchall_arrayref;
    check(join(',', map { $_->[0] } @$rows) eq 'DB,OTHER', 'table_info: the list of databases');
    $rows = $dbh->table_info('', '%', '')->fetchall_arrayref;
    check(@$rows == 1 && $rows->[0][1] eq 'ADMIN', 'table_info: the list of schemas');
}
{
    my $sth = $dbh->column_info(undef, 'ADMIN', 'I1020\\_T', '%');
    my $rows = $sth->fetchall_arrayref({});
    check($sth->{NAME}[3] eq 'COLUMN_NAME' && @{ $sth->{NAME} } == 18, 'column_info: the 18 DBI columns');
    check(@$rows == 3 && $rows->[1]{COLUMN_NAME} eq 'CUST' && $rows->[1]{DATA_TYPE} == DBI::SQL_VARCHAR()
          && $rows->[1]{TYPE_NAME} eq 'CHARACTER VARYING(20)' && $rows->[1]{COLUMN_SIZE} == 20 && $rows->[1]{NULLABLE} == 1
          && $rows->[1]{IS_NULLABLE} eq 'YES' && $rows->[1]{COLUMN_DEF} eq "'x'" && $rows->[1]{REMARKS} eq 'the customer'
          && $rows->[1]{ORDINAL_POSITION} == 2 && $rows->[1]{CHAR_OCTET_LENGTH} == 20, 'column_info: a VARCHAR column');
    check($rows->[0]{DATA_TYPE} == DBI::SQL_INTEGER() && $rows->[0]{NULLABLE} == 0 && $rows->[0]{IS_NULLABLE} eq 'NO'
          && $rows->[0]{COLUMN_SIZE} == 10 && $rows->[0]{NUM_PREC_RADIX} == 10, 'column_info: an INTEGER NOT NULL column');
    check($rows->[2]{DATA_TYPE} == DBI::SQL_NUMERIC() && $rows->[2]{COLUMN_SIZE} == 10 && $rows->[2]{DECIMAL_DIGITS} == 2, 'column_info: NUMERIC(10,2)');
    $rows = $dbh->column_info(undef, 'ADMIN', 'I1020\\_T', 'C%')->fetchall_arrayref({});
    check(@$rows == 1 && $rows->[0]{COLUMN_NAME} eq 'CUST', 'column_info: the column pattern filters');
    $rows = $dbh->column_info(undef, undef, 'I1020%', 'ID')->fetchall_arrayref({});
    check(@$rows == 3, 'column_info: a table pattern reads the columns of each table and view that matches (' . scalar(@$rows) . ')');
    local %ANSWER = ();
    my $sth2 = $dbh->column_info(undef, 'ADMIN', 'NONE', undef);
    check($sth2 && !@{ $sth2->fetchall_arrayref }, 'column_info: no such table gives a result with no rows');
    local $DIE = Smart::Wire::Client::Error->new("ERROR:  Permission denied\n");
    check(!defined $dbh->column_info(undef, 'ADMIN', 'T', undef) && $dbh->errstr =~ /column_info failed: ERROR:  Permission denied/,
        'column_info: a failed read is a DBI error, never an empty result (' . ($dbh->errstr // '') . ')');
    check(!defined $dbh->table_info(undef, undef, undef, undef) && $dbh->errstr =~ /table_info failed/, 'table_info: a failed read is a DBI error');
}
{
    my $sth = $dbh->primary_key_info(undef, 'ADMIN', 'I1020_T');
    my $rows = $sth->fetchall_arrayref;
    check("@{ $sth->{NAME} }" eq 'TABLE_CAT TABLE_SCHEM TABLE_NAME COLUMN_NAME KEY_SEQ PK_NAME' && @$rows == 1
          && "@{ $rows->[0] }" eq 'DB ADMIN I1020_T ID 1 I1020_T_PK', 'primary_key_info: one row for each key column');
    check(join(',', $dbh->primary_key(undef, 'ADMIN', 'I1020_T')) eq 'ID', 'primary_key: the DBI method works on it');
    $rows = $dbh->primary_key_info(undef, undef, 'I1020_T')->fetchall_arrayref;
    check(@$rows == 1, 'primary_key_info: with no schema, the table of that name in every schema');
    $sth = $dbh->foreign_key_info(undef, undef, undef, undef, 'ADMIN', 'I1020_T');
    $rows = $sth->fetchall_arrayref({});
    check(@$rows == 1 && $rows->[0]{PKTABLE_NAME} eq 'I1020_P' && $rows->[0]{PKCOLUMN_NAME} eq 'PCUST' && $rows->[0]{FKTABLE_NAME} eq 'I1020_T'
          && $rows->[0]{FKCOLUMN_NAME} eq 'CUST' && $rows->[0]{KEY_SEQ} == 1 && $rows->[0]{UPDATE_RULE} == 3 && $rows->[0]{DELETE_RULE} == 0
          && $rows->[0]{FK_NAME} eq 'FK1' && $rows->[0]{PK_NAME} eq 'I1020_P_PK' && $rows->[0]{DEFERRABILITY} == 7, 'foreign_key_info: the keys of the foreign-key table');
    $rows = $dbh->foreign_key_info(undef, 'ADMIN', 'OTHER_P', undef, 'ADMIN', 'I1020_T')->fetchall_arrayref;
    check(!@$rows, 'foreign_key_info: the primary-key table filters');
    @SENT = ();
    $dbh->foreign_key_info(undef, 'ADMIN', 'I1020_T', undef, undef, undef)->fetchall_arrayref;
    check(scalar(grep { /pkschema = 'ADMIN' AND pkrelation = 'I1020_T'/ } @SENT), 'foreign_key_info: with only a primary-key table, the keys that refer to it');
    check(!defined $dbh->primary_key_info(undef, 'ADMIN', undef) && $dbh->errstr =~ /a table name is needed/, 'primary_key_info: no table name is an error');
    local %ANSWER = ();
    my $none = $dbh->primary_key_info(undef, 'ADMIN', 'NONE');
    check($none && !@{ $none->fetchall_arrayref }, 'primary_key_info: no such table gives a result with no rows');
}
{   # Driver methods through DBI func.
    my $rows = $dbh->func(schema_pattern => 'ADMIN', 'sw_tables');
    check(ref $rows eq 'ARRAY' && @$rows == 2 && $rows->[0]{tablename} eq 'I1020_T', 'func sw_tables: the rows of Smart::Wire::Catalog::tables');
    my $ddl = $dbh->func('table', 'I1020_T', schema => 'ADMIN', 'sw_ddl');
    check(defined $ddl && $ddl =~ /\ACREATE TABLE "ADMIN"\."I1020_T"/, 'func sw_ddl: the DDL text');
    my $st = $dbh->func('table', 'I1020_T', schema => 'ADMIN', 'sw_ddl_statements');
    check(ref $st eq 'ARRAY' && @$st == 3, 'func sw_ddl_statements: the statements');
    my $q = $dbh->func('table', schema => 'ADMIN', relation => 'I1020_T', 'sw_catalog_query');
    check(ref $q eq 'ARRAY' && @$q == 1 && $q->[0]{tablename} eq 'I1020_T', 'func sw_catalog_query: the generic entry point');
    for my $m (qw(sw_databases sw_schemas sw_views sw_procedures sw_synonyms sw_sequences)) {
        check(ref $dbh->func($m) eq 'ARRAY', "func $m: a list");
    }
    check(ref $dbh->func('I1020_T', schema => 'ADMIN', 'sw_keys') eq 'HASH', 'func sw_keys: the four lists');
    check(ref $dbh->func('I1020_T', schema => 'ADMIN', 'sw_columns') eq 'ARRAY', 'func sw_columns: a list');
    local %ANSWER = ();
    my $r = $dbh->func('NONE', schema => 'ADMIN', 'sw_columns');
    check(!defined $r && $dbh->errstr =~ /no such object/ && $dbh->state eq '42704', 'func sw_columns: no such relation is a DBI error with state 42704 (' . ($dbh->state // '') . ')');
    $r = $dbh->func('table', 'NONE', schema => 'ADMIN', 'sw_ddl');
    check(!defined $r && $dbh->errstr =~ /no such object/, 'func sw_ddl: no such table is a DBI error, never empty DDL');
}
$inner->{sw_client} = undef;

if ($f) { print "FAILED: $f check(s)\n"; exit 1 }
print "[OK] catalog_1020_test\n";

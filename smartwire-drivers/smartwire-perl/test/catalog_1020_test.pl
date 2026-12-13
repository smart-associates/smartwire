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
our $CASE = 'UPPERCASE';    # what the fake server says for SELECT identifier_case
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
        return { columns => [{ name => 'IDENTIFIER_CASE' }], rows => [[$CASE]] } if $sql eq 'SELECT identifier_case';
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
    my $rows = Smart::Wire::Catalog::tables($c, pattern => q{"x' OR '1'='1"}, schema_pattern => '"ADMIN"', database => '"Od""d?"');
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

# ---- 3b. the catalog extension: named lists, external table, DDL export -------------
{   # Each named list runs its own query row, with the values as literals.
    local %ANSWER = ('_v_table_storage_stat' => [{ schema => 'ADMIN', tablename => 'I1020_T', allocated_bytes => undef, used_bytes => undef, skew => undef }],
                     '_v_user' => [{ username => 'ADMIN' }], '_v_groupusers' => [{ groupname => 'G', username => 'U' }]);
    my @cases = (
        [ table_sizes    => [pattern => 'I1020\\_%', schema_pattern => 'ADMIN', database => 'DB'],
          qr/FROM "DB"\.\._v_table_storage_stat WHERE schema LIKE 'ADMIN' AND tablename LIKE 'I1020\\_%' AND objid >  200000 /s ],
        [ table_sizes    => [include_system => 1], qr/_v_table_storage_stat .*objid >  0 /s ],
        [ sessions       => [user_pattern => 'A%', database_pattern => 'D%'], qr/FROM _v_session WHERE COALESCE\(username, ''\) LIKE 'A%' AND COALESCE\(dbname, ''\) LIKE 'D%'/ ],
        [ running_queries => [], qr/FROM _v_qrystat ORDER BY/ ],
        [ query_history  => [user_pattern => 'ADM%'], qr/FROM _v_qryhist WHERE COALESCE\(qh_user, ''\) LIKE 'ADM%' AND COALESCE\(qh_database, ''\) LIKE '%'/ ],
        [ users          => [pattern => 'AD%'], qr/FROM _v_user WHERE username LIKE 'AD%'/ ],
        [ groups         => [pattern => 'G%'], qr/FROM _v_group WHERE groupname LIKE 'G%'/ ],
        [ group_members  => [group_pattern => 'G%', user_pattern => 'U%'], qr/FROM _v_groupusers WHERE groupname LIKE 'G%' AND username LIKE 'U%'/ ],
        [ functions      => [pattern => 'F%', schema_pattern => 'ADMIN'], qr/FROM _v_function WHERE schema LIKE 'ADMIN' AND function LIKE 'F%' AND objid >  200000 / ],
        [ functions      => [include_system => 1], qr/FROM _v_function .*objid >  0 /s ],
        [ aggregates     => [pattern => 'A%', database => 'DB'], qr/FROM "DB"\.\._v_aggregate WHERE schema LIKE '%' AND aggregate LIKE 'A%' AND objid >  200000 / ],
        [ aggregates     => [include_system => 1], qr/FROM _v_aggregate .*objid >  0 /s ],
        [ objects        => [pattern => 'O%', objtype_pattern => 'VIEW'], qr/FROM _v_objects WHERE schema LIKE '%' AND objname LIKE 'O%' AND objtype LIKE 'VIEW' AND objid >  200000 / ],
        [ objects        => [include_system => 1], qr/FROM _v_objects .*objid >  0 /s ],
        [ plain_views    => [pattern => 'V%', schema_pattern => 'ADMIN'], qr/FROM _v_view WHERE schema LIKE 'ADMIN' AND viewname LIKE 'V%' AND objtype = 'VIEW'/ ],
    );
    for my $case (@cases) {
        my ($fn, $args, $re) = @$case;
        @SENT = ();
        my $rows = eval { $CAT->can($fn)->($c, @$args) };
        check(ref $rows eq 'ARRAY' && @SENT == 1 && $SENT[0] =~ $re, "$fn(@$args): the SQL of its query row (" . ($@ || $SENT[0] // 'nothing sent') . ')');
    }
    my $sz = Smart::Wire::Catalog::table_sizes($c);
    check(@$sz == 1 && exists $sz->[0]{allocated_bytes} && !defined $sz->[0]{allocated_bytes} && !defined $sz->[0]{skew},
        'table_sizes: no storage is undef, never 0');
    check(@{ Smart::Wire::Catalog::users($c) } == 1 && Smart::Wire::Catalog::group_members($c)->[0]{username} eq 'U', 'users and group_members: rows are hashes');
    # No rows is a valid answer for a list; a failed read is an error, never an empty list.
    local %ANSWER = ();
    check(@{ Smart::Wire::Catalog::sessions($c) } == 0 && @{ Smart::Wire::Catalog::running_queries($c) } == 0, 'sessions and running_queries: an empty list is a valid answer');
    { local $DIE = Smart::Wire::Client::Error->new("ERROR:  Permission denied\n");
      fails { Smart::Wire::Catalog::sessions($c) } qr/Permission denied/, 'sessions: a failed read raises, never an empty list'; }
    fails { Smart::Wire::Catalog::users($c, user_pattern => 'x') } qr/users has no option user_pattern/, 'users: an unknown option is refused';
    fails { Smart::Wire::Catalog::running_queries($c, pattern => 'x') } qr/running_queries has no option pattern/, 'running_queries: it takes no option';
    fails { Smart::Wire::Catalog::aggregates($c, database => '') } qr/must not be empty/, 'aggregates: an empty database is refused';
    fails { Smart::Wire::Catalog::groups($c, pattern => "a\0b") } qr/NUL/, 'groups: a NUL in a pattern is refused';
    # external_table: one exact lookup; no row is not_found.
    @SENT = ();
    my $e = fails { Smart::Wire::Catalog::external_table($c, 'NONE', schema => 'ADMIN') } qr/no such object/, 'external_table: no such table raises';
    check($e->not_found && $e->sqlstate eq '42704' && $SENT[0] =~ /_v_external/, 'external_table: the error is not_found (42704)');
    fails { Smart::Wire::Catalog::external_table($c, 'T') } qr/needs the parameter 'schema'/, 'external_table: the schema is required';
}

{   # The DDL of an external table: rendered from rows by the rules of the file.
    my $case = (grep { $_->{kind} eq 'external_table' && !$_->{error} } @{ $expected->{ddl} })[0];
    check(defined $case && join("\n", @{ $case->{statements} }) =~ /\ACREATE EXTERNAL TABLE "ADMIN"\."I1020_E"\n\(\n    "ID" INTEGER NOT NULL,\n.*\nUSING\n\(\n    DATAOBJECT \('\/tmp\/i1020 it''s\.csv'\)/s,
        'ddl external_table: the reference gives CREATE EXTERNAL TABLE with the path as a literal');
    check(scalar(grep { $_ eq 'external_table' } Smart::Wire::Catalog::ddl_kinds()), 'ddl_kinds: external_table is a kind');
    my $n = grep { $_->{kind} eq 'external_table' && $_->{error} } @{ $expected->{ddl} };
    check($n == 10, "ddl external_table: five refusals for each of two versions are in the comparison ($n)");
}

# The export: replay the calls that the reference reader makes and compare.
sub replay_export {
    my ($case, $d) = @_;
    my @calls = @{ $case->{calls} };
    my (@seen_lists, $mismatch);
    my %is_list = map { $_->{list_query} => 1 } @{ $d->{ddl}{export}{order} }, $d->{ddl}{export}{schema_check};
    my $canon = JSON::PP->new->canonical;
    # The reference reader fetches the sources of one DDL object in the order
    # of the file, this reader in name order: a call is found by its key and
    # its parameters. The order of the LIST queries is checked on its own.
    my $fetch = sub {
        my ($key, $params) = @_;
        push @seen_lists, $key if $is_list{$key};
        my ($i) = grep { $calls[$_][0] eq $key && $canon->encode($calls[$_][1]) eq $canon->encode($params) } 0 .. $#calls;
        if (!defined $i) { $mismatch //= "$key " . $canon->encode($params); return [] }
        my ($want) = splice @calls, $i, 1;
        my $row = Smart::Wire::Catalog::_query_row($d, $key, $case->{version});
        Smart::Wire::Catalog::_not_found('no row') if !@{ $want->[2] } && $row->{empty_means} eq 'not_found';
        return $want->[2];
    };
    my $got = eval { Smart::Wire::Catalog::_export($d, Smart::Wire::Catalog::parse_version($case->{version}),
        $case->{schema}, $case->{database}, $case->{objects}, $fetch) };
    my $err = $@;
    my @want_lists = map { $_->[0] } grep { $is_list{ $_->[0] } } @{ $case->{calls} };
    $mismatch //= 'the order of the list queries: ' . join(',', @seen_lists) . ' (wanted ' . join(',', @want_lists) . ')'
        if "@seen_lists" ne "@want_lists";
    return ($got, $err, $mismatch, scalar @calls);
}
{
    my ($ok, $n) = (0, 0);
    for my $case (@{ $expected->{export} }) {
        my $what = "export_ddl $case->{schema} " . JSON::PP->new->canonical->allow_nonref->encode($case->{objects}) . " on $case->{version}";
        my ($got, $err, $mismatch, $left) = replay_export($case, $doc);
        check(!defined $mismatch && !$left, "$what: the same queries, in the same order, with the same parameters as the reference" . ($mismatch ? " (got $mismatch)" : $left ? " ($left calls unmade)" : ''));
        if ($case->{error}) { check(!$got && ref $err eq 'Smart::Wire::Catalog::Error', "$what: an error, as the reference ($err)"); next }
        my $same = $got && join("\n--\n", @$got) eq join("\n--\n", @{ $case->{statements} });
        $n++ if $same;
        check($same, "$what: the statements of the reference" . ($same ? '' : ' (got: ' . ($got ? scalar(@$got) . ' statements' : $err) . ')'));
    }
    check($n >= 5, "the export comparison ran ($n exports)");
    my @full = @{ $expected->{export}[0]{statements} };
    my @creates = map { /\ACREATE (?:OR REPLACE )?(\w+(?: TABLE)?) (?:"[^"]*"\.)?"([^"]+)"/ ? "$1 $2" : () } @full;
    check("@creates[0..5]" eq 'SEQUENCE I1020_SEQ TABLE I1020_T1 TABLE I1020_T2 TABLE I1020_T10 EXTERNAL TABLE I1020_E VIEW I1020_V1',
        'export_ddl: the sequence first, then tables in creation order (OBJID as a number), then the external table, then views (' . "@creates[0..5]" . ')');
    check($full[-1] =~ /CREATE SYNONYM/ || $full[-1] =~ /SYNONYM/, 'export_ddl: the synonym comes last');
    my ($bad) = grep { $_->{error} && $_->{schema} eq 'ADMIN' && !defined $_->{objects} } @{ $expected->{export} };
    my (undef, $err) = replay_export($bad, $doc);
    check("$err" =~ /DDL export of external_table .*I1020_E.*format is 'FIXED'/s, "export_ddl: a refused object stops the export and is named ($err)");
}
{   # The name of the objects filter: folding, string, empty, numbers.
    my $version = [11, 2, 1, 10];
    my $none = sub { [] };
    check(join(',', map { $_->{object} } Smart::Wire::Catalog::_export_rows($doc, $version, ['VIEW', 'Table'])) eq 'table,view', 'export: kinds fold to lower case; the order is the order of the file');
    fails { Smart::Wire::Catalog::_export_rows($doc, $version, 'table') } qr/must be a list of DDL kinds/, 'export: a plain string is an error';
    fails { Smart::Wire::Catalog::_export_rows($doc, $version, []) } qr/objects is empty/, 'export: an empty filter is an error';
    fails { Smart::Wire::Catalog::_export_rows($doc, $version, [1]) } qr/must be a list of DDL kinds/, 'export: a number is an error';
    fails { Smart::Wire::Catalog::_export_rows($doc, $version, [{}]) } qr/must be a list of DDL kinds/, 'export: a reference is an error';
    fails { Smart::Wire::Catalog::_export_rows($doc, $version, ['function']) } qr/no active row for function/, 'export: a kind that the file does not export is an error';
    check(join(',', map { $_->{object} } Smart::Wire::Catalog::_export_rows($doc, $version, undef)) eq 'sequence,table,external_table,view,procedure,synonym',
        'export: no filter gives the six kinds');
}
{   # The order is DATA: a changed file changes the export, with no code change.
    my $version = [11, 2, 1, 10];
    my $run = sub {
        my ($d, $kinds) = @_;
        my @asked;
        Smart::Wire::Catalog::_export($d, $version, 'ADMIN', undef, $kinds, sub {
            my ($key, $p) = @_;
            push @asked, $key . ($p->{objtype_pattern} ? ":$p->{objtype_pattern}" : '');
            return $key eq 'schemas' ? [{ schema => 'ADMIN' }] : [];
        });
        return join ',', grep { $_ ne 'schemas' } @asked;
    };
    my $fresh = sub { JSON::PP->new->utf8->decode(slurp($shipped)) };
    check($run->($fresh->(), undef) eq 'sequences,tables:TABLE,tables:EXTERNAL TABLE,plain_views,procedures,synonyms', 'export order: the shipped rows');
    my $d = $fresh->();
    $_->{rule_order} = 100 - $_->{rule_order} for @{ $d->{ddl}{export}{order} };
    check($run->($d, undef) eq 'synonyms,procedures,plain_views,tables:EXTERNAL TABLE,tables:TABLE,sequences', 'export order: new rule_order values reverse the export');
    $d = $fresh->();
    (grep { $_->{object} eq 'view' } @{ $d->{ddl}{export}{order} })[0]{is_active} = JSON::PP::false;
    check($run->($d, undef) eq 'sequences,tables:TABLE,tables:EXTERNAL TABLE,procedures,synonyms', 'export order: an inactive row is skipped');
    fails { $run->($d, ['view']) } qr/no active row for view/, 'export order: a kind with no active row is an error, never a skip';
    $d = $fresh->();
    (grep { $_->{object} eq 'procedure' } @{ $d->{ddl}{export}{order} })[0]{max_nps} = '7.2';
    check($run->($d, undef) eq 'sequences,tables:TABLE,tables:EXTERNAL TABLE,plain_views,synonyms', 'export order: max_nps keeps a row off NPS 11');
    $d = $fresh->();
    my ($syn) = grep { $_->{object} eq 'synonym' } @{ $d->{ddl}{export}{order} };
    push @{ $d->{ddl}{export}{order} }, { %$syn, rule_order => 5, list_query => 'sequences', ddl_params => { database => 'database', schema => 'schema', sequence => 'seqname' }, object => 'sequence' };
    check($run->($d, undef) =~ /\Asequences,sequences,/, 'export order: a new row of the file runs first, with no code change');
}
{   # The schema is checked first, with the exact name; a name that is not there is not_found.
    my $sent = 0;
    my $e = fails { Smart::Wire::Catalog::_export($doc, [11, 2], 'admin', undef, undef, sub { $sent++; [{ schema => 'ADMIN' }] }) }
        qr/found no schema 'admin'/, 'export: a schema in the wrong case is an error';
    check($e->not_found && $e->sqlstate eq '42704' && $sent == 1, 'export: the schema error is not_found, and no object was listed');
    fails { Smart::Wire::Catalog::_export($doc, [11, 2], '', undef, undef, sub { [] }) } qr/needs a schema name/, 'export: an empty schema is an error';
    fails { Smart::Wire::Catalog::_export($doc, [11, 2], undef, undef, undef, sub { [] }) } qr/needs a schema name/, 'export: no schema is an error';
    my $first;
    Smart::Wire::Catalog::_export($doc, [11, 2], 'MY_S', 'DB', undef, sub { $first //= $_[1]; $_[0] eq 'schemas' ? [{ schema => 'MY_S' }] : [] });
    check($first->{schema_pattern} eq 'MY\\_S' && $first->{database} eq 'DB' && $first->{min_schemaid} == 0, 'export: the schema goes to the LIKE parameter escaped');
    # A listed object that vanishes, a server failure.
    my $r = fails { Smart::Wire::Catalog::_export($doc, [11, 2], 'ADMIN', undef, ['table'], sub {
        my ($k, $p) = @_;
        return [{ schema => 'ADMIN' }] if $k eq 'schemas';
        return [{ database => 'DB', schema => 'ADMIN', tablename => 'GONE', objid => 1 }] if $k eq 'tables';
        Smart::Wire::Catalog::_not_found('no row') }) } qr/DDL export of table .*GONE.*no row/s, 'export: a listed object that is gone stops the export and is named';
    # A server failure in the middle of an export is not a refusal: the driver error comes through unchanged.
    my $srv = Smart::Wire::Client::Error->new("ERROR:  link lost\n");
    my $e3 = fails { Smart::Wire::Catalog::_export($doc, [11, 2], 'ADMIN', undef, ['table'], sub {
        my ($k) = @_;
        return [{ schema => 'ADMIN' }] if $k eq 'schemas';
        return [{ database => 'DB', schema => 'ADMIN', tablename => 'T', objid => 1 }] if $k eq 'tables';
        die $srv }) } qr/link lost/, 'export: a server failure while it renders an object raises';
    check(ref $e3 eq 'Smart::Wire::Client::Error', 'export: the server failure is the driver error, not a refusal');
    local $DIE = Smart::Wire::Client::Error->new("ERROR:  Permission denied\n");
    my $e2 = fails { Smart::Wire::Catalog::export_ddl($c, 'ADMIN') } qr/Permission denied/, 'export: a failed read raises';
    check(ref $e2 eq 'Smart::Wire::Client::Error', 'export: the error object of the driver, unchanged');
}
{   # The public call on a client: the schema check goes to the server first.
    local %ANSWER = ('_v_schema' => [{ database => 'DB', schema => 'ADMIN', owner => 'ADMIN', schemaid => 300000 }]);
    @SENT = ();
    my $st = Smart::Wire::Catalog::export_ddl($c, 'ADMIN');
    check(ref $st eq 'ARRAY' && !@$st && $SENT[0] =~ /FROM _v_schema WHERE schema LIKE 'ADMIN' AND schemaid >  0 / && @SENT == 7,
        'export_ddl: an existing schema with no object gives an empty list (' . scalar(@SENT) . ' queries)');
    fails { Smart::Wire::Catalog::export_ddl($c, 'ADMIN', objects => 'table') } qr/must be a list of DDL kinds/, 'export_ddl: a plain string is an error';
    fails { Smart::Wire::Catalog::export_ddl($c, 'ADMIN', object => ['table']) } qr/export_ddl has no option object/, 'export_ddl: an unknown option is an error';
    local %ANSWER = ();
    @SENT = ();
    my $e = fails { Smart::Wire::Catalog::export_ddl($c, 'NOPE') } qr/found no schema 'NOPE'/, 'export_ddl: no such schema is an error, never an empty list';
    check($e->not_found && @SENT == 1, 'export_ddl: no such schema is not_found and asks nothing more');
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
    for my $m (qw(sw_table_sizes sw_sessions sw_running_queries sw_query_history sw_users sw_groups sw_group_members
                  sw_functions sw_aggregates sw_objects sw_plain_views)) {
        check(ref $dbh->func($m) eq 'ARRAY', "func $m: a list");
    }
    local %ANSWER = ();
    check(!defined $dbh->func('NONE', schema => 'ADMIN', 'sw_external_table') && $dbh->state eq '42704', 'func sw_external_table: no such table is a DBI error with state 42704');
    check(!defined $dbh->func('NOPE', 'sw_export_ddl') && $dbh->errstr =~ /found no schema 'NOPE'/ && $dbh->state eq '42704', 'func sw_export_ddl: no such schema is a DBI error with state 42704');
    { local %ANSWER = ('_v_schema' => [{ database => 'DB', schema => 'ADMIN' }]);
      my $x = $dbh->func('ADMIN', 'sw_export_ddl'); check(ref $x eq 'ARRAY' && !@$x, 'func sw_export_ddl: the statements'); }
    my $r = $dbh->func('NONE', schema => 'ADMIN', 'sw_columns');
    check(!defined $r && $dbh->errstr =~ /no such object/ && $dbh->state eq '42704', 'func sw_columns: no such relation is a DBI error with state 42704 (' . ($dbh->state // '') . ')');
    $r = $dbh->func('table', 'NONE', schema => 'ADMIN', 'sw_ddl');
    check(!defined $r && $dbh->errstr =~ /no such object/, 'func sw_ddl: no such table is a DBI error, never empty DDL');
}
$inner->{sw_client} = undef;

if ($f) { print "FAILED: $f check(s)\n"; exit 1 }
print "[OK] catalog_1020_test\n";

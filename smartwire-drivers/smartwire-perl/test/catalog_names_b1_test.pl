#!/usr/bin/env perl
# Offline test of batch B1 (CATALOG-AND-LOAD.md 5.1, #944 and the NULL literal):
#
#  1. Names: a plain name and a plain LIKE pattern fold to the identifier_case
#     of the server, one query for each connection; a double-quoted name keeps
#     its case; each named catalog function folds; the generic query() does
#     not; an unknown identifier_case is an error; a character with no
#     single-character fold stays (the German sharp s).
#  2. The DBI standard methods take names as NPS stores them (no fold).
#  3. keys() of a table that does not exist is a not-found error.
#  4. #944 render hardening: a raw catalog fragment must stay one piece of one
#     statement. Block comments nest, as on NPS, in every statement scanner.
#  5. A NULL in a {f:literal} or {f:ident} placeholder is an error.
#
# Every guard has a case that makes it fire. No appliance is needed.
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
sub fails(&$$) {
    my ($code, $re, $msg) = @_;
    my @r = eval { $code->() };
    my $e = $@;
    check($e && "$e" =~ $re, "$msg (got: " . ($e ? "$e" : 'no error') . ')');
    return $e;
}
my $CAT = 'Smart::Wire::Catalog';
my $doc = $CAT->can('document')->();

# ---- a fake client: the real class with query() replaced -------------------------------
our (@SENT, %ANSWER, $CASE, $CASE_QUERIES);
$CASE = 'UPPERCASE';
{
    no warnings 'redefine';
    *Smart::Wire::Client::query = sub {
        my ($self, $sql) = @_;
        push @SENT, $sql;
        return { columns => [{ name => 'VERSION' }], rows => [['Release 11.2.1.10 [Build 300]']] } if $sql =~ /version\(\)/;
        if ($sql eq 'SELECT identifier_case') {
            $CASE_QUERIES++;
            return { columns => [{ name => 'IDENTIFIER_CASE' }], rows => [[$CASE]] };
        }
        my ($list) = $sql =~ /\ASELECT (.*?) FROM /s or die "fake: no column list in $sql";
        my @cols = map { my $x = $_; $x =~ s/^\s+|\s+$//g; $x =~ s/^.*\sAS\s+//is; $x =~ s/^\w+\.//; { name => uc $x } }
                   split /,(?![^(]*\))/, $list;
        for my $re (sort keys %ANSWER) {
            next unless $sql =~ /$re/;
            return { columns => \@cols, rows => [ map { my $r = $_; [ map { $r->{ lc $_->{name} } } @cols ] } @{ $ANSWER{$re} } ] };
        }
        return { columns => \@cols, rows => [] };
    };
}
sub fresh { @SENT = (); %ANSWER = (); $CASE = 'UPPERCASE'; $CASE_QUERIES = 0; return bless {}, 'Smart::Wire::Client' }
sub data_sql { return grep { $_ !~ /version\(\)|\ASELECT identifier_case\z/ } @SENT }
sub last_sql { my @d = data_sql(); return $d[-1] // '' }

# ---- 1. names ---------------------------------------------------------------------------
{
    my $c = fresh();
    eval { $CAT->can('columns')->($c, 'orders', schema => 'admin') };
    check(last_sql() =~ /WHERE schema = 'ADMIN' AND name = 'ORDERS'/, 'names: a plain lower-case name and schema fold to upper case: ' . last_sql());
    check($CASE_QUERIES == 1, 'names: the identifier_case is read with one query');
    eval { $CAT->can('columns')->($c, 'other', schema => 'admin') };
    check($CASE_QUERIES == 1, 'names: the identifier_case is read once for each connection, not for each call');
    check($c->{catalog_identifier_case} eq 'UPPERCASE', 'names: the value is kept on the connection');
}
{
    my $c = fresh();
    eval { $CAT->can('columns')->($c, '"MixedCase"', schema => '"admin"') };
    check(last_sql() =~ /schema = 'admin' AND name = 'MixedCase'/, 'names: a double-quoted name keeps its case: ' . last_sql());
    check($CASE_QUERIES == 0, 'names: a fully quoted call sends no identifier_case query');
    eval { $CAT->can('columns')->($c, '"O""Brien"', schema => '"S"') };
    check(last_sql() =~ /name = 'O"Brien'/, 'names: "" inside quotes is one quote: ' . last_sql());
    eval { $CAT->can('columns')->($c, q{"O'Brien"}, schema => '"S"') };
    check(last_sql() =~ /name = 'O''Brien'/, 'names: a single quote inside a quoted name is fine (and doubled in the SQL text): ' . last_sql());
    eval { $CAT->can('columns')->($c, 'abc', schema => '"S"') };
    check($CASE_QUERIES == 1, 'names: one plain name is enough to read the identifier_case');
}
for my $bad ('"abc', '"a"b"', '"', '"""') {
    my $c = fresh();
    my $e = fails { $CAT->can('columns')->($c, $bad, schema => '"S"') } qr/is not complete: a quote inside must be doubled/,
        "names: the quoted name $bad is refused";
    check(!data_sql(), "names: $bad sends no catalog query");
}
{   # An empty quoted name and a plain name with a quote are not folded away.
    my $doc = $CAT->can('document')->();
    check($CAT->can('fold_name')->($doc, 'UPPERCASE', 'a"b') eq 'A"B', 'fold_name: a plain name with a quote inside is only folded (the load refuses it before)');
    check($CAT->can('fold_name')->($doc, 'UPPERCASE', '""') eq '', 'fold_name: "" is the empty name (the load refuses it before)');
}
{   # The fold works on each character: no single-character form, no change.
    my $doc = $CAT->can('document')->();
    my $fold = sub { $CAT->can('fold_name')->($doc, @_) };
    check($fold->('UPPERCASE', "icx_stra\x{df}e") eq "ICX_STRA\x{df}E", 'fold: the sharp s stays (NPS stores ICX_STRA<sharp s>E, not ICX_STRASSE)');
    check($fold->('LOWERCASE', "ICX_STRASSE") eq 'icx_strasse', 'fold: LOWERCASE folds to lower case');
    check($fold->('LOWERCASE', "\x{130}A") eq "\x{130}a", 'fold: the dotted capital I stays on LOWERCASE (its lower form has two characters)');
    # A byte string with a Latin-1 letter is folded with Unicode rules too.
    my $latin1 = "caf\xe9";
    check(!utf8::is_utf8($latin1) && $fold->('UPPERCASE', $latin1) eq "CAF\xc9", 'fold: a Latin-1 byte string folds like a character string');
    check($fold->('UPPERCASE', "stra\x{df}e") eq "STRA\x{df}E", 'fold: the sharp s of a byte string stays too');
    fails { $fold->('UPPERCASE', undef) } qr/must be text/, 'fold: undef is not a name';
    fails { $fold->('UPPERCASE', ['x']) } qr/must be text/, 'fold: a reference is not a name';
}
{   # A LOWERCASE server folds to lower case (a scripted server only).
    my $c = fresh();
    $CASE = 'LOWERCASE';
    eval { $CAT->can('columns')->($c, 'ORDERS', schema => 'Admin') };
    check(last_sql() =~ /schema = 'admin' AND name = 'orders'/, 'names: a LOWERCASE server folds to lower case: ' . last_sql());
}
{   # An unknown identifier_case is an error, never a guess.
    my $c = fresh();
    $CASE = 'MIXEDCASE';
    my $e = fails { $CAT->can('columns')->($c, 'orders', schema => 'admin') } qr/no active identifier_folds row for identifier_case 'MIXEDCASE'/,
        'names: an unknown identifier_case is an error';
    check(!data_sql(), 'names: ... and no catalog query goes out');
    check(!defined $c->{catalog_identifier_case}, 'names: ... and the bad value is not kept');
    # A NULL identifier_case is an error too.
    $c = fresh(); $CASE = undef;
    fails { $CAT->can('columns')->($c, 'orders', schema => 'admin') } qr/no active identifier_folds row for identifier_case NULL/, 'names: a NULL identifier_case is an error';
}
{   # A file with no identifier_folds section is an error at the first fold, not a silent no-fold.
    my $c = fresh();
    my $d = JSON::PP->new->utf8->decode(slurp("$FindBin::Bin/../lib/Smart/Wire/catalog-queries.json"));
    delete $d->{identifier_folds};
    my $tmp = "$FindBin::Bin/catalog_names_b1_tmp_$$.json";
    open my $fh, '>:raw', $tmp or die $!; print {$fh} JSON::PP->new->utf8->encode($d); close $fh;
    my $dd = $CAT->can('document')->($tmp);
    unlink $tmp;
    fails { $CAT->can('fold_name')->($dd, 'UPPERCASE', 'x') } qr/no identifier_folds section/, 'names: a file with no identifier_folds section is an error';
}
{   # Rows are data: an inactive row is not used; a new row of a lower rule_order wins.
    my $d = JSON::PP->new->utf8->decode(slurp("$FindBin::Bin/../lib/Smart/Wire/catalog-queries.json"));
    my ($up) = grep { $_->{identifier_case} eq 'UPPERCASE' } @{ $d->{identifier_folds}{rows} };
    my %new = (%$up, rule_order => 5, fold => 'lower');
    push @{ $d->{identifier_folds}{rows} }, \%new;
    check($CAT->can('fold_name')->($d, 'UPPERCASE', 'Abc') eq 'abc', 'rows are data: a new row with a lower rule_order wins');
    $new{is_active} = JSON::PP::false;
    check($CAT->can('fold_name')->($d, 'UPPERCASE', 'Abc') eq 'ABC', 'rows are data: an inactive row is not used');
    $new{is_active} = JSON::PP::true; $new{fold} = 'sideways';
    fails { $CAT->can('fold_name')->($d, 'UPPERCASE', 'Abc') } qr/unknown fold 'sideways'/, 'rows are data: an unknown fold is an error';
}
{   # Patterns follow the same rule; other parameters stay as they are.
    my $c = fresh();
    eval { $CAT->can('tables')->($c, pattern => 'i1\\_%', schema_pattern => 'admin', objtype_pattern => 'table') };
    check(last_sql() =~ /schema LIKE 'ADMIN' AND tablename LIKE 'I1\\_%' AND objtype LIKE 'table'/,
        'patterns: a plain pattern folds, the escape stays, the object type stays: ' . last_sql());
    eval { $CAT->can('tables')->($c, pattern => '"i1\\_%"', schema_pattern => '"admin"') };
    check(last_sql() =~ /schema LIKE 'admin' AND tablename LIKE 'i1\\_%'/, 'patterns: a quoted pattern keeps its case: ' . last_sql());
    my $p = $CAT->can('fold_params')->($c, { schema => 'x', arguments => '(integer)', min_objid => 5, objtype_pattern => 'table', database => undef });
    check($p->{schema} eq 'X' && $p->{arguments} eq '(integer)' && $p->{min_objid} == 5 && $p->{objtype_pattern} eq 'table' && !defined $p->{database},
        'fold_params: only names and patterns fold; arguments, numbers, object types and undef stay');
    fails { $CAT->can('fold_params')->($c, { schema => ['x'] }) } qr/parameter 'schema' must be a name/, 'fold_params: a name that is not text is an error';
}
{   # Every named function folds a plain name and pattern.
    my @calls = (
        [ databases => [ pattern => 'abc' ], qr/database LIKE 'ABC'/ ],
        [ schemas => [ pattern => 'abc', database => 'dbx' ], qr/FROM "DBX"\.\._v_/ ],
        [ tables => [ pattern => 'abc' ], qr/tablename LIKE 'ABC'/ ],
        [ views => [ pattern => 'abc', schema_pattern => 'sx' ], qr/schema LIKE 'SX' AND viewname LIKE 'ABC'/ ],
        [ procedures => [ pattern => 'abc' ], qr/procedure LIKE 'ABC'/ ],
        [ synonyms => [ pattern => 'abc' ], qr/synonym_name LIKE 'ABC'/ ],
        [ sequences => [ pattern => 'abc' ], qr/seqname LIKE 'ABC'/ ],
        [ table_sizes => [ pattern => 'abc' ], qr/tablename LIKE 'ABC'/ ],
        [ sessions => [ user_pattern => 'abc', database_pattern => 'dbx' ], qr/'ABC'.*'DBX'|'DBX'.*'ABC'/ ],
        [ query_history => [ user_pattern => 'abc' ], qr/'ABC'/ ],
        [ users => [ pattern => 'abc' ], qr/'ABC'/ ],
        [ groups => [ pattern => 'abc' ], qr/'ABC'/ ],
        [ group_members => [ group_pattern => 'abc', user_pattern => 'usr' ], qr/'ABC'.*'USR'|'USR'.*'ABC'/ ],
        [ functions => [ pattern => 'abc' ], qr/'ABC'/ ],
        [ aggregates => [ pattern => 'abc' ], qr/'ABC'/ ],
        [ objects => [ pattern => 'abc', objtype_pattern => 'table' ], qr/'ABC'.*'table'|'table'.*'ABC'/ ],
        [ plain_views => [ pattern => 'abc' ], qr/'ABC'/ ],
        [ columns => [ 'abc', schema => 'sx' ], qr/schema = 'SX' AND name = 'ABC'/ ],
        [ external_table => [ 'abc', schema => 'sx' ], qr/schema = 'SX' AND tablename = 'ABC'|'SX'.*'ABC'/ ],
        [ keys => [ 'abc', schema => 'sx' ], qr/'SX'.*'ABC'|'ABC'.*'SX'/ ],
    );
    for my $case (@calls) {
        my ($fn, $args, $re) = @$case;
        my $c = fresh();
        eval { $CAT->can($fn)->($c, @$args) };
        my @sent = data_sql();
        check(@sent && $sent[0] =~ $re, "named function $fn folds: " . ($sent[0] // 'nothing sent'));
        check($CASE_QUERIES == 1, "named function $fn reads the identifier_case once");
    }
}
{   # The generic query() does not fold.
    my $c = fresh();
    eval { $CAT->can('query')->($c, 'columns', relation => 'orders', schema => 'admin') };
    check(last_sql() =~ /schema = 'admin' AND name = 'orders'/, 'query(): the generic call takes names as NPS stores them: ' . last_sql());
    check($CASE_QUERIES == 0, 'query(): sends no identifier_case query');
}

# ---- 3. keys() of a missing table ------------------------------------------------------------
{
    my $c = fresh();
    my $e = fails { $CAT->can('keys')->($c, 'nosuch', schema => 'admin') } qr/found no row: no such object relation='NOSUCH', schema='ADMIN'/,
        'keys: a table that does not exist is an error';
    check(ref $e && $e->not_found && $e->sqlstate eq '42704', 'keys: ... a not-found error (42704), the same as columns');
    my @d = data_sql();
    check(@d == 1 && $d[0] =~ /FROM _v_table WHERE .*schema = 'ADMIN'/s, 'keys: the table query ran first, and the key queries never ran: ' . scalar(@d));
}
{
    my $c = fresh();
    $ANSWER{qr/FROM _v_table WHERE/} = [{ database => 'DB', schema => 'ADMIN', tablename => 'T', objtype => 'TABLE', owner => 'ADMIN', description => undef, objid => 3 }];
    my $k = eval { $CAT->can('keys')->($c, 't', schema => 'admin') };
    check($k && join(',', sort keys %$k) eq 'foreign_keys,primary_key,referencing_keys,unique_keys' && !grep({ @$_ } values %$k),
        'keys: an existing table with no key gives four empty lists: ' . ($@ // ''));
}

# ---- export_ddl and ddl --------------------------------------------------------------------------
{
    my $c = fresh();
    my $e = fails { $CAT->can('export_ddl')->($c, 'admin') } qr/found no schema 'ADMIN'/, 'export_ddl: a plain lower-case schema folds, a schema that is not there is an error';
    check($e->not_found && last_sql() =~ /schema LIKE 'ADMIN'/, 'export_ddl: ... not-found, asked as ADMIN: ' . last_sql());
    $c = fresh();
    $e = fails { $CAT->can('export_ddl')->($c, '"admin"') } qr/found no schema 'admin'/, 'export_ddl: the quoted "admin" keeps its case and finds no schema on an UPPERCASE system';
    check($CASE_QUERIES == 0 && last_sql() =~ /schema LIKE 'admin'/, 'export_ddl: ... and a fully quoted call reads no identifier_case: ' . last_sql());
    $c = fresh();
    $ANSWER{qr/FROM "DBX"\.\._v_schema/} = [{ database => 'DBX', schema => 'ADMIN', owner => 'x', description => undef, objid => 1 }];
    eval { $CAT->can('export_ddl')->($c, 'admin', database => 'dbx', objects => ['table']) };
    check(join("\n", data_sql()) =~ /"DBX"\.\._v_schema/, 'export_ddl: a plain database folds too: ' . last_sql());
    $c = fresh();
    fails { $CAT->can('export_ddl')->($c, '') } qr/needs a schema name/, 'export_ddl: an empty schema is an error before any query';
    check(!data_sql(), 'export_ddl: ... no catalog query was sent');
}
{
    my $c = fresh();
    my $e = fails { $CAT->can('ddl')->($c, 'table', 'orders', schema => 'admin') } qr/no such object.*relation='ORDERS'.*schema='ADMIN'|no such object.*schema='ADMIN'.*relation='ORDERS'/,
        'ddl: a plain table name folds, and a table that is not there is an error';
    check(ref $e && $e->not_found, 'ddl: ... not-found');
    check(join("\n", data_sql()) =~ /schema = 'ADMIN' AND name = 'ORDERS'|'ADMIN'.*'ORDERS'/s, 'ddl: ... the query asked for ORDERS in ADMIN: ' . last_sql());
    $c = fresh();
    eval { $CAT->can('ddl_statements')->($c, 'procedure', 'p', schema => 's', arguments => '(integer)') };
    check(join("\n", @SENT) =~ /'P'/ && join("\n", @SENT) !~ /\(INTEGER\)/ && join("\n", @SENT) =~ /\(integer\)/,
        'ddl: the procedure name folds, the arguments stay as given: ' . last_sql());
}

# ---- 2. the DBI standard methods take names as NPS stores them -----------------------------------
{
    my $c = fresh();
    my $drh = DBI->install_driver('SmartWire');
    my ($dbh, $inner) = DBI::_new_dbh($drh, { Name => 'fake' });
    $inner->STORE(Active => 0);
    $inner->{sw_client} = $c;
    $dbh->{RaiseError} = 0; $dbh->{PrintError} = 0;
    $ANSWER{qr/FROM _v_table WHERE/} = [{ database => 'DB', schema => 'ADMIN', tablename => 'I_Mixed', objtype => 'TABLE', owner => 'ADMIN', description => undef, objid => 3 }];
    my $rows = $dbh->table_info(undef, 'ADMIN', 'I_Mixed', 'TABLE')->fetchall_arrayref;
    check(last_sql() =~ /tablename LIKE 'I_Mixed'/ && $CASE_QUERIES == 0, 'DBI table_info: a name goes as stored, no fold, no identifier_case query: ' . last_sql());
    check(@$rows == 1 && $rows->[0][2] eq 'I_Mixed', 'DBI table_info: finds the mixed-case table');
    $dbh->column_info(undef, 'ADMIN', 'I\\_Mixed', undef);
    check($CASE_QUERIES == 0 && join("\n", data_sql()) =~ /name = 'I_Mixed'|tablename LIKE 'I\\_Mixed'/, 'DBI column_info: names as stored, no fold');
    $dbh->primary_key_info(undef, 'admin', 'x');
    check(last_sql() =~ /schema = 'admin'.*'x'|'admin'.*'x'/s && $CASE_QUERIES == 0, 'DBI primary_key_info: a lower-case name stays lower case: ' . last_sql());
    # The driver method DOES fold.
    @SENT = ();
    eval { $dbh->func('x', schema => 'admin', 'sw_columns') };
    check(last_sql() =~ /schema = 'ADMIN' AND name = 'X'/ && $CASE_QUERIES == 1, 'DBI sw_columns: the driver method folds: ' . last_sql());
    # The switch is local to the standard method.
    check(!$Smart::Wire::Catalog::AS_STORED, 'DBI: the as-stored switch is off after the call');
}

# ---- 4. #944 render hardening -------------------------------------------------------------------------
my $exp = JSON::PP->new->utf8->decode(slurp("$FindBin::Bin/catalog_1020_expected.json"));
sub case_of { my $k = shift; my ($x) = grep { $_->{kind} eq $k && !$_->{error} } @{ $exp->{ddl} }; return $x }
my $JSON = JSON::PP->new->utf8->canonical;
sub render_case {    # render a recorded case after $change->(\%rows, \%doc)
    my ($kind, $change, %o) = @_;
    my $case = case_of($kind);
    my $rows = $JSON->decode($JSON->encode($case->{rows}));
    my $d = $JSON->decode($JSON->encode($doc));
    $change->($rows, $d) if $change;
    return $CAT->can('render')->($d, $kind, $case->{version}, $case->{params}, sub {
        my $r = $rows->{ $_[0] } // [];
        my $q = $CAT->can('_query_row')->($d, $_[0], $case->{version});
        $CAT->can('_not_found')->('no row') if !@$r && $q->{empty_means} eq 'not_found';
        return $r;
    });
}
sub table_with { my $v = shift; return render_case('table', sub { $_[0]{columns}[1]{coldefault} = $v }) }
sub view_with  { my $v = shift; return render_case('view', sub { $_[0]{view}[0]{definition} = $v }) }
sub proc_with  { my $v = shift; return render_case('procedure', sub { $_[0]{procedure_definition}[0]{proceduresource} = $v }) }
my $QD = qr/DDL field '(?:coldefault|definition|proceduresource|returns|format_type|description)'/;

{   # Data stays data: ', \ and ; in a literal, a quoted name or a comment that ends.
    my $quoted = q{'it''s \\ ; x'::"NVARCHAR"};
    check(table_with($quoted)->[0] =~ /\Q DEFAULT $quoted NOT NULL\E|\Q DEFAULT $quoted\E/, 'harden: a literal with quote, backslash and semicolon is data');
    check(table_with('"a;b"(1)')->[0] =~ /\QDEFAULT "a;b"(1)\E/, 'harden: a semicolon in a quoted name is data');
    check(table_with('1 /* ; */ + 2')->[0] =~ /\QDEFAULT 1 \/* ; *\/ + 2\E/, 'harden: a semicolon in a block comment is data');
    check(table_with("1 -- ;\n + 2")->[0] =~ /\QDEFAULT 1 -- ;\E\n \+ 2/, 'harden: a semicolon in a -- comment that ends is data');
    my $text = q{SELECT ID FROM ADMIN.I1020_T WHERE (CUST <> 'a''b\\ ;c');};
    my $v = view_with($text);
    check($v->[0] =~ /\QAS\E\n\Q$text\E\z/, 'harden: a view definition with one final ; is kept');
    check(view_with(substr($text, 0, -1))->[0] =~ /c'\);\z/, 'harden: a definition with no ; gets the terminator');
    my $body = "\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n";
    check(proc_with($body)->[0] =~ /\QBEGIN_PROC$body\EEND_PROC;\z/, 'harden: a procedure body keeps its ; and comments');
}
{   # Block comments NEST (NPS, proven live): the depth is counted.
    check(table_with('1 /* /* */ ; */ + 2')->[0] =~ /\QDEFAULT 1 \/* \/* *\/ ; *\/ + 2\E/,
        'harden: a ; inside a NESTED comment is data (a scanner that ends the comment at the first */ would refuse it)');
    fails { table_with('0 /* a /* b */ ; DROP') } qr/not complete SQL text \(unterminated \/\* comment/, 'harden: a nested comment that does not end is refused';
    fails { table_with('0 /* a /* b */ */ ; DROP TABLE X') } qr/holds a ';' outside a literal/, 'harden: a ; after a nested comment that ends is refused';
}
{   # A ';' outside a literal would start a second statement.
    fails { table_with('0; DROP TABLE X') } qr/$QD holds a ';' outside a literal/, 'harden: a ; in a column default is refused';
    fails { table_with('0;') } qr/holds a ';'/, 'harden: a final ; of a column default is refused (it does not end the statement)';
    fails { view_with('SELECT 1; DROP TABLE X;') } qr/holds a ';'/, 'harden: a second statement in a view definition is refused';
    fails { view_with('SELECT 1;;') } qr/holds a ';'/, 'harden: two final ; are refused';
    # A literal, a quoted name or a comment that does not end would take the rest of the DDL.
    fails { table_with("'abc") } qr/not complete SQL text \(unterminated string literal/, 'harden: an open literal is refused';
    fails { table_with('"abc') } qr/not complete SQL text \(unterminated quoted identifier/, 'harden: an open quoted name is refused';
    fails { table_with('0 /* x') } qr/not complete SQL text \(unterminated \/\* comment/, 'harden: an open block comment is refused';
    fails { table_with('0 -- x') } qr/ends inside a '--' comment/, 'harden: a trailing -- comment is refused (it would take the rest of the line)';
    fails { view_with('SELECT 1 -- x') } qr/ends inside a '--' comment/, 'harden: a view definition that ends in a -- comment is refused';
    fails { view_with("SELECT 'a") } qr/not complete SQL text/, 'harden: a view definition with an open literal is refused';
    fails { table_with("0\0") } qr/holds a NUL character/, 'harden: a NUL is refused';
}
{   # END_PROC closes a procedure body early: refused in any case and place.
    for my $bad ("\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; BEGIN_PROC\n", "\n-- end_proc\n", "\nx := 'End_Proc';\n") {
        (my $show = $bad) =~ s/\n/ /g;
        fails { proc_with($bad) } qr/holds the word END_PROC/, "harden: END_PROC in a body is refused: $show";
    }
    fails { proc_with("\nBEGIN\0END;") } qr/holds a NUL character/, 'harden: a NUL in a body is refused';
}
{   # Only a fragment that ends its statement may end with ';'. Other raw fields are checked too.
    fails { render_case('procedure', sub { $_[0]{procedure_definition}[0]{returns} = 'INTEGER;' }) } qr/holds a ';'/, 'harden: a ; in RETURNS is refused (it does not end the statement)';
    fails { render_case('procedure', sub { $_[0]{procedure_definition}[0]{returns} = 'INTEGER; DROP TABLE X' }) } qr/holds a ';'/, 'harden: a second statement in RETURNS is refused';
    fails { render_case('table', sub { $_[0]{columns}[0]{format_type} = 'INTEGER); DROP TABLE X; --' }) } qr/DDL field 'format_type'/, 'harden: a type text with a ; is refused';
}
{   # A rule that adds text after a definition with a final ';' would make a second statement.
    fails { render_case('view', sub {
        my ($rows, $d) = @_;
        my ($rule) = grep { $_->{object} eq 'view' } @{ $d->{ddl}{objects} };
        $rule->{clauses}{tail} = { template => ' WITH NO DATA' };
        splice @{ $rule->{clause_order} }, 1, 0, 'tail';
    }) } qr/clause 'tail' adds text after the end of a statement/, 'harden: a clause after a final ; of a definition is refused';
    fails { render_case('table', sub {
        my ($rows, $d) = @_;
        my ($rule) = grep { $_->{object} eq 'table' } @{ $d->{ddl}{objects} };
        $rule->{clauses}{close}{template} = "\n)\n{description}";
        $rows->{table}[0]{description} = 'x;';
    }) } qr/holds a ';'/, 'harden: a final ; is allowed only for a fragment that ends its statement';
}

# ---- 5. a NULL in a literal or an identifier ----------------------------------------------------------------
{
    fails { render_case('view', sub {
        my ($rows, $d) = @_;
        my ($rule) = grep { $_->{object} eq 'view' } @{ $d->{ddl}{objects} };
        delete $rule->{clauses}{comment}{if_set};
        $rows->{view}[0]{description} = undef;
    }) } qr/\ADDL field 'description' is NULL and cannot be a literal\z/, 'NULL: a NULL in a {f:literal} is an error, not an empty literal';
    fails { render_case('view', sub {
        my ($rows, $d) = @_;
        my ($rule) = grep { $_->{object} eq 'view' } @{ $d->{ddl}{objects} };
        $rule->{clauses}{comment}{template} = 'COMMENT ON VIEW {description:ident} IS 1';
        delete $rule->{clauses}{comment}{if_set};
        $rows->{view}[0]{description} = undef;
    }) } qr/DDL field 'description' is NULL and cannot be an identifier/, 'NULL: a NULL in a {f:ident} is an error';
    # A rule that can meet a NULL leaves the clause out with if_set: no error.
    my $st = render_case('view', sub { $_[0]{view}[0]{description} = undef });
    check(@$st == 1, 'NULL: a clause with if_set leaves the clause out');
    # Empty text is a literal of its own kind: it stays allowed when the rule asks for it.
    my $st2 = render_case('view', sub { my ($r, $d) = @_; my ($rule) = grep { $_->{object} eq 'view' } @{ $d->{ddl}{objects} }; delete $rule->{clauses}{comment}{if_set}; $r->{view}[0]{description} = '' });
    check($st2->[1] =~ /IS ''/, 'NULL: an empty text is still the empty literal');
}

# ---- 4b. the statement scanners of the driver count the depth of /* */ -------------------------------------
{
    my $P = 'Smart::Wire::Client';
    my @p = $P->can('_placeholder_positions')->("select '/* ? */', 1 /* a /* ? */ ? */, ?");
    check(@p == 1 && $p[0] == length("select '/* ? */', 1 /* a /* ? */ ? */, "), "scanner: '?' in a nested comment is not a placeholder: @p");
    check(Smart::Wire::Client::render_params("select /* a /* b */ ? */ ?", 7) eq 'select /* a /* b */ ? */  7', 'scanner: render_params skips a nested comment');
    fails { $P->can('_placeholder_positions')->("select /* a /* b */ ?") } qr/unterminated \/\* comment at offset 7/, 'scanner: an open nested comment croaks';
    fails { $P->can('_placeholder_positions')->("select 'abc ?") } qr/unterminated string literal/, 'scanner: an open literal croaks';
    check(!$P->can('_sets_datestyle')->("/* a /* b */ ; set datestyle to 'ISO' */ select 1"), 'scanner: SET DATESTYLE inside a nested comment is not a statement');
    check($P->can('_sets_datestyle')->("/* a /* b */ c */ set datestyle to 'ISO'"), 'scanner: SET DATESTYLE after a nested comment is refused');
    check(!$P->can('_sets_datestyle')->("/* open /* x */ set datestyle to 'ISO'"), 'scanner: an open comment runs to the end of the text, so the SET in it never runs');
    check($P->can('_sets_datestyle')->("set datestyle to 'ISO"), 'scanner: SET DATESTYLE with an open literal after it is still refused');
    check($P->can('_first_keyword_is')->("/* a /* b */ rollback */ commit", 'COMMIT'), 'scanner: the first keyword after a nested comment');
    check(!$P->can('_first_keyword_is')->("/* a /* b */ rollback */ commit", 'ROLLBACK'), 'scanner: a keyword inside a nested comment is not the first keyword');
    check(!$P->can('_first_keyword_is')->("/* a /* b */ commit", 'COMMIT'), 'scanner: an open nested comment has no first keyword');
    check($P->can('_ends_transaction')->("select 1; /* /* */ ; */ commit"), 'scanner: COMMIT after a nested comment ends a transaction');
    check(!$P->can('_ends_transaction')->("select 1 /* /* */ commit */"), 'scanner: COMMIT inside a nested comment does not');
    my @h = @{ $P->can('_statement_heads')->("select 1 /* /* ; */ ; */ ; delete from t") };
    check("@h" eq 'SELECT DELETE', "scanner: the statement heads count the depth: @h");
}

print $f ? "FAILED: $f check(s)\n" : "all checks passed\n";
exit($f ? 1 : 0);

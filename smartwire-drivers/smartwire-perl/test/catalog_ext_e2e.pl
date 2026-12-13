#!/usr/bin/env perl
# Live proof of the catalog extension (CATALOG-AND-LOAD.md sections 3 to 5):
# the new lists, the DDL of an external table, and export_ddl of a schema.
# It creates ICX_PERL_* objects in the current schema (a sequence, two tables,
# an external table, a view, a synonym and a procedure), calls each new
# function once, exports the schema, drops the objects, runs the export of
# the ICX_PERL_* objects, exports again and compares the two texts. It drops
# everything at the end. The password user may not create a schema.
#   SMARTWIRE_TEST_HOSTS=.. SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=.. \
#   perl catalog_ext_e2e.pl
# Small queries only: NPS 7.2 is fragile.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use Smart::Wire::Catalog;

$| = 1;
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass, $db) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD SMARTWIRE_TEST_DB)};
die "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"
    unless @hosts && defined $db && defined $user && defined $pass;

my ($passed, $failed) = (0, 0);
sub check { my ($ok, $msg) = @_; if ($ok) { $passed++; print "  ok - $msg\n" } else { $failed++; print "  FAILED - $msg\n" } }
my $S;    # the current schema, read after the login
my $CAT = 'Smart::Wire::Catalog';
my @DROPS = ('DROP SYNONYM ICX_PERL_Y', 'DROP VIEW ICX_PERL_V', 'DROP TABLE ICX_PERL_E',
             'DROP TABLE ICX_PERL_T2', 'DROP TABLE ICX_PERL_T1', 'DROP SEQUENCE ICX_PERL_SEQ',
             'DROP PROCEDURE ICX_PERL_PROC(INTEGER)');
# The schema can be shared: another test may drop a table between the list and the
# DDL read. That is a correct "gone" error of export_ddl, so retry a few times.
sub export_retry {
    my ($c, @args) = @_;
    for my $try (1 .. 6) {
        my $r = eval { Smart::Wire::Catalog::export_ddl($c, @args) };
        return $r if $r;
        die $@ unless "$@" =~ /found no row: no such object/ && $try < 6;
        select undef, undef, undef, 2;
    }
}
sub mine { grep { /ICX_PERL_/ } @_ }

for my $i (0 .. $#hosts) {
    printf "host %d:\n", $i + 1;
    my $c = Smart::Wire::Client->connect(host => $hosts[$i], database => $db, user => $user, password => $pass);
    my $ok = eval {
        check(join('.', @{ $CAT->can('server_version')->($c) }) =~ /\A\d+\.\d+/, 'server_version');
        $S = $c->query('SELECT current_schema')->{rows}[0][0];
        eval { $c->query($_) } for @DROPS;
        $c->query("CREATE SEQUENCE ICX_PERL_SEQ AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000");
        $c->query("CREATE TABLE ICX_PERL_T1 (ID INTEGER NOT NULL, NAME VARCHAR(20) DEFAULT 'x', CONSTRAINT ICX_PERL_T1_PK PRIMARY KEY (ID)) DISTRIBUTE ON (ID)");
        $c->query("CREATE TABLE ICX_PERL_T2 (ID INTEGER, T1 INTEGER) DISTRIBUTE ON RANDOM");
        $c->query("INSERT INTO ICX_PERL_T1 VALUES (1, 'a')");
        $c->query("CREATE EXTERNAL TABLE ICX_PERL_E (ID INTEGER, NAME VARCHAR(20)) USING (DATAOBJECT ('/tmp/icx_perl.csv') DELIMITER ',' REMOTESOURCE 'ODBC')");
        $c->query("CREATE VIEW ICX_PERL_V AS SELECT ID, NAME FROM ICX_PERL_T1");
        $c->query("CREATE SYNONYM ICX_PERL_Y FOR ICX_PERL_T1");
        my $has_proc = eval { $c->query("CREATE OR REPLACE PROCEDURE ICX_PERL_PROC(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS\nBEGIN_PROC\nBEGIN\n  RETURN \$1 + 1;\nEND;\nEND_PROC"); 1 };
        print "  NOTE - CREATE PROCEDURE refused: $@" unless $has_proc;
        my @s = (schema_pattern => $CAT->can('escape_like')->($S));

        my $sz = $CAT->can('table_sizes')->($c, pattern => 'ICX\\_PERL\\_%', @s);
        check(scalar(grep { $_->{tablename} eq 'ICX_PERL_T1' } @$sz) == 1 && exists $sz->[0]{allocated_bytes}, 'table_sizes: ' . scalar(@$sz) . ' rows, our table is there');
        check(ref $CAT->can('sessions')->($c) eq 'ARRAY', 'sessions: ' . scalar(@{ $CAT->can('sessions')->($c) }) . ' rows');
        check(ref $CAT->can('running_queries')->($c) eq 'ARRAY', 'running_queries: ' . scalar(@{ $CAT->can('running_queries')->($c) }) . ' rows');
        my $qh = $CAT->can('query_history')->($c);
        check(ref $qh eq 'ARRAY', 'query_history: ' . scalar(@$qh) . ' rows');
        my $users = $CAT->can('users')->($c, pattern => $user);
        check(scalar(@$users) >= 1 && $users->[0]{username} =~ /\A\Q$user\E\z/i, 'users: the own user');
        check(ref $CAT->can('groups')->($c) eq 'ARRAY', 'groups: ' . scalar(@{ $CAT->can('groups')->($c) }) . ' rows');
        check(ref $CAT->can('group_members')->($c) eq 'ARRAY', 'group_members: ' . scalar(@{ $CAT->can('group_members')->($c) }) . ' rows');
        check(ref $CAT->can('functions')->($c) eq 'ARRAY', 'functions: a list');
        check(ref $CAT->can('aggregates')->($c) eq 'ARRAY', 'aggregates: a list');
        my $obj = $CAT->can('objects')->($c, pattern => 'ICX\\_PERL\\_%', @s);
        my %types = map { $_->{objname} => $_->{objtype} } @$obj;
        check($types{ICX_PERL_T1} eq 'TABLE' && $types{ICX_PERL_E} eq 'EXTERNAL TABLE' && $types{ICX_PERL_V} eq 'VIEW', 'objects: ' . scalar(@$obj) . ' objects, with their types');
        my $pv = $CAT->can('plain_views')->($c, pattern => 'ICX\\_PERL\\_%', @s);
        check(join(',', map { $_->{viewname} } @$pv) eq 'ICX_PERL_V', 'plain_views: only the plain view');
        my $et = $CAT->can('external_table')->($c, 'ICX_PERL_E', schema => $S);
        check(@$et == 1 && $et->[0]{dataobject} eq '/tmp/icx_perl.csv' && $et->[0]{delim} eq ',', 'external_table: the DATAOBJECT and DELIMITER');
        my $nf = eval { $CAT->can('external_table')->($c, 'ICX_PERL_NONE', schema => $S); 1 } ? undef : $@;
        check(ref $nf && $nf->not_found, 'external_table: no such table is not_found');

        my $ddl = $CAT->can('ddl')->($c, 'external_table', 'ICX_PERL_E', schema => $S);
        print "  --- DDL of ICX_PERL_E ---\n", (map { "  | $_\n" } split /\n/, $ddl), "  ---\n";
        check($ddl =~ /\ACREATE EXTERNAL TABLE "\Q$S\E"\."ICX_PERL_E"/ && $ddl =~ /DATAOBJECT \('\/tmp\/icx_perl\.csv'\)/ && $ddl =~ /DELIMITER ','/,
            'ddl external_table: CREATE EXTERNAL TABLE with the path and the delimiter');

        # The export of the schema. Other objects of the schema are in it too.
        my @other = (objects => [qw(sequence external_table view procedure synonym)]);
        my $first = export_retry($c, $S, @other);
        my @mine = mine(@$first);
        print "  --- export_ddl (five kinds): ", scalar(@$first), " statements, ", scalar(@mine), " are ICX_PERL_ ---\n";
        my @kinds = map { /\ACREATE (?:OR REPLACE )?(\w+(?: TABLE)?) / ? $1 : () } @mine;
        check("@kinds" =~ /\ASEQUENCE EXTERNAL TABLE VIEW (PROCEDURE )?SYNONYM\z/ , "export_ddl: the order is the order of the file (@kinds)");
        my $tabs = export_retry($c, $S, objects => ['TABLE']);
        my @t = mine(grep { /\ACREATE TABLE/ } @$tabs);
        check(@t == 2 && $t[0] =~ /ICX_PERL_T1/ && $t[1] =~ /ICX_PERL_T2/, 'export_ddl: tables in creation order (' . scalar(@$tabs) . ' tables in the schema)');
        my $only = $CAT->can('export_ddl')->($c, $S, objects => ['External_Table']);
        check(scalar(grep { /\ACREATE EXTERNAL TABLE/ } @$only) >= 1 && !grep({ /VIEW|\ACREATE TABLE/ } @$only), 'export_ddl: the filter folds the case and keeps one kind');
        # CATALOG-AND-LOAD.md 5.1: a plain lower-case name folds (admin finds ADMIN); a quoted name keeps its case.
        my $same = eval { $CAT->can('export_ddl')->($c, lc $S, objects => ['External_Table']) };
        check($same && "@$same" eq "@$only", 'export_ddl: a plain lower-case schema name folds and exports the same statements');
        my $e = eval { $CAT->can('export_ddl')->($c, '"' . lc($S) . '"'); 1 } ? undef : $@;
        check(ref $e && $e->not_found, 'export_ddl: a quoted schema name in the wrong case is not_found');
        $e = eval { $CAT->can('export_ddl')->($c, $S, objects => []); 1 } ? undef : "$@";
        check(defined $e && $e =~ /objects is empty/, 'export_ddl: an empty filter is an error');
        my $full = eval { export_retry($c, $S) };
        check($full ? 1 : 0, 'export_ddl: all six kinds of the schema: ' . ($full ? scalar(@$full) . ' statements' : "an error: $@"));

        # Round trip: drop, run the export of the ICX_PERL_ objects, export again.
        my @mine_all = mine($full ? @$full : (@$first, @$tabs));
        for my $d (@DROPS) { eval { $c->query($d) } }
        $c->query($_) for @mine_all;
        my $second = export_retry($c, $S);
        check(join("\n", @mine_all) eq join("\n", mine(@$second)), 'export_ddl: running the export and exporting again gives the same text for the ICX_PERL_ objects');
        1;
    };
    my $err = $@;
    check($ok, "no unexpected error ($err)") unless $ok;
    eval { $c->query($_) } for @DROPS;
    my $left = eval { scalar @{ $CAT->can('objects')->($c, pattern => 'ICX\\_PERL\\_%') } };
    check(defined $left && $left == 0, 'cleanup: no ICX_PERL_ object is left');
    $c->close if $c->can('close');
}
print "\n$passed passed, $failed failed\n";
exit($failed ? 1 : 0);

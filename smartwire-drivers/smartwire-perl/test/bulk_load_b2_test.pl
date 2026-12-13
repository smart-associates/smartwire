#!/usr/bin/env perl
# Batch B2: the bulk load (CATALOG-AND-LOAD.md section 7), offline. A forked
# loopback fake appliance plays NPS: the catalog 'columns' query, CURRENT_SCHEMA,
# BEGIN/COMMIT/ROLLBACK/CREATE/DROP, and the INSERT from an external table
# with the client-file exchange, MAXERRORS, the parser abort and the .nzlog.
# The cases port bulk_load_test.py and load_review_1110_test.py of the Python
# reference, plus the review rules of Rust #1118, JDBC #1117 and Go #1113.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Cwd ();
use DBI;
use File::Temp qw(tempdir);
use JSON::PP;
use Math::BigFloat;
use Math::BigInt;
use Smart::Wire::Client;
use Smart::Wire::Load;
require "$FindBin::Bin/fake_nps_b2.pl";
FakeNPS::watchdog(300);

$| = 1;
my $failed = 0;
sub check($$) { my ($ok, $msg) = @_; print(($ok ? 'ok' : 'FAILED') . " - $msg\n"); $failed++ unless $ok }
my $J = JSON::PP->new->canonical;
my $L = 'Smart::Wire::Load';
my $SEED = { catalog_nps_version => [11, 2, 1, 10], catalog_identifier_case => 'UPPERCASE' };

# Run $code->($client) against a fake load server; returns (\@report, $error, $result, \@warnings).
sub run {
    my ($opts, $code, %x) = @_;
    my $f = FakeNPS::start(FakeNPS::load_handler(%$opts), client => { %$SEED, %{ $x{client} // {} } });
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, $_[0] };
    my $res = eval { $code->($f->{client}) };
    my $err = $@;
    my @rep = $f->finish;
    return (\@rep, $err, $res, \@warn);
}
# Replace driver subs for the time of $body, then put the originals back.
# A 'local *glob' that is open while the fake server forks crashes the
# Windows fork emulation ("Free to wrong pool"), so this assigns and restores.
sub override {
    my ($subs, $body) = @_;
    no strict 'refs';
    no warnings 'redefine';
    my %orig = map { ($_ => \&{$_}) } keys %$subs;
    *{$_} = $subs->{$_} for keys %$subs;
    my @r = eval { $body->() };
    my $e = $@;
    *{$_} = $orig{$_} for keys %orig;
    die $e if $e;
    return @r;
}
sub sqls { my ($rep) = @_; return [ map { /^sql (.*)/s ? $1 : () } @$rep ] }
sub sql_like { my ($rep, $re) = @_; return scalar grep { $_ =~ $re } @{ sqls($rep) } }
sub rows_of { my ($rep) = @_; my ($r) = map { /^rows (.*)/ ? $J->decode($1) : () } @$rep; return $r }
# The work directories that the loads of this test made. A count of every
# smartwire-load-* in the temp directory was wrong when another driver's
# tests ran at the same time. The wrapper is set before any fork.
my @work_made;
{
    no warnings 'redefine';
    my $orig = \&Smart::Wire::Load::_work_dir;
    *Smart::Wire::Load::_work_dir = sub { my $d = $orig->(@_); push @work_made, $d; return $d };
}
sub tmp_left { return scalar grep { -e $_ } @work_made }
my $tmp_before = 0;

# ---- 1. a new table from every kind ----------------------------------------------------
{
    my @rows = (
        [1, 1.5, Math::BigFloat->new('12.50'), JSON::PP::true, { type => 'date', value => '2024-01-02' },
         { type => 'timestamp', value => '2024-01-02 03:04:05.123456' }, { type => 'time', value => '23:59:59' },
         "caf\x{e9} \x{20ac}", { type => 'bytes', value => "\x01|\\\n\xff" }, Math::BigInt->new('123456789012345678901234')],
        [-2, -0.25, Math::BigFloat->new('-3.125'), JSON::PP::false, undef, undef, undef, '', undef, 5],
        [undef, 1e-07, undef, undef, { type => 'date', value => '1999-12-31' }, undef, undef, "a\r\nb\\N|", undef, undef],
    );
    my ($rep, $err, $res) = run({}, sub {
        $L->can('load_rows')->($_[0], 'icx_every', \@rows,
            columns => [qw(i f d b dt ts tm t by big)]);
    });
    check($res && !$err, 'every kind: the load works (' . ($err || 'ok') . ')');
    my ($create) = grep { /^CREATE TABLE/ } @{ sqls($rep) };
    check(($create // '') eq 'CREATE TABLE "ADMIN"."ICX_EVERY" ("I" BIGINT, "F" DOUBLE PRECISION, "D" NUMERIC(5,3), '
        . '"B" BOOLEAN, "DT" DATE, "TS" TIMESTAMP, "TM" TIME, "T" NVARCHAR(7), "BY" VARBINARY(5), "BIG" NUMERIC(24,0)) DISTRIBUTE ON RANDOM',
        "every kind: the CREATE TABLE types come from type_rules (got " . ($create // 'none') . ')');
    my @s = @{ sqls($rep) };
    check("@s[-4 .. -1]" =~ /\ABEGIN CREATE TABLE .* INSERT INTO .* COMMIT\z/s, 'every kind: BEGIN, CREATE, INSERT, COMMIT in one transaction');
    my ($ins) = grep { /^INSERT/ } @s;
    check($ins =~ /MAXERRORS 1 / && $ins =~ /REMOTESOURCE 'odbc'/ && $ins =~ /BOOLSTYLE '1_0'/, 'every kind: MAXERRORS is max_errors + 1, the USING options of the file');
    my $got = rows_of($rep);
    my $want = [
        ['1', '1.5', '12.5', '1', '2024-01-02', '2024-01-02 03:04:05.123456', '23:59:59', "caf\xc3\xa9 \xe2\x82\xac", "\x01|\\\n\xff", '123456789012345678901234'],
        ['-2', '-0.25', '-3.125', '0', undef, undef, undef, '', undef, '5'],
        [undef, '1e-07', undef, undef, '1999-12-31', undef, undef, "a\r\nb\\N|", undef, undef],
    ];
    check($J->encode($got // []) eq $J->encode($want), 'every kind: the file holds the escaped values, NULL as \N (got ' . $J->encode($got // []) . ')');
    # Windows has no POSIX modes (stat gives 666 and 777); there the ACL of
    # the user profile protects the temporary directory.
    check($^O eq 'MSWin32' || (grep { $_ eq 'perm f=600 d=700' } @$rep) == 1, 'every kind: the file is 0600 in a 0700 directory (' . join(',', grep { /^perm/ } @$rep) . ')');
    check($res && $res->inserted == 3 && $res->sent == 3 && $res->rejected == 0 && $res->created, 'every kind: inserted 3 from the tag, created');
    check($res && $res->table eq '"ADMIN"."ICX_EVERY"', 'every kind: the table is "ADMIN"."ICX_EVERY"');
}
check(tmp_left() == $tmp_before, 'no temporary directory is left');

# ---- 2. an existing table: VARCHAR in LATIN9, NVARCHAR in UTF-8, the table types win ------
{
    my $tables = { 'ADMIN.ICX_EXIST' => [['ID', 'INTEGER'], ['V', 'CHARACTER VARYING(20)'], ['N', 'NATIONAL CHARACTER VARYING(20)'], ['R', 'NUMERIC(10,7)']] };
    my ($rep, $err, $res) = run({ tables => $tables }, sub {
        $L->can('load_rows')->($_[0], 'ICX_EXIST', [[1, "\x{20ac}\x{160}", "\x{20ac}\x{160}", 1e-07]], columns => [['id', 'TEXT'], 'v', 'n', 'r']);
    });
    check($res && !$err && !sql_like($rep, qr/^CREATE/), 'existing: no CREATE (' . ($err || 'ok') . ')');
    my $got = rows_of($rep);
    check($got && $got->[0][1] eq "\xa4\xa6" && $got->[0][2] eq "\xe2\x82\xac\xc5\xa0", 'existing: VARCHAR gets LATIN9 bytes, NVARCHAR UTF-8 bytes');
    check($got && $got->[0][3] eq '0.0000001', 'existing: a float into NUMERIC is positional (got ' . ($got ? $got->[0][3] : '') . ')');
}

# ---- 3. a value that LATIN9 cannot hold: the row and the column, no value, nothing sent ----
{
    my $tables = { 'ADMIN.ICX_L9' => [['V', 'CHARACTER VARYING(20)']] };
    my ($rep, $err) = run({ tables => $tables }, sub {
        $L->can('load_rows')->($_[0], 'ICX_L9', [['ok'], ["secret \x{4e2d}"]]);
    });
    check($err && "$err" =~ /row 2, column V: LATIN9 cannot hold the character U\+4E2D at character 8 of the value/, "latin9: the error names row 2 and column V ($err)");
    check("$err" !~ /secret|\x{4e2d}/, 'latin9: the error holds no field value');
    check(!sql_like($rep, qr/^(?:INSERT|BEGIN)/), 'latin9: no BEGIN and no INSERT was sent');
}

# ---- 4. max_errors 0: one bad row fails the load; the table does not stay --------------
{
    my ($rep, $err, $res, $warn) = run({}, sub {
        $L->can('load_rows')->($_[0], 'ICX_BAD', [['1'], ['BAD'], ['3']], columns => [['v', 'BIGINT']]);
    });
    check(ref $err && $err->isa('Smart::Wire::Load::BadRowsError'), 'max_errors 0: a BadRowsError (' . ref($err) . ": $err)");
    check(ref $err && @{ $err->bad_rows } == 1 && $err->bad_rows->[0]{row} == 2 && $err->bad_rows->[0]{column} eq 'V'
          && $err->bad_rows->[0]{reason} =~ /BAD/, 'max_errors 0: bad_rows names row 2, column V and keeps the server reason');
    check("$err" =~ /row 2 \(column V, BIGINT\)/ && "$err" !~ /"BAD"/ && "$err" =~ /the load is rolled back/, 'max_errors 0: the text names row, column and type, no value');
    my @s = @{ sqls($rep) };
    check($s[-1] eq 'ROLLBACK' && !grep({ $_ eq 'COMMIT' } @s), 'max_errors 0: ROLLBACK, no COMMIT (the CREATE goes with it)');
}

# ---- 5. max_errors 1: the bad row is counted; the WARNING holds no value -------------------
{
    my ($rep, $err, $res, $warn) = run({}, sub {
        $L->can('load_rows')->($_[0], 'ICX_BAD1', [['1'], ['BAD'], ['3']], columns => [['v', 'BIGINT']], max_errors => 1);
    });
    check($res && $res->inserted == 2 && $res->rejected == 1 && @{ $res->bad_rows } == 1, 'max_errors 1: inserted 2, rejected 1 (' . ($err || 'ok') . ')');
    my ($ins) = grep { /^INSERT/ } @{ sqls($rep) };
    check($ins =~ /MAXERRORS 2 /, 'max_errors 1: MAXERRORS 2');
    my $w = join '', @$warn;
    check($w =~ /1 rows rejected \(max_errors 1\): row 2 \(column V, BIGINT\)/ && $w !~ /"BAD"|expected an integer/, "max_errors 1: the WARNING names row and column, no value or reason ($w)");
}

# ---- 6. a server that ignores MAXERRORS is caught; inserted > sent; a strange tag ---------
{
    my (undef, $err) = run({ inserted => 1 }, sub { $L->can('load_rows')->($_[0], 'ICX_X', [[1], [2]], columns => [['v', 'BIGINT']]) });
    check($err && "$err" =~ /inserted 1 of 2 rows, and max_errors is 0/, "ignored MAXERRORS: caught ($err)");
    (undef, $err) = run({ inserted => 5 }, sub { $L->can('load_rows')->($_[0], 'ICX_X', [[1], [2]], columns => [['v', 'BIGINT']]) });
    check($err && "$err" =~ /inserted 5 rows, but 2 were sent/, "inserted > sent: an error ($err)");
    (undef, $err) = run({ tag => 'SELECT 2' }, sub { $L->can('load_rows')->($_[0], 'ICX_X', [[1], [2]], columns => [['v', 'BIGINT']]) });
    check($err && "$err" =~ /command tag 'SELECT 2'/, "a tag that is not INSERT: an error ($err)");
    (undef, $err) = run({ no_read => 1, inserted => 2 }, sub { $L->can('load_rows')->($_[0], 'ICX_X', [[1], [2]], columns => [['v', 'BIGINT']]) });
    check($err && "$err" =~ /did not read the client file/, "a count with no file read: an error ($err)");
}

# ---- 7. the caller's transaction: never COMMIT; a created table is dropped ----------------
{
    my ($rep, $err, $res) = run({}, sub {
        my $c = shift;
        $c->query('BEGIN');
        my $r = $L->can('load_rows')->($c, 'ICX_TX', [[1]], columns => [['v', 'BIGINT']]);
        return $r;
    });
    check($res && !grep({ $_ eq 'COMMIT' || $_ eq 'ROLLBACK' } @{ sqls($rep) }), 'caller tx: no COMMIT and no ROLLBACK (' . ($err || 'ok') . ')');
    my $w2;
    ($rep, $err, undef, $w2) = run({ no_read => 1, inserted => 1 }, sub {
        my $c = shift;
        $c->query('BEGIN');
        $L->can('load_rows')->($c, 'ICX_TX2', [[1]], columns => [['v', 'BIGINT']]);
    });
    check($err && "$err" =~ /call rollback\(\)/, "caller tx: the text names rollback() ($err)");
    # The driver refused the result, so the transaction is failed (9a2): no DROP
    # can run in it, and a WARNING says that rollback() removes the table.
    check(!sql_like($rep, qr/^DROP/) && !sql_like($rep, qr/^(?:COMMIT|ROLLBACK)/) && "@$w2" =~ /rollback\(\) removes the table/,
          'caller tx: after a refused result no DROP in the failed transaction, a WARNING, no COMMIT');
    # The server failed the INSERT: the transaction is aborted, no DROP, a WARNING.
    my $warn;
    ($rep, $err, undef, $warn) = run({ insert_error => 'disk full' }, sub {
        my $c = shift;
        $c->query('BEGIN');
        $L->can('load_rows')->($c, 'ICX_TX3', [[1]], columns => [['v', 'BIGINT']]);
    });
    check(!sql_like($rep, qr/^DROP/) && "@$warn" =~ /transaction is aborted; rollback\(\) removes the table/, 'caller tx: after a server error no DROP, a WARNING');
}

# ---- 8. DBI: AutoCommit off sends BEGIN and never COMMIT; sw_load_rows and sw_load_csv -------
{
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>', "$dir/a.csv" or die; print {$fh} "id,name\n1,x\n"; close $fh;
    my ($rep, $err, $res) = run({}, sub {
        my $c = shift;
        no warnings 'redefine';
        local *Smart::Wire::Client::connect = sub { $c };
        my $dbh = DBI->connect('dbi:SmartWire:host=x;database=D', 'u', 'p', { RaiseError => 0, PrintError => 0, AutoCommit => 0 });
        my $r = $dbh->func('icx_dbi', [[1]], columns => [['v', 'BIGINT']], 'sw_load_rows');
        my $r2 = $dbh->func('icx_dbi2', "$dir/a.csv", 'sw_load_csv');
        my $r3 = $dbh->func('a"b', [[1]], 'sw_load_rows');
        return [$r, $r2, $r3, $dbh->errstr];
    });
    my @s = @{ sqls($rep) };
    check($res && $res->[0] && $res->[0]->inserted == 1 && $res->[1] && $res->[1]->inserted == 1, 'DBI: sw_load_rows and sw_load_csv work (' . ($err || 'ok') . ')');
    check($s[0] eq 'BEGIN' || grep({ $_ eq 'BEGIN' } @s) == 1, 'DBI AutoCommit off: one BEGIN');
    check(!grep({ $_ eq 'COMMIT' } @s), 'DBI AutoCommit off: no COMMIT');
    check($res && !defined $res->[2] && ($res->[3] // '') =~ /plain name must not hold a double quote/, 'DBI: an error sets errstr');
}

# ---- 9. the file guard: another file, an unload, a log outside the work directory --------
{
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>', "$dir/secret.txt" or die; print {$fh} "secret\n"; close $fh;
    my ($rep, $err) = run({ ask_for => "$dir/secret.txt" }, sub { $L->can('load_rows')->($_[0], 'ICX_G', [[1]], columns => [['v', 'BIGINT']]) });
    check($err && "$err" =~ /server asked for another file/, "guard: another file is refused ($err)");
    check((grep { $_ eq 'load error frame' } @$rep) && !grep({ /^rows/ } @$rep), 'guard: the ERROR frame, no byte of the other file');
    check((sqls($rep))->[-1] eq 'ROLLBACK', 'guard: the load rolls back');
    my $target = "$dir/unloaded.txt";
    my $unload = sub {
        my ($io) = @_;
        $io->send(FakeNPS::unload_request($target));
        $io->read(4);    # the ack of the client
        $io->send(FakeNPS::unload_data("stolen\n") . FakeNPS::tag('INSERT 0 1'));
        return 1;
    };
    ($rep, $err) = run({ on_insert => $unload },
        sub { $L->can('load_rows')->($_[0], 'ICX_G', [[1]], columns => [['v', 'BIGINT']]) });
    check($err && "$err" =~ /unload refused/ && !-e $target, "guard: an unload is refused and writes no file ($err)");
    check((sqls($rep))->[-1] eq 'ROLLBACK', 'guard: the unload load rolls back');
    ($rep, $err) = run({ log_dir => $dir }, sub { $L->can('load_rows')->($_[0], 'ICX_G', [['BAD']], columns => [['v', 'BIGINT']], max_errors => 1) });
    check($err && "$err" =~ /log file outside the work directory/ && !glob("$dir/load*"), "guard: a log outside the work directory is refused, nothing written ($err)");
}

# ---- 9a. a guard refusal in the caller's transaction fails the transaction --------------
for my $case (['unload', sub {
                   my ($io) = @_;
                   $io->send(FakeNPS::unload_request('/tmp/icx-perl-b2-never'));
                   $io->read(4);
                   $io->send(FakeNPS::unload_data("x\n") . FakeNPS::tag('INSERT 0 1'));
                   return 1;
               }, {}],
              ['log outside', undef, { log_dir => '/tmp' }]) {
    my ($what, $on_insert, $extra) = @$case;
    my ($rep, $err, $res) = run({ %$extra, ($on_insert ? (on_insert => $on_insert) : ()) }, sub {
        my $c = shift;
        $c->query('BEGIN');
        my $ok = eval { $L->can('load_rows')->($c, 'ICX_GT', [['BAD']], columns => [['v', 'BIGINT']], max_errors => 1); 1 };
        my $e = $@;
        my $st = $c->transaction_status;
        my $commit = eval { $c->query('COMMIT'); 1 } ? 'committed' : "$@";
        return [$ok, "$e", $st, $commit];
    });
    my @s = @{ sqls($rep) };
    check($res && !$res->[0] && $res->[1] =~ /refuse/ && $res->[1] =~ /call rollback\(\)/,
          "caller tx, $what: the load fails, and the text says to call rollback() (" . ($res ? $res->[1] : $err) . ')');
    check($res && $res->[2] eq 'failed', "caller tx, $what: the transaction is failed (" . ($res ? $res->[2] : '') . ')');
    check($res && $res->[3] ne 'committed' && !grep({ $_ eq 'COMMIT' } @s),
          "caller tx, $what: a COMMIT does not commit the rows (sql: @s[-2 .. -1])");
}

# ---- 9a2. FAILED LOAD IN CALLER TX: a refusal after the server's INSERT fails the transaction ----
# The INSERT ran, then the driver refuses the result (MAXERRORS ignored, count
# above rows sent, a strange tag, a file that was never read). The rows sit in
# the caller's transaction: COMMIT must throw, ROLLBACK must work.
for my $case (['ignored MAXERRORS', { inserted => 1 }, [[1], [2]]],
              ['inserted above sent', { inserted => 5 }, [[1], [2]]],
              ['strange tag', { tag => 'SELECT 2' }, [[1], [2]]],
              ['file never read', { no_read => 1, inserted => 2 }, [[1], [2]]]) {
    my ($what, $o, $rows) = @$case;
    my ($rep, $err, $res) = run({ %$o, tables => { 'ADMIN.ICX_E' => [['V', 'BIGINT']] } }, sub {
        my $c = shift;
        $c->query('BEGIN');
        my $ok = eval { $L->can('load_rows')->($c, 'ICX_E', $rows, columns => ['v']); 1 };
        my $e = $@;
        my $st = $c->transaction_status;
        my $commit = eval { $c->query('COMMIT'); 1 } ? 'committed' : "$@";
        my $rb = eval { $c->query('ROLLBACK'); 1 } ? 'rolled back' : "$@";
        return [$ok, "$e", $st, $commit, $rb, $c->transaction_status];
    });
    my @s = @{ sqls($rep) };
    check($res && !$res->[0] && $res->[2] eq 'failed', "caller tx, $what: the load fails and the transaction is failed (" . ($res ? "$res->[1] / $res->[2]" : $err) . ')');
    check($res && $res->[3] ne 'committed' && !grep({ $_ eq 'COMMIT' } @s), "caller tx, $what: COMMIT throws and never reaches the server");
    check($res && $res->[4] eq 'rolled back' && $res->[5] eq 'idle', "caller tx, $what: ROLLBACK works and ends the transaction");
}

# ---- 9b. the guard checks the opened file: a file swapped after the write is refused ----
{
    my $orig = \&Smart::Wire::Client::_load_expect;
    my ($rep, $err) = override({ 'Smart::Wire::Client::_load_expect' => sub { my $r = $orig->(@_); $_[0]{load_expect}{ino}++; $r } },
        sub { run({}, sub { $L->can('load_rows')->($_[0], 'ICX_SW', [[1]], columns => [['v', 'BIGINT']]) }) });
    check($err && "$err" =~ /not the file that the load helper wrote/ && !grep({ /^rows/ } @$rep), "guard: a swapped file is refused, no byte sent ($err)");
}

# ---- 10. ERROR CODE: a server error keeps its SQLSTATE when the bad rows do not explain it --
{
    my ($rep, $err) = run({ insert_error => 'Query was cancelled.' }, sub {
        $L->can('load_rows')->($_[0], 'ICX_C', [['1'], ['BAD']], columns => [['v', 'BIGINT']], max_errors => 5);
    });
    check(ref $err && $err->can('sqlstate') && ($err->sqlstate // '') eq '57014' && !$err->isa('Smart::Wire::Load::BadRowsError'),
          'error code: one logged bad row, max_errors 5, a cancel: the caller sees 57014 (' . (ref $err ? $err->sqlstate // 'undef' : 'none') . ')');
    check(ref $err && ref $err->{bad_rows} eq 'ARRAY' && @{ $err->{bad_rows} } == 1, 'error code: the logged bad row goes with the error');
}

# ---- 11. CANCEL CLEANUP and TRANSACTION GUARD: a cancel mid-INSERT -------------------------
{
    # Windows Perl delivers an alarm only after a blocking socket read
    # returns, so a cancel from an alarm handler cannot reach a running
    # statement there. The case runs on Linux and macOS.
    if ($^O eq 'MSWin32') { print "skip - cancel: no alarm during a blocking read on Windows\n"; last }
    my $work_seen;
    my $on_insert = sub {
        my ($io, $sql, $file) = @_;
        $io->wait_cancel(10);
        my ($logdir) = $sql =~ /LOGDIR '([^']*)'/;
        $io->report("work $logdir");
        $io->send(FakeNPS::log_frame($logdir, 'load', 1, "Found bad records\n") . FakeNPS::error('Query was cancelled.'));
        return 1;
    };
    # The cancel alarm takes the place of the test limit for this case: after
    # the cancel, the rest of the case has 30 s, then the limit is set again.
    my $limit_left = alarm 0;
    my ($rep, $err, $res) = run({ on_insert => $on_insert }, sub {
        my $c = shift;
        my $fired = 0;
        local $SIG{ALRM} = sub { if ($fired++) { FakeNPS::on_limit() } $c->cancel; alarm 30 };
        # Windows has no Time::HiRes::alarm; the core alarm takes whole seconds.
        eval { Time::HiRes::alarm(0.5); 1 } or alarm 1;
        my $ok = eval { $L->can('load_rows')->($c, 'ICX_CAN', [[1]], columns => [['v', 'BIGINT']]); 1 };
        my $e = $@;
        alarm 0;
        my $after = eval { $c->query('SELECT 42') };
        return [$ok, $e, $after, $c->{s} ? 1 : 0, $c->transaction_status];
    });
    alarm($limit_left > 1 ? $limit_left : 1);
    my ($work) = map { /^work (.*)/ ? $1 : () } @$rep;
    check($res && !$res->[0] && "$res->[1]" =~ /cancelled/i, 'cancel: the load fails with the cancel (' . ($res ? $res->[1] : $err) . ')');
    check(grep({ $_ eq 'cancel' } @$rep) == 1, 'cancel: one cancel request went out');
    check((sqls($rep))->[-2] eq 'ROLLBACK', 'cancel: the helper sends its ROLLBACK (the guard does not refuse it)');
    check($res && $res->[3] && $res->[4] eq 'idle' && $res->[2], 'cancel: the connection stays open and usable');
    check(defined $work && !-e $work, 'cancel: the work directory is gone after the drain');
}

# ---- 12. LOCAL_DATA_DIR LOGS OFF LINUX: no secure walk, the .nzlog still gives the bad row ---
{
    my $root = tempdir(CLEANUP => 1);
    my ($rep, $err) = override({ 'Smart::Wire::Client::_ext_walk_open' => sub { (0) }, 'Smart::Wire::Client::_ext_fd_real_path' => sub { undef } },
        sub { run({}, sub {
            $L->can('load_rows')->($_[0], 'ICX_LDD', [['1'], ['BAD']], columns => [['v', 'BIGINT']]);
        }, client => { local_data_dir => $root }) });
    check(ref $err && $err->isa('Smart::Wire::Load::BadRowsError') && $err->bad_rows->[0]{row} == 2,
          "local_data_dir with no descriptor walk: the bad-rows error names row 2 ($err)");
    my ($ins) = grep { /^INSERT/ } @{ sqls($rep) };
    my $real = Cwd::realpath($root);
    check($ins && index($ins, "'$real") >= 0, 'local_data_dir: the work directory is inside it');
    check(!glob("$root/*"), 'local_data_dir: nothing is left inside it');
}

# ---- 13. names: the fold, the four refusals before any statement, duplicates -------------
{
    for my $bad ('""', 'a"b', 'abc"', '"abc', '"a"b"', 'sales.orders', '   ') {
        my ($rep, $err) = run({}, sub { $L->can('load_rows')->($_[0], $bad, [[1]], columns => [['v', 'BIGINT']]) });
        check($err && !@{ sqls($rep) }, "names: '$bad' is refused before any statement ($err)");
    }
    my ($rep, $err, $res) = run({}, sub { $L->can('load_rows')->($_[0], '"a.b"', [[1]], columns => [['v', 'BIGINT']]) });
    check($res && $res->table eq '"ADMIN"."a.b"', 'names: a quoted "a.b" is one name');
    ($rep, $err, $res) = run({}, sub { $L->can('load_rows')->($_[0], "icx_stra\x{df}e", [[1]], columns => [[' v ', 'BIGINT']], schema => 'admin') });
    check($res && $res->table eq qq{"ADMIN"."ICX_STRA\x{df}E"} && sql_like($rep, qr/\("V" BIGINT\)/), 'names: a plain lower-case name with the sharp s folds per character; spaces go');
    ($rep, $err) = run({}, sub { $L->can('load_rows')->($_[0], 'ICX_D', [[1, 2]], columns => ['id', 'ID']) });
    check($err && "$err" =~ /same name "ID"/ && !@{ sqls($rep) } || ($err && "$err" =~ /same name/), "names: id and ID are one column, refused ($err)");
    check(!sql_like($rep, qr/^(?:BEGIN|CREATE|INSERT)/), 'names: the duplicate sends no statement');
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>', "$dir/d.csv" or die; print {$fh} "a,A\n1,2\n"; close $fh;
    ($rep, $err) = run({ tables => { 'ADMIN.ICX_D' => [['A', 'INTEGER']] } }, sub { $L->can('load_csv')->($_[0], 'ICX_D', "$dir/d.csv") });
    check($err && "$err" =~ /same name/ && !sql_like($rep, qr/^(?:BEGIN|INSERT)/), "names: the CSV header a,A is refused before the file ($err)");
    ($rep, $err) = run({ relation_type => 'VIEW', tables => { 'ADMIN.ICX_V' => [['A', 'INTEGER']] } }, sub { $L->can('load_rows')->($_[0], 'ICX_V', [[1]]) });
    check($err && "$err" =~ /is a VIEW, not a table/, "names: a view is refused ($err)");
    ($rep, $err) = run({}, sub { $L->can('load_rows')->($_[0], 'ICX_N', [[1]], columns => ['v'], create => 'never') });
    check($err && "$err" =~ /does not exist and create is never/ && !sql_like($rep, qr/^CREATE/), "create never: no CREATE ($err)");
}

# ---- 14. empty loads -----------------------------------------------------------------
{
    my ($rep, $err) = run({}, sub { $L->can('load_rows')->($_[0], 'ICX_E', [], columns => ['v']) });
    check($err && "$err" =~ /no row, so column V has no value/ && !sql_like($rep, qr/^CREATE/), "empty: an untyped column is an error ($err)");
    my $res;
    ($rep, $err, $res) = run({}, sub { $L->can('load_rows')->($_[0], 'ICX_E', [], columns => [['v', 'INTEGER']]) });
    check($res && $res->inserted == 0 && sql_like($rep, qr/^CREATE/) && !sql_like($rep, qr/^INSERT/), 'empty: with a type the table is created and no INSERT runs');
}

# ---- 15. argument and shape errors (no statement) ------------------------------------
{
    my @cases = (
        [sub { $L->can('load_rows')->($_[0], 'T', [[1]], create => 'always') }, qr/create must be/],
        [sub { $L->can('load_rows')->($_[0], 'T', [[1]], max_errors => -1) }, qr/max_errors must be/],
        [sub { $L->can('load_rows')->($_[0], 'T', [[1]], colums => ['a']) }, qr/unknown option colums/],
        [sub { $L->can('load_rows')->($_[0], 'T', 'x') }, qr/rows must be an array/],
        [sub { $L->can('load_rows')->($_[0], 'T', [[1]], columns => ['a', 'a']) }, qr/given twice/],
        [sub { $L->can('load_rows')->($_[0], 'T', [[1]], columns => [['a', 'INT; DROP']]) }, qr/not a column type/],
        [sub { $L->can('load_rows')->($_[0], 'T', [[1, 2]], columns => ['a']) }, qr/row 1 has 2 values/],
        [sub { $L->can('load_rows')->($_[0], 'T', [{ a => 1 }, { a => 1, b => 2 }]) }, qr/row 2 has the keys/],
        [sub { $L->can('load_rows')->($_[0], 'T', [[[1]]], columns => ['a']) }, qr/row 1, column A: a ARRAY reference cannot load/],
        [sub { $L->can('load_rows')->($_[0], 'T', [[1], ['x']], columns => ['a']) }, qr/column A holds integer and text values/],
        [sub { $L->can('load_csv')->($_[0], 'T', '/nonexistent/x.csv', delimiter => ',,') }, qr/delimiter must be one character/],
    );
    for my $case (@cases) {
        my ($rep, $err) = run({}, $case->[0]);
        check($err && "$err" =~ $case->[1] && !sql_like($rep, qr/^(?:BEGIN|CREATE|INSERT)/), "arguments: $case->[1] ($err)");
    }
}

# ---- 16. values: refusals on the client --------------------------------------------------
{
    my $tables = { 'ADMIN.ICX_R' => [['R', 'REAL'], ['N', 'NUMERIC(10,2)'], ['B', 'BINARY VARYING(10)'], ['V', 'CHARACTER VARYING(10)']] };
    my @cases = (
        [[9**9**9, undef, undef, undef], qr/row 1, column R: the value cannot load into REAL: NPS stores 0.0/],
        [[undef, 9**9**9, undef, undef], qr/column N: NaN or infinity cannot load into a NUMERIC column/],
        [[undef, undef, 'text', undef], qr/column B: the column type BINARY VARYING\(10\) takes bytes, not text/],
        [[undef, undef, { type => 'bytes', value => "a\0b" }, undef], qr/column B: the byte 0x00 cannot load/],
        [[undef, undef, undef, "a\0b"], qr/column V: the character U\+0000 cannot load/],
        [[undef, undef, undef, { type => 'date', value => '2024-02-30' }], qr/column V: the value is not a date/],
    );
    for my $case (@cases) {
        my ($rep, $err) = run({ tables => $tables }, sub { $L->can('load_rows')->($_[0], 'ICX_R', [$case->[0]]) });
        check($err && "$err" =~ $case->[1] && !sql_like($rep, qr/^INSERT/), "values: $case->[1] ($err)");
    }
}

# ---- 17. CSV: every row decides the type, the line of a bad row, the CSV rules ------------
{
    my $dir = tempdir(CLEANUP => 1);
    my $csv = "\x{feff}id, name ,amount,code,when\r\n"
            . "1,\"x, \"\"quoted\"\"\",1.50,00123,2024-01-02\r\n"
            . "\r\n"
            . "2,\"multi\nline\",2,7,2024-13-45\r\n"
            . "3,,,\"\",\n"
            . "BAD,ok,3.25,8,2024-01-03";
    open my $fh, '>:raw:encoding(UTF-8)', "$dir/a.csv" or die; print {$fh} $csv; close $fh;
    my ($rep, $err, $res) = run({}, sub { $L->can('load_csv')->($_[0], 'icx_csv', "$dir/a.csv", max_errors => 1) });
    my ($create) = grep { /^CREATE/ } @{ sqls($rep) };
    check(($create // '') eq 'CREATE TABLE "ADMIN"."ICX_CSV" ("ID" NVARCHAR(3), "NAME" NVARCHAR(11), "AMOUNT" NUMERIC(3,2), "CODE" NVARCHAR(5), "WHEN" NVARCHAR(10)) DISTRIBUTE ON RANDOM',
          'csv: the types come from every row, header names trimmed and folded (got ' . ($create // $err) . ')');
    my $got = rows_of($rep);
    check($got && $J->encode($got) eq $J->encode([['1', 'x, "quoted"', '1.50', '00123', '2024-01-02'], ['2', "multi\nline", '2', '7', '2024-13-45'],
          ['3', undef, undef, '', undef], ['BAD', 'ok', '3.25', '8', '2024-01-03']]),
          'csv: BOM stripped, empty line skipped, quoted delimiter and quote, unquoted empty NULL, quoted empty "" (got ' . $J->encode($got // []) . ')');
    check($res && $res->rejected == 1 && $res->bad_rows->[0]{row} == 4 && $res->bad_rows->[0]{line} == 7,
          'csv: the bad row 4 names CSV line 7 (got line ' . ($res ? $res->bad_rows->[0]{line} // 'undef' : $err) . ')');
    # A text column of an existing BIGINT table: the server refuses BAD; max_errors 0 names the line.
    ($rep, $err) = run({}, sub { $L->can('load_csv')->($_[0], 'icx_csv2', "$dir/a.csv", columns => [['id', 'BIGINT'], 'name', 'amount', 'code', 'when']) });
    check(ref $err && $err->isa('Smart::Wire::Load::BadRowsError') && "$err" =~ /row 4 line 7 \(column ID, BIGINT\)/, "csv: max_errors 0 names row 4 line 7 ($err)");
    # A broken CSV: an open quote, a character after a closing quote, a wrong field count, bad UTF-8.
    for my $case (["a\n\"x\n", qr/no closing quote/], ["a\n\"x\"y\n", qr/line 2: a character follows a closing quote/],
                  ["a,b\n1\n", qr/line 2 has 1 fields, and 2 columns/], ["a\n\xff\n", qr/line 2 of the file is not UTF-8/]) {
        open my $b, '>:raw', "$dir/b.csv" or die; print {$b} $case->[0]; close $b;
        my ($rep2, $err2) = run({}, sub { $L->can('load_csv')->($_[0], 'icx_b', "$dir/b.csv") });
        check($err2 && "$err2" =~ $case->[1] && !sql_like($rep2, qr/^INSERT/), "csv: $case->[1] ($err2)");
    }
}

# ---- 18. RULE KEYS and METADATA: the file decides; an unknown key or value is an error -----
{
    my $path = Smart::Wire::Load::_file_path();
    my $orig = $J->decode(do { local $/; open my $f, '<:raw', $path or die; <$f> });
    my $try = sub {
        my ($change) = @_;
        my $d = $J->decode($J->encode($orig));
        $change->($d);
        my $p = File::Temp->new(SUFFIX => '.json');
        print {$p} $J->encode($d); close $p;
        my $doc = eval { Smart::Wire::Load::document("$p") };
        return ($doc, $@);
    };
    for my $case ([sub { $_[0]{csv_rules}{new_key} = 1 }, qr/does not know the key 'new_key'/],
                  [sub { $_[0]{csv_rules}{encoding} = 'utf-16' }, qr/csv_rules.encoding 'utf-16' is not known/],
                  [sub { $_[0]{csv_rules}{unquoted_empty} = 'zero' }, qr/unquoted_empty 'zero' is not known/],
                  [sub { $_[0]{csv_rules}{record_ends} = ["\x1e"] }, qr/record_ends/],
                  [sub { $_[0]{column_encodings}[0]{encoding} = 'utf-16' }, qr/the encoding 'utf-16' is not known/],
                  [sub { $_[0]{escape_rules}{quote} = '"' }, qr/escape_rules: this driver does not know the key 'quote'/],
                  [sub { $_[0]{float_text_rules}[0]{form} = 'hex' }, qr/form 'hex' is not known/],
                  [sub { $_[0]{text_rules}[0]{kind} = 'money' }, qr/the kind 'money' cannot come from CSV text/]) {
        my (undef, $e) = $try->($case->[0]);
        check($e && "$e" =~ $case->[1], "rule keys: $case->[1] ($e)");
    }
    # RULE KEYS AND is_active: a switched-off row may name a value that the
    # driver does not implement; the same row switched on is an error.
    for my $case ([sub { $_[0]{text_rules}[0]{kind} = 'money' }, 'text_rules kind money'],
                  [sub { $_[0]{column_encodings}[0]{encoding} = 'utf-16' }, 'column_encodings utf-16'],
                  [sub { $_[0]{float_text_rules}[0]{form} = 'hex' }, 'float_text_rules form hex'],
                  [sub { $_[0]{type_rules}[0]{kind} = 'interval' }, 'type_rules kind interval']) {
        my ($doc, $e) = $try->($case->[0]);
        check(!$doc && $e, "is_active: an active row with $case->[1] is an error");
        ($doc, $e) = $try->(sub {
            my $d = $_[0];
            my ($list) = grep { ref $d->{$_} eq 'ARRAY' } split / /, $case->[1];
            my $row = { %{ $d->{$list}[0] }, is_active => JSON::PP::false, rule_order => 999 };
            $case->[0]->({ $list => [$row] });
            push @{ $d->{$list} }, $row;
        });
        check($doc && !$e, "is_active: a switched-off row with $case->[1] loads" . ($e ? " ($e)" : ''));
    }
    # RULE KEYS DETAIL: one bad copy for each check; the same row switched
    # off loads.
    my $idx = sub { my ($list, $want) = @_; my $i = 0; for (@$list) { return $i if $want->($_); $i++ } die 'no row' };
    for my $case (
        [type_rules => sub { $_[0]{limits} = [{ stat => 'min_valu', max => 1 }] }, sub { @{ $_[0]{limits} } }, qr/a limit must have a known stat/, 'limit stat min_valu'],
        [type_rules => sub { $_[0]{limits} = { stat => 'precision', max => 38 } }, sub { ref $_[0]{limits} eq 'ARRAY' && @{ $_[0]{limits} } }, qr/limits must be a list/, 'limits given as a JSON object'],
        [type_rules => sub { $_[0]{limits} = [{ stat => 'precision', max => 38, step => 1 }] }, sub { @{ $_[0]{limits} } }, qr/only the keys stat, min and max/, 'limit key step'],
        [type_rules => sub { $_[0]{template} = 'NUMERIC({precison},0)' }, sub { ($_[0]{template} // '') =~ /\{/ }, qr/template placeholder \{precison\}/, 'template {precison}'],
        [using_options => sub { $_[0]{value} = '{log_dir}' }, sub { ($_[0]{value} // '') =~ /\{logdir\}/ }, qr/placeholder \{log_dir\} is not known/, 'option {log_dir}'],
        [value_refusals => sub { $_[0]{ignore_case} = 'yes' }, sub { 1 }, qr/ignore_case must be true or false/, 'ignore_case yes'],
    ) {
        my ($list, $change, $pick, $re, $what) = @$case;
        my (undef, $e) = $try->(sub { my $d = $_[0]; my $i = $idx->($d->{$list}, $pick); $change->($d->{$list}[$i]) });
        check($e && "$e" =~ $re, "rule keys detail: $what is an error ($e)");
        my ($doc, $e2) = $try->(sub {
            my $d = $_[0];
            my $i = $idx->($d->{$list}, $pick);
            my $row = { %{ $d->{$list}[$i] }, is_active => JSON::PP::false, rule_order => 999 };
            $change->($row);
            push @{ $d->{$list} }, $row;
        });
        check($doc && !$e2, "rule keys detail: $what in a switched-off row loads" . ($e2 ? " ($e2)" : ''));
    }
    {
        my (undef, $e) = $try->(sub { $_[0]{escape_rules}{escape} = "\\\\" });
        check($e && "$e" =~ /escape_rules.escape must be one ASCII character/, "rule keys detail: an escape of 2 characters is an error ($e)");
    }
    # csv_rules.strip_bom is honoured for both values.
    {
        my $dir = tempdir(CLEANUP => 1);
        open my $fh, '>:raw', "$dir/bom.csv" or die; print {$fh} "\xef\xbb\xbfa\n"; close $fh;
        my ($nobom) = $try->(sub { $_[0]{csv_rules}{strip_bom} = JSON::PP::false });
        my %got;
        for my $case ([with => undef], [without => $nobom]) {
            local $Smart::Wire::Load::DOC_CACHE{ $path } = $case->[1] if $case->[1];
            my ($rep, $err) = run({}, sub { $L->can('load_csv')->($_[0], 'ICX_BOM', "$dir/bom.csv", header => 0, columns => [['v', 'NVARCHAR(10)']]) });
            $got{ $case->[0] } = (rows_of($rep) // [[$err]])->[0][0];
        }
        check(($got{with} // '') eq 'a', 'strip_bom true: the BOM is removed (' . ($got{with} // 'undef') . ')');
        check(($got{without} // '') eq "\xef\xbb\xbfa", 'strip_bom false: the BOM stays as data');
    }
    # A row change changes the behaviour with no code change: a type rule for
    # integer with a lower rule_order gives INTEGER.
    my ($doc) = $try->(sub { unshift @{ $_[0]{type_rules} }, { %{ $_[0]{type_rules}[0] }, rule_order => 5, template => 'INTEGER', limits => [] } });
    local $Smart::Wire::Load::DOC_CACHE{ $path } = $doc;
    my ($rep) = run({}, sub { $L->can('load_rows')->($_[0], 'ICX_M', [[1]], columns => ['v']) });
    check(sql_like($rep, qr/^CREATE TABLE "ADMIN"\."ICX_M" \("V" INTEGER\)/), 'metadata: an added type_rules row changes CREATE TABLE');
}

# ---- 17b. SERVER REASON CLASS v2: the type comes from the driver, never from the log --------
{
    my $log = "  1: 2(1) [2, Smith] Bad numeric value Smith in column 3\n";
    my ($rep, $err, $res, $warns) = run({ log_text => $log }, sub {
        $L->can('load_rows')->($_[0], 'ICX_RC', [[1, 'a'], [2, 'BAD'], [3, 'c']], columns => [['id', 'BIGINT'], ['n', 'NVARCHAR(9)']], max_errors => 1);
    });
    my $w = join ' | ', @$warns;
    check($res && $res->rejected == 1 && $w =~ /row 2 \(column N, NVARCHAR\(9\)\)/ && $w !~ /Smith/,
          "reason class: the WARNING names row 2, column N and the driver type NVARCHAR(9), not Smith ($w)");
    check($res && $res->bad_rows->[0]{reason} =~ /Smith/ && $res->bad_rows->[0]{type} eq 'NVARCHAR(9)',
          'reason class: the server reason stays in bad_rows; its type is the driver type');
    ($rep, $err) = run({ log_text => $log }, sub {
        $L->can('load_rows')->($_[0], 'ICX_RC', [[1, 'a'], [2, 'BAD']], columns => [['id', 'BIGINT'], ['n', 'NVARCHAR(9)']]);
    });
    check($err && "$err" =~ /row 2 \(column N, NVARCHAR\(9\)\)/ && "$err" !~ /Smith/,
          "reason class: the exception text has no Smith ($err)");
}

# ---- 18a. VALUE CHECK FOR EVERY KIND: a float text is checked before the conversion -------
for my $bad ('1,5', 'abc', '12abc', '') {
    my @w;
    my ($rep, $err, undef, $warns) = run({}, sub {
        $L->can('load_rows')->($_[0], 'ICX_FLT', [[1, { type => 'float', value => 1.25 }], [2, { type => 'float', value => $bad }]], columns => ['id', 'f']);
    });
    check($err && "$err" =~ /row 2, column F: the value is not a float number/, "float text '$bad': a data error names row 2 and column F ($err)");
    check(length($bad) < 2 || ("$err" !~ /\Q$bad\E/ && !grep({ /\Q$bad\E/ || /isn't numeric/ } @$warns)),
          "float text '$bad': no value in the error and no numeric warning (" . join(' | ', @$warns) . ')');
    check(!sql_like($rep, qr/^(?:BEGIN|INSERT)/), "float text '$bad': nothing was sent");
}
{
    my ($rep, $err, $res) = run({}, sub {
        $L->can('load_rows')->($_[0], 'ICX_FLT2', [[{ type => 'float', value => '1.5e3' }], [{ type => 'float', value => '-inf' }], [2.5]], columns => ['f']);
    });
    my $got = rows_of($rep);
    check($res && $got && join(',', map { $_->[0] } @$got) eq '1500,-inf,2.5', 'float text: 1.5e3, -inf and a number load (' . $J->encode($got // [$err]) . ')');
}
{
    my ($rep, $err) = run({}, sub {
        $L->can('load_rows')->($_[0], 'ICX_TSN', [[{ type => 'timestamp', value => '2024-01-02 03:04:05.1234567' }]], columns => ['t']);
    });
    check($err && "$err" =~ /row 1, column T: the value is not a timestamp/ && "$err" !~ /1234567/,
          "a timestamp with 7 fraction digits is refused, never cut, no value in the text ($err)");
}

# ---- 18c. a number that was also used as a string ---------------------------------------
{
    my ($n, $x) = (5, 2.5);
    my $str = "$n $x";    # both now have a string form too
    my ($rep, $err) = run({}, sub { $L->can('load_rows')->($_[0], 'ICX_DUAL', [[$n, $x]], columns => ['n', 'x']) });
    my ($create) = grep { /^CREATE TABLE/ } @{ sqls($rep) };
    # Before Perl 5.36 an integer used as a string has the string flag; a
    # float keeps its number flag only.
    my $want = $Smart::Wire::Load::CREATED_AS_NUMBER ? '"N" BIGINT, "X" DOUBLE PRECISION' : '"N" NVARCHAR(1), "X" DOUBLE PRECISION';
    check(($create // '') =~ /\Q$want\E/, 'a number used as a string: ' . ($Smart::Wire::Load::CREATED_AS_NUMBER ? 'a number (Perl 5.36+)' : 'text (Perl before 5.36, as documented)')
          . ' (' . ($create // $err) . ')');
    my $t = '7';
    my $sum = $t + 0;     # a string used as a number stays text
    ($rep, $err) = run({}, sub { $L->can('load_rows')->($_[0], 'ICX_DUAL2', [[$t]], columns => ['t']) });
    ($create) = grep { /^CREATE TABLE/ } @{ sqls($rep) };
    check(($create // '') =~ /"T" NVARCHAR\(1\)/, 'a string used as a number loads as text (' . ($create // $err) . ')');
}

# ---- 18d. WINDOWS SAME-FILE: an inode 0 is never the same file; the device counts -------
{
    my $S = \&Smart::Wire::Client::_same_file;
    check($S->([7, 42], 7, 42), 'same file: the same device and inode');
    check(!$S->([7, 0], 7, 0), 'same file: inode 0 on both sides is not the same file');
    check(!$S->([7, 42], 7, 0) && !$S->([7, 0], 7, 42), 'same file: inode 0 on one side is not the same file');
    check(!$S->([8, 42], 7, 42), 'same file: another device is not the same file');
}

# ---- 18b. TYPE-RULE MESSAGE: the sizes of the values, never a value -------------------------
{
    my $big = '9' x 40;
    my ($rep, $err) = run({}, sub { $L->can('load_rows')->($_[0], 'ICX_BIG', [[Math::BigInt->new($big)]], columns => ['v']) });
    check($err && "$err" =~ /no type rule of bulk-load\.json fits the integer values of column V \(precision 40\)/,
          "type rule: a 40-digit integer fits no rule; the text names precision 40 ($err)");
    check("$err" !~ /9999/ && "$err" !~ /min_value|max_value/, 'type rule: the text holds no value and no min_value or max_value');
    check(!sql_like($rep, qr/^(?:BEGIN|CREATE|INSERT)/), 'type rule: nothing was sent');
}

# ---- 19. WINDOWS PATHS: no verbatim prefix; strip, resolve, strip ---------------------------
{
    my $S = \&Smart::Wire::Client::_strip_verbatim;
    check($S->('\\\\?\\C:\\Temp\\x') eq 'C:\\Temp\\x', 'windows: \\\\?\\C:\\x gives C:\\x');
    check($S->('\\\\?\\UNC\\srv\\share\\x') eq '\\\\srv\\share\\x', 'windows: \\\\?\\UNC\\srv gives \\\\srv');
    check($S->('/tmp/x') eq '/tmp/x', 'windows: a POSIX path is unchanged');
    my $d = tempdir(CLEANUP => 1);
    mkdir "$d/sub";
    check(Smart::Wire::Client::_load_norm_path("$d/sub/../sub") eq Cwd::realpath("$d/sub"), 'paths: a .. is resolved before the compare');
}

check(@work_made > 20 && tmp_left() == $tmp_before, 'no temporary directory is left at the end (' . scalar(@work_made) . ' made)');
print $failed ? "$failed checks FAILED\n" : "all checks passed\n";
exit($failed ? 1 : 0);

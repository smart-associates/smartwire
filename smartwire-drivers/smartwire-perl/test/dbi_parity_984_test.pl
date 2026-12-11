#!/usr/bin/env perl
# Test for #984 (DBI parity): server notices, more_results for a text of
# several statements, the column attributes TYPE, PRECISION, SCALE and
# NULLABLE, type_info, and the typmod header probe of the connect.
# Offline: the answers of a fake server go through a socket pair.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI qw(:sql_types);
use Smart::Wire::Client;
use IO::Handle;
use Socket;

my $f = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $f++; warn "FAILED: $msg\n" }
sub same { my ($a, $b) = @_; return join(',', map { $_ // 'undef' } @$a) eq join(',', map { $_ // 'undef' } @$b) }

sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub ready { msg('Z') }
sub notice { msg('N', "NOTICE:  $_[0]\n\0") }
# A text row result: columns [name, oid, typmod], rows of values.
sub rows_of {
    my ($cols, @rows) = @_;
    my $t = pack('n', scalar @$cols);
    $t .= "$_->[0]\0" . pack('l> n l> C', $_->[1], -1, $_->[2] // -1, 0) for @$cols;
    my $out = msg('T', $t);
    for my $r (@rows) {
        my $bm = "\0" x int((@$r + 7) / 8);
        my $vals = '';
        for my $i (0 .. $#$r) {
            next unless defined $r->[$i];
            vec($bm, int($i / 8) * 8 + (7 - $i % 8), 1) = 1;
            $vals .= pack('l>', 4 + length $r->[$i]) . $r->[$i];
        }
        $out .= msg('D', $bm . $vals);
    }
    return $out . msg('C', 'SELECT ' . scalar(@rows) . "\0");
}

my (@PEERS, @KIDS);
END { kill 'TERM', @KIDS if @KIDS }
sub fake_client {
    my ($header, @answers) = @_;
    socketpair(my $a, my $b, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
    $_->autoflush(1) for $a, $b;
    my $all = join '', @answers;
    if (length $all > 65536) {
        # A large answer does not fit the socket buffer: a child writes it.
        my $pid = fork // die "fork: $!";
        if (!$pid) { close $a; syswrite($b, $all) or die "write: $!"; sleep 30; exit 0 }
        push @KIDS, $pid;
    }
    elsif (length $all) { syswrite($b, $all) or die "write: $!" }
    my $c = bless { s => $a, rbuf => '', rpos => 0, busy => 0, running => 0, host => 'fake',
                    last_update_count => -1, backend_pid => 4242, backend_key => 1,
                    typmod_header => $header }, 'Smart::Wire::Client';
    push @PEERS, $b;
    return $c;
}
sub dbh_on {
    my $c = shift;
    no warnings 'redefine';
    local *Smart::Wire::Client::connect = sub { $c };
    return DBI->connect('dbi:SmartWire:host=h;database=D', 'u', 'p', { RaiseError => 1, PrintError => 0 });
}

# ---- 1. notices ------------------------------------------------------------------
{
    my $c = fake_client(16, notice('first one') . notice('second') . rows_of([['A', 23]], ['1']) . ready(),
                        rows_of([['A', 23]], ['2']) . ready());
    my $r = $c->query('SELECT 1');
    check(same($c->notices, ['first one', 'second']), 'client: the notices of the text, without "NOTICE:"');
    $c->query('SELECT 2');
    check(same($c->notices, []), 'client: the next text starts with no notices');
}
{   # At most the last 100 notices.
    my $c = fake_client(16, (map { notice("n$_") } 1 .. 150), msg('C', "SET\0"), ready());
    $c->query('CALL P()');
    my $n = $c->notices;
    check(@$n == 100 && $n->[0] eq 'n51' && $n->[-1] eq 'n150', 'client: the last 100 notices are kept ('
        . scalar(@$n) . ", first $n->[0])");
}
{   # At most 1 MiB in all: the oldest go first.
    my $big = 'x' x (600 * 1024);
    my $c = fake_client(16, notice("a$big"), notice("b$big"), notice('c'), msg('C', "SET\0"), ready());
    $c->query('CALL P()');
    my $n = $c->notices;
    check(@$n == 2 && substr($n->[0], 0, 1) eq 'b' && $n->[1] eq 'c', 'client: notices over 1 MiB drop the oldest');
}
{   # DBI: $sth->{sw_notices} and $dbh->{sw_notices}; a stream collects them too.
    my $c = fake_client(16, rows_of([['A', 23]], ['1'], ['2']) =~ s/(D\xff)/@{[notice('mid')]}$1/r . ready(),
                        notice('from do') . msg('C', "INSERT 0 1\0") . ready());
    my $dbh = dbh_on($c);
    my $sth = $dbh->prepare('SELECT A FROM T');
    $sth->execute;
    my @all;
    while (my $row = $sth->fetchrow_arrayref) { push @all, $row->[0] }
    check("@all" eq '1 2' && same($sth->{sw_notices}, ['mid']), 'DBI stream: sw_notices of the handle');
    $dbh->do('INSERT INTO T VALUES (1)');
    check(same($dbh->{sw_notices}, ['from do']), 'DBI: $dbh->{sw_notices} of the last statement');
    check(same($sth->{sw_notices}, ['mid']), 'DBI: the statement handle keeps its own notices');
}

# ---- 2. more_results ---------------------------------------------------------------
{
    my $answer = rows_of([['A', 23]], ['1'], ['2']) . msg('C', "INSERT 0 3\0")
               . rows_of([['B', 1043, 16 + 10], ['C', 16]], ['x', 't']) . ready();
    my $c = fake_client(16, $answer, $answer);
    my $dbh = dbh_on($c);
    my $sth = $dbh->prepare('SELECT A FROM T; INSERT INTO T SELECT * FROM T; SELECT B, C FROM U');
    my $rv = $sth->execute;
    check($rv == 3, "execute returns the INSERT count of the text ($rv)");
    check(same($sth->{NAME}, ['A']) && $sth->{NUM_OF_FIELDS} == 1, 'the first set is current');
    my $rows = $sth->fetchall_arrayref;
    check(@$rows == 2 && $rows->[1][0] eq '2', 'the rows of the first set');
    check($sth->more_results, 'more_results: a second set follows');
    check(same($sth->{NAME}, ['B', 'C']) && $sth->{NUM_OF_FIELDS} == 2, 'the second set: two columns');
    check(same($sth->{TYPE}, [SQL_VARCHAR, SQL_BOOLEAN]) && same($sth->{PRECISION}, [10, 1]),
        'the second set: its own TYPE and PRECISION');
    my $r2 = $sth->fetchrow_arrayref;
    check($r2 && $r2->[0] eq 'x' && $r2->[1] eq 'true', 'the row of the second set');
    check(!$sth->more_results, 'more_results: no third set');
    check(!$sth->{Active}, 'the handle is not active after the last set');
    check(!defined $sth->fetchrow_arrayref, 'fetch after the last set gives undef');
    # The DBI loop of the documentation, on the same text again.
    $sth->execute;
    my @seen;
    do { while (my $r = $sth->fetchrow_arrayref) { push @seen, $r->[0] } } while ($sth->more_results);
    check("@seen" eq '1 2 x', "the DBI do-while loop reads every set (@seen)");
}
{   # A one-statement stream has one set; more_results ends it with no error.
    my $c = fake_client(16, rows_of([['A', 23]], ['1'], ['2']) . ready(), rows_of([['A', 23]], ['3']) . ready());
    my $dbh = dbh_on($c);
    my $sth = $dbh->prepare('SELECT A FROM T');
    $sth->execute;
    $sth->fetchrow_arrayref;
    check(!$sth->more_results && !$sth->err && !$sth->{Active}, 'stream: more_results finishes it and gives false');
    my ($v) = $dbh->selectrow_array('SELECT A FROM T');
    check(($v // '') eq '3', 'stream: the connection works after more_results');
}

# ---- 1b. N3: notice text is decoded with replacement; the limit counts bytes ------------
{
    my $c = fake_client(16, notice("bad \xff byte \xc3\xa9") . msg('C', "SET\0") . ready());
    $c->query('CALL P()');
    my $n = $c->notices->[0];
    check($n eq "bad \x{FFFD} byte \x{e9}",
        'N3: an invalid byte in a notice becomes U+FFFD, no raw byte stays');
    # 700000 two-byte characters are 1.4 MB: over the byte limit, under it in characters.
    my $wide = "\xc3\xa9" x 700000;
    my $c2 = fake_client(16, notice($wide) . msg('C', "SET\0") . ready());
    $c2->query('CALL P()');
    my $t = $c2->notices->[0];
    my $bytes = do { require Encode; length Encode::encode('UTF-8', $t) };
    check($bytes <= 1 << 20 && $bytes > (1 << 20) - 4 && $t =~ /\A\x{e9}+\z/,
        "N3: one notice of 1.4 MB is cut to the byte limit at a character boundary ($bytes bytes)");
    my $c3 = fake_client(16, notice("\xc3\xa9" x 400000) . notice("\xc3\xa9" x 400000) . msg('C', "SET\0") . ready());
    $c3->query('CALL P()');
    check(@{ $c3->notices } == 1, 'N3: two notices of 800000 bytes each: the older one goes (limit in bytes)');
}

# ---- 2b. M1: the name attributes of the first set must not leak into the next -----------
{
    my $answer = rows_of([['Alpha', 23], ['Beta', 23]], ['1', '2']) . msg('C', "INSERT 0 1\0")
               . rows_of([['Gamma', 23]], ['3']) . ready();
    my $dbh = dbh_on(fake_client(16, $answer));
    my $sth = $dbh->prepare('SELECT A, B FROM T; SELECT G FROM U');
    $sth->execute;
    # Read the cached names of the first set, as a caller does.
    check(same($sth->{NAME_lc}, ['alpha', 'beta']) && exists $sth->{NAME_hash}{Alpha},
        'first set: NAME_lc and NAME_hash');
    my @cached = ($sth->{NAME_uc}, $sth->{NAME_lc_hash}, $sth->{NAME_uc_hash});
    $sth->fetchall_arrayref;
    check($sth->more_results, 'M1: a second set follows');
    check(same($sth->{NAME_lc}, ['gamma']), 'M1: NAME_lc of the second set (' . join(',', @{ $sth->{NAME_lc} }) . ')');
    check(same($sth->{NAME_uc}, ['GAMMA']), 'M1: NAME_uc of the second set');
    my $h = $sth->{NAME_hash};
    check(keys(%$h) == 1 && exists $h->{Gamma} && !exists $h->{Alpha}, 'M1: NAME_hash of the second set');
    check(keys(%{ $sth->{NAME_lc_hash} }) == 1 && exists $sth->{NAME_lc_hash}{gamma}, 'M1: NAME_lc_hash of the second set');
    $sth->finish;
}

# ---- 3. TYPE, PRECISION, SCALE, NULLABLE --------------------------------------------
{
    my @cols = (['I', 23], ['N', 1700, 16 + ((12 << 16) | 3)], ['V', 1043, 16 + 20], ['W', 2530, 16 + 7],
                ['C', 1042, 16 + 5], ['T', 1184], ['B', 16], ['Y', 2568, 16 + 9], ['IV', 1186],
                ['D', 1082], ['BI', 20], ['BY', 2500], ['F', 701], ['X', 9999]);
    my $c = fake_client(16, rows_of(\@cols) . ready(), rows_of(\@cols) . ready());
    my $dbh = dbh_on($c);
    my $sth = $dbh->prepare('SELECT * FROM T');
    $sth->execute;
    check(same($sth->{TYPE}, [SQL_INTEGER, SQL_NUMERIC, SQL_VARCHAR, SQL_WVARCHAR, SQL_CHAR,
        SQL_TYPE_TIMESTAMP, SQL_BOOLEAN, SQL_VARBINARY, SQL_INTERVAL, SQL_TYPE_DATE, SQL_BIGINT,
        SQL_TINYINT, SQL_DOUBLE, SQL_UNKNOWN_TYPE]), 'TYPE of each column: ' . join(',', @{ $sth->{TYPE} }));
    check(same($sth->{PRECISION}, [10, 12, 20, 7, 5, 26, 1, 9, 49, 10, 19, 3, 15, undef]),
        'PRECISION from the typmod and the header: ' . join(',', map { $_ // 'undef' } @{ $sth->{PRECISION} }));
    check(same($sth->{SCALE}, [0, 3, undef, undef, undef, 6, 0, undef, undef, 0, 0, 0, undef, undef]),
        'SCALE: ' . join(',', map { $_ // 'undef' } @{ $sth->{SCALE} }));
    check(same($sth->{NULLABLE}, [(2) x @cols]), 'NULLABLE is 2 (not known) for each column');
    $sth->finish;
    # With no header (the probe failed): the sizes from the modifier are undef.
    $c->{typmod_header} = undef;
    $sth->execute;
    check(!defined $sth->{PRECISION}[1] && !defined $sth->{SCALE}[1] && !defined $sth->{PRECISION}[2]
          && $sth->{PRECISION}[0] == 10, 'no header: NUMERIC and VARCHAR sizes are undef, never a guess');
    $sth->finish;
}
{   # The header of NPS 7.2 is 12.
    my $c = fake_client(12, rows_of([['N', 1700, 12 + ((38 << 16) | 38)], ['V', 1043, 12 + 1]]) . ready());
    my $dbh = dbh_on($c);
    my $sth = $dbh->prepare('SELECT * FROM T');
    $sth->execute;
    check(same($sth->{PRECISION}, [38, 1]) && same($sth->{SCALE}, [38, undef]), 'header 12: NUMERIC(38,38), VARCHAR(1)');
    $sth->finish;
}

# ---- 4. type_info ---------------------------------------------------------------------
{
    my $dbh = dbh_on(fake_client(16));
    my @int = $dbh->type_info(SQL_INTEGER);
    check(@int == 1 && $int[0]{TYPE_NAME} eq 'INTEGER' && $int[0]{COLUMN_SIZE} == 10, 'type_info(SQL_INTEGER)');
    my ($num) = $dbh->type_info(SQL_NUMERIC);
    check($num && $num->{CREATE_PARAMS} eq 'precision,scale' && $num->{MAXIMUM_SCALE} == 38, 'type_info(SQL_NUMERIC)');
    my ($vc) = $dbh->type_info(SQL_VARCHAR);
    check($vc && $vc->{TYPE_NAME} eq 'CHARACTER VARYING' && $vc->{LITERAL_PREFIX} eq "'", 'type_info(SQL_VARCHAR)');
    my $all = DBD::SmartWire::db::type_info_all($dbh);
    my @dt = map { $_->[1] } @$all[1 .. $#$all];
    check(join(',', @dt) eq join(',', sort { $a <=> $b } @dt), 'type_info_all rows are in DATA_TYPE order');
}

# ---- 5. the typmod header probe ---------------------------------------------------------
check(Smart::Wire::Client::_typmod_header_of([{ tag => 'SET' }, { columns => [{ typmod => 17 }] }]) == 16,
    'probe: VARCHAR(1) with typmod 17 gives header 16');
check(Smart::Wire::Client::_typmod_header_of([{ tag => 'SET' }, { columns => [{ typmod => 13 }] }]) == 12,
    'probe: typmod 13 gives header 12');
for my $bad ([undef, 'no result'], [[{ tag => 'SET' }], 'no columns'], [[{ columns => [{ typmod => -1 }] }], 'typmod -1'],
             [[{ columns => [{ typmod => 99 }] }], 'typmod 99'], [[{ columns => [{ typmod => 17 }, { typmod => 17 }] }], 'two columns']) {
    check(!defined Smart::Wire::Client::_typmod_header_of($bad->[0]), "probe: $bad->[1] gives no header");
}

print $f ? "$f FAILED\n" : "all passed\n";
exit($f ? 1 : 0);

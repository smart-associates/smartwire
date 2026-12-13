#!/usr/bin/env perl
# Batch B2: the root cause of the live failure of dbi_e2e.pl ("busy: a
# streamed result is open"). A DBI caller takes the one row of a result with
# fetchrow_array and runs the next statement. The server had sent the end of
# the answer right after the row, but the stream stayed open until a fetch
# read past the last row. Now a new statement ends such a stream first. The
# #816 rule stays for a stream with rows left: busy, nothing sent, the rows
# stay in order. Offline: a forked loopback fake appliance plays the server.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use Smart::Wire::Client;
require "$FindBin::Bin/fake_nps_b2.pl";
FakeNPS::watchdog(120);

$| = 1;
my $failed = 0;
sub check($$) { my ($ok, $msg) = @_; print(($ok ? 'ok' : 'FAILED') . " - $msg\n"); $failed++ unless $ok }

# The fake server: "ONE" gives one row, "THREE" three rows, "BAD" a row and
# then an error, anything else the row 42.
sub server {
    return FakeNPS::start(sub {
        my ($sql, $io) = @_;
        if    ($sql eq 'ONE')   { $io->send(FakeNPS::rowset(['A'], [['1']])) }
        elsif ($sql eq 'THREE') { $io->send(FakeNPS::rowset(['A'], [['1'], ['2'], ['3']])) }
        elsif ($sql eq 'BAD')   { $io->send(FakeNPS::rowset(['A'], [['1']], 1) . FakeNPS::error('division by zero')) }
        else                    { $io->send(FakeNPS::rowset(['N'], [['42']])) }
    });
}

{   # 1. Client API: one row taken, the end is in the buffer: the next statement runs.
    my $f = server();
    my $c = $f->{client};
    my $st = $c->query_stream('ONE');
    my $row = $st->next_row;
    check($row && $row->[0] eq '1', 'one row: the row comes');
    my $r = eval { $c->query('SELECT 42') };
    check($r && $r->{rows}[0][0] eq '42', 'one row: the next statement runs (got: ' . ($@ || 'ok') . ')');
    check(!defined $st->next_row, 'one row: the stream then gives its end');
    check(($st->tag // '') eq 'SELECT 1', 'one row: the stream keeps its own tag (got ' . ($st->tag // 'undef') . ')');
    my @rep = $f->finish;
    check((grep { /^sql / } @rep) == 2 && !grep({ $_ eq 'cancel' } @rep), 'one row: two statements, no cancel');
}

{   # 2. Rows left: the #816 rule. Busy, nothing sent, no row lost.
    my $f = server();
    my $c = $f->{client};
    my $st = $c->query_stream('THREE');
    my $first = $st->next_row;
    my $ok = eval { $c->query('SELECT 42'); 1 };
    check(!$ok && "$@" =~ /^busy: a streamed result is open/, 'rows left: busy');
    my @rest;
    while (my $r = $st->next_row) { push @rest, $r->[0] }
    check($first->[0] eq '1' && "@rest" eq '2 3', "rows left: every row comes in order (got $first->[0] @rest)");
    my $r = eval { $c->query('SELECT 42') };
    check($r && $r->{rows}[0][0] eq '42', 'rows left: the statement runs after the end');
    my @rep = $f->finish;
    check((grep { /^sql / } @rep) == 2, 'rows left: the busy statement was not sent');
}

{   # 3. The end of the stream is an error: it goes to the next fetch of the stream.
    my $f = server();
    my $c = $f->{client};
    my $st = $c->query_stream('BAD');
    $st->next_row;
    my $r = eval { $c->query('SELECT 42') };
    # An 'E' is not the end of the rows that the settle takes: busy.
    check(!$r && "$@" =~ /^busy/, 'error after the row: the next statement is busy');
    my $ok = eval { $st->next_row; 1 };
    check(!$ok && "$@" =~ /division by zero/, 'error after the row: the fetch raises the server error');
    $f->finish;
}

{   # 4. The DBI path of dbi_e2e.pl: prepare, execute, fetchrow_array once, next statement.
    my $f = server();
    no warnings 'redefine';
    local *Smart::Wire::Client::connect = sub { $f->{client} };
    my $dbh = DBI->connect('dbi:SmartWire:host=127.0.0.1;database=D', 'u', 'p', { RaiseError => 1, PrintError => 0 });
    my $sth = $dbh->prepare('ONE');
    $sth->execute;
    my @row = $sth->fetchrow_array;
    my $v = eval { $dbh->selectrow_array('SELECT 42') };
    check(defined $v && $v eq '42', 'DBI: the next statement after fetchrow_array runs (got: ' . ($v // $@) . ')');
    check(!defined $sth->fetchrow_arrayref && !$sth->err, 'DBI: the first handle then ends with no error');
    check(($sth->{sw_statusmessage} // '') eq 'SELECT 1', 'DBI: the handle keeps its own tag (got ' . ($sth->{sw_statusmessage} // 'undef') . ')');
    $dbh->disconnect;
    $f->finish;
}

print $failed ? "$failed checks FAILED\n" : "all checks passed\n";
exit($failed ? 1 : 0);

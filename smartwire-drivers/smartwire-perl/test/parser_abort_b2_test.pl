#!/usr/bin/env perl
# Batch B2 (PARSER ABORT, found live by the Rust load run): when the bad rows
# of a load reach MAXERRORS, NPS sends 'x' (parser abort), then 'e' (the log
# files), 'E' and 'Z'. The driver must read on to 'Z', raise the server
# error from 'E', send no cancel and keep the connection usable. A driver
# that stops at 'x' leaves the answer in the socket; its recovery then
# cancels or closes mid-answer, and a close mid-answer can restart NPS 7.2.
# Offline: a forked loopback fake appliance plays the server.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use Smart::Wire::Client;
require "$FindBin::Bin/fake_nps_b2.pl";
FakeNPS::watchdog(120);

$| = 1;
my $failed = 0;
sub check($$) { my ($ok, $msg) = @_; print(($ok ? 'ok' : 'FAILED') . " - $msg\n"); $failed++ unless $ok }
my $tmp = tempdir(CLEANUP => 1);
open my $fh, '>', "$tmp/rows.txt" or die $!;
print {$fh} "1|a\n2|b\n";
close $fh;

my $maxerr = 'External Table : count of bad input rows reached maxerrors limit';
my $f = FakeNPS::start(sub {
    my ($sql, $io) = @_;
    if ($sql =~ /^INSERT/) {
        $io->load_file("$tmp/rows.txt");
        $io->send(FakeNPS::parser_abort()
                . FakeNPS::log_frame($tmp, 'b2_abort', 1, "  1: 2(1) [1, INT8] bad\n")
                . FakeNPS::error($maxerr));
        return;
    }
    $io->send(FakeNPS::rowset(['N'], [[42]]));
});
my $c = $f->{client};
my $ok = eval { $c->query("INSERT INTO t SELECT * FROM EXTERNAL '$tmp/rows.txt' USING (REMOTESOURCE 'odbc')"); 1 };
my $e = $@;
check(!$ok, 'the load fails');
check("$e" =~ /reached maxerrors limit/, "the caller gets the server error from 'E' (got: $e)");
check("$e" !~ /parser abort/, 'the error is not the parser-abort text of the driver');
check($c->{s} && !$c->{busy}, 'the connection is open and idle');
my $r = eval { $c->query('SELECT 42') };
check($r && $r->{rows}[0][0] == 42, 'the next statement works: ' . ($@ || 'ok'));
check(-e "$tmp/b2_abort.nzlog", 'the log frame after x was read and written');
my @rep = $f->finish;
check(!grep({ $_ eq 'cancel' } @rep), 'no cancel went out: ' . join(' | ', grep { !/^file/ } @rep));
check((grep { /^sql / } @rep) == 2, 'two statements reached the server');

# 'x' and then 'Z' with no 'E': the load still fails, at 'Z', with the
# driver text, and the connection stays usable.
my $f2 = FakeNPS::start(sub {
    my ($sql, $io) = @_;
    if ($sql =~ /^INSERT/) {
        $io->load_file("$tmp/rows.txt");
        $io->send(FakeNPS::parser_abort() . FakeNPS::ready());
        return;
    }
    $io->send(FakeNPS::rowset(['N'], [[7]]));
});
my $c2 = $f2->{client};
$ok = eval { $c2->query("INSERT INTO t SELECT * FROM EXTERNAL '$tmp/rows.txt' USING (REMOTESOURCE 'odbc')"); 1 };
check(!$ok && "$@" =~ /parser abort/, "x then Z with no E: the load fails (got: $@)");
$r = eval { $c2->query('SELECT 7') };
check($r && $r->{rows}[0][0] == 7, 'x then Z: the next statement works');
@rep = $f2->finish;
check(!grep({ $_ eq 'cancel' } @rep), 'x then Z: no cancel');

print $failed ? "$failed checks FAILED\n" : "all checks passed\n";
exit($failed ? 1 : 0);

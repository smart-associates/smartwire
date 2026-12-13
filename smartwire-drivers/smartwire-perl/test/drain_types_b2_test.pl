#!/usr/bin/env perl
# Batch B2, DRAIN TYPES (review of PR #1120): a die from an alarm handler
# (a timeout) during a load. The recovery sends a cancel and drains the
# answer to 'Z'. The answer of a load can hold the parser abort 'x', a log
# file 'e' and a file request 'l', which are not framed like the standard
# messages. The old drain stopped at them and closed the socket in the
# middle of the answer (#188; NPS 7.2 can restart then), with the false
# WARNING "did not end within 10 s", and no ROLLBACK went out.
# Each case asserts: the load fails with the timeout, the socket stays open
# and usable, the helper's ROLLBACK reaches the server, no WARNING, and no
# work directory is left. Offline: a forked loopback fake server.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Time::HiRes ();
use Smart::Wire::Client;
use Smart::Wire::Load;
require "$FindBin::Bin/fake_nps_b2.pl";
FakeNPS::watchdog(120);

$| = 1;
if ($^O eq 'MSWin32') {
    # Windows Perl delivers an alarm only after a blocking read returns.
    print "skip - no alarm during a blocking read on Windows\nall checks passed\n";
    exit 0;
}
my $failed = 0;
sub check($$) { my ($ok, $msg) = @_; print(($ok ? 'ok' : 'FAILED') . " - $msg\n"); $failed++ unless $ok }
my $SEED = { catalog_nps_version => [11, 2, 1, 10], catalog_identifier_case => 'UPPERCASE' };
my @work;
{
    no warnings 'redefine';
    my $o = \&Smart::Wire::Load::_work_dir;
    *Smart::Wire::Load::_work_dir = sub { my $d = $o->(@_); push @work, $d; return $d };
}

# The INSERT answer after the cancel, for each case.
my %after_cancel = (
    'log frame' => sub { my ($io, $logdir) = @_; $io->send(FakeNPS::log_frame($logdir, 'load', 1, "Found bad records\n") . FakeNPS::error('Query was cancelled.')) },
    'parser abort, log frame' => sub {
        my ($io, $logdir) = @_;
        $io->send(FakeNPS::parser_abort() . FakeNPS::log_frame($logdir, 'load', 1, "Found bad records\n") . FakeNPS::error('Query was cancelled.'));
    },
    'file request' => sub {
        my ($io, $logdir) = @_;
        # The server asks for a file after the cancel: the drain answers with
        # its version and the 12-byte ERROR frame, and the server ends the load.
        $io->send("l\xff\xff\xff\xff" . pack('N', 0) . "/x/rows.txt\0" . pack('N', 1));
        my $v = $io->read(4);
        $io->send(pack('N', 1) . pack('l>', 65536));
        my $frame = $io->read(12);
        $io->report('drain frame ' . unpack('H*', $v . $frame));
        $io->send(FakeNPS::parser_abort() . FakeNPS::log_frame($logdir, 'load', 1, "x\n") . FakeNPS::error('Query was cancelled.'));
    },
);

for my $case (sort keys %after_cancel) {
    my $base = FakeNPS::load_handler(no_read => 1);
    my $handler = sub {
        my ($sql, $io) = @_;
        return $base->(@_) unless $sql =~ /\AINSERT INTO /;
        my ($logdir) = $sql =~ /LOGDIR '([^']*)'/;
        $io->wait_cancel(10);
        $after_cancel{$case}->($io, $logdir);
    };
    my $f = FakeNPS::start($handler, client => $SEED);
    my $c = $f->{client};
    my @warn;
    my ($ok, $e, $open, $after, $status);
    {
        local $SIG{__WARN__} = sub { push @warn, $_[0] };
        local $SIG{ALRM} = sub { die "timeout\n" };
        Time::HiRes::alarm(0.5);
        $ok = eval { Smart::Wire::Load::load_rows($c, 'ICX_T', [[1]], columns => [['v', 'BIGINT']]); 1 };
        $e = $@;
        Time::HiRes::alarm(0);
        alarm(120);    # the test limit again
        $open = $c->{s} ? 1 : 0;
        $after = eval { $c->query('SELECT 42')->{rows}[0][0] };
        $status = $c->{s} ? $c->transaction_status : 'closed';
    }
    my @rep = $f->finish;
    my @sqls = map { /^sql (.*)/ ? $1 : () } @rep;
    check(!$ok && "$e" =~ /timeout/, "$case: the load fails with the timeout");
    check($open, "$case: the socket stays open after the drain");
    check((grep { $_ eq 'cancel' } @rep) == 1, "$case: one cancel went out");
    check((grep { $_ eq 'ROLLBACK' } @sqls) == 1, "$case: the ROLLBACK reaches the server (sql: @sqls)");
    check(defined $after && $after == 42 && $status eq 'idle', "$case: the connection is usable and idle after the load");
    check(!grep({ /did not end|closing the connection/ } @warn), "$case: no WARNING of a close (" . join(' | ', map { s/\n//gr } @warn) . ')');
    check(!grep({ -e } @work), "$case: no work directory is left");
    if ($case eq 'file request') {
        my ($fr) = map { /^drain frame (.*)/ ? $1 : () } @rep;
        check(($fr // '') eq '00000001' . unpack('H*', "\x00\x00\x00\x02\x00\x02ER\x00\x02OR"),
              "$case: the drain answers the request with its version and the ERROR frame");
    }
}

print $failed ? "$failed checks FAILED\n" : "all checks passed\n";
exit($failed ? 1 : 0);

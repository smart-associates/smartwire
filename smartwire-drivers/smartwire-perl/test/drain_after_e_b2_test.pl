#!/usr/bin/env perl
# Batch B2, DRAIN AFTER 'E' (review of PR #1120, round 3): after the 'E' of a
# failed load, the server can send a parser abort 'x' (type, marker, int32
# field) and a log file 'e' before the 'Z'. The old drain read each frame as
# type, marker, int32 length and body, so a non-zero field of 'x' or the
# directory length of 'e' became a wrong length: the drain hung or lost the
# position. Each case asserts: the load fails with the server text, the
# socket stays open, the next query works, and no WARNING of a close.
# The "byte by byte" case sends the same bytes one at a time.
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
my $failed = 0;
sub check($$) { my ($ok, $msg) = @_; print(($ok ? 'ok' : 'FAILED') . " - $msg\n"); $failed++ unless $ok }
my $SEED = { catalog_nps_version => [11, 2, 1, 10], catalog_identifier_case => 'UPPERCASE' };
my $E = FakeNPS::msg('E', "ERROR:  disk full\0");
my %case = (
    'E e Z'           => [sub { $E . FakeNPS::log_frame($_[0], 'load', 1, "Found bad records\n") . FakeNPS::ready() }, 0],
    'E x(non-zero) Z' => [sub { $E . "x\xff\xff\xff\xff\0\0\0\x07" . FakeNPS::ready() }, 0],
    'E x e Z'         => [sub { $E . "x\xff\xff\xff\xff\0\0\0\x07" . FakeNPS::log_frame($_[0], 'load', 1, "x\n") . FakeNPS::ready() }, 0],
    'E e Z byte by byte' => [sub { $E . FakeNPS::log_frame($_[0], 'load', 1, "Found bad records\n") . FakeNPS::ready() }, 1],
);
for my $name (sort keys %case) {
    my ($build, $slow) = @{ $case{$name} };
    my $base = FakeNPS::load_handler();
    my $h = sub {
        my ($sql, $io) = @_;
        return $base->(@_) unless $sql =~ /\AINSERT INTO .* FROM EXTERNAL '((?:[^']|'')*)'/s;
        my $file = $1;
        my ($ld) = $sql =~ /LOGDIR '([^']*)'/;
        $io->load_file($file);
        my $bytes = $build->($ld);
        if ($slow) { for my $b (split //, $bytes) { $io->send($b); Time::HiRes::sleep(0.002) } }
        else { $io->send($bytes) }
    };
    my $f = FakeNPS::start($h, client => $SEED);
    my $c = $f->{client};
    my @warn;
    my @dbg;
    local $Smart::Wire::Load::LOG = sub { push @dbg, "$_[0] $_[1]" };
    local $SIG{__WARN__} = sub { push @warn, $_[0] };
    local $SIG{ALRM} = sub { die "test timeout: the drain hung\n" };
    alarm 30;
    my $ok = eval { Smart::Wire::Load::load_rows($c, 'ICX_AE', [[1]], columns => [['v', 'BIGINT']]); 1 };
    my $e = $@;
    my $after = eval { $c->query('SELECT 42')->{rows}[0][0] };
    alarm 0;
    my $open = $c->{s} ? 1 : 0;
    $f->finish;
    check(!$ok && "$e" =~ /disk full/, "$name: the load fails with the server text ($e)");
    check($open, "$name: the socket stays open");
    check(defined $after && $after == 42, "$name: the next query works");
    check($name !~ /\be\b/ || (grep { /^debug the drain dropped a server log file of \d+ bytes/ } @dbg) == 1, "$name: a DEBUG line says that the drain dropped the log (@dbg)");
    check(!grep({ /did not end|closing the connection/ } @warn), "$name: no WARNING of a close (@warn)");
}
print $failed ? "$failed checks FAILED\n" : "all checks passed\n";
exit($failed ? 1 : 0);

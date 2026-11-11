#!/usr/bin/env perl
# Regression test for #115: the 'l' and 'e' external-table handlers read a
# server-sent NUL-terminated file name. Without a cap a hostile server makes
# the client buffer bytes until EOF or memory exhaustion. The driver must
# refuse at MAX_EXT_NAME bytes and close the connection.
use strict; use warnings;
use FindBin; use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
my $cap = Smart::Wire::Client::MAX_EXT_NAME();
my $fail = 0;
my %cases = (_ext_load_file => "\0" x 4, _ext_receive_log_file => pack('N', 2) . "/\0");
for my $m (sort keys %cases) {
    my $payload = $cases{$m} . ('A' x ($cap * 8));
    open(my $fh, '<', \$payload) or die;
    my $self = bless { s => $fh }, 'Smart::Wire::Client';
    my $ok = eval { $self->$m; 1 };
    my $err = $@;
    # The payload is 8 x the cap with no NUL: a 'longer than' error (not
    # 'closed mid-message') proves the reader stopped before EOF.
    if (!$ok && $err =~ /longer than/ && !defined $self->{s}) {
        print "ok $m: refused at the cap, connection closed\n";
    } else { print STDERR "FAILED: $m: ", ($ok ? 'returned' : $err), "\n"; $fail++ }
}
my $p = ('B' x ($cap - 1)) . "\0";
open(my $fh, '<', \$p) or die;
my $n = (bless { s => $fh }, 'Smart::Wire::Client')->_read_ext_cname;
if (length($n) == $cap - 1) { print "ok: name of MAX_EXT_NAME-1 bytes accepted\n" }
else { print STDERR "FAILED: boundary\n"; $fail++ }
exit($fail ? 1 : 0);

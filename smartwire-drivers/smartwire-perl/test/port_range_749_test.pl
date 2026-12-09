#!/usr/bin/env perl
# Test for #749: a port outside 1 to 65535 (or not a whole number) must be
# refused before any network I/O. Before the fix, 70000 was dialled as 4464.
#
# Offline: a forked loopback listener counts connections through a pipe.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI;
use IO::Socket::INET;
use IO::Select;

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }

# 4464 is where 70000 wraps (70000 - 65536). Use it when it is free.
my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 4464,
                               Listen => 5, ReuseAddr => 1)
      || IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                               Listen => 5, ReuseAddr => 1) or die $!;
my $port = $ls->sockport;
pipe(my $r, my $w) or die $!;
my $acceptor = fork // die $!;
if (!$acceptor) {
    close $r; $w->autoflush(1);
    local $SIG{ALRM} = sub { exit 0 }; alarm 60;
    while (my $c = $ls->accept) { print {$w} "dial\n"; syswrite($c, 'X'); close $c }
    exit 0;
}
close $w; close $ls;
my $sel = IO::Select->new($r);
sub dials { my $n = 0; while ($sel->can_read(0.2)) { my $l = <$r>; last unless defined $l; $n++ } return $n }
sub try_port {
    my ($p) = @_;
    local $SIG{ALRM} = sub { die "no answer within 5 s\n" };
    alarm 5;
    my $c = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $p,
        database => 'D', user => 'u', password => 'p') };
    my $err = $@; alarm 0;
    return ($c, $err);
}

for my $p (70000, 65536, 0, -1, 'abc', '1.5', '', ' ', '4464x', 1234567) {
    my ($c, $err) = try_port($p);
    check(!dials(), "port '$p' was NOT refused before I/O");
    check(!$c && $err =~ /port must be an integer from 1 to 65535 \(got '\Q$p\E'\)/,
          "port '$p' must be refused with the range message, got: $err");
}
print "ok #749 an invalid port is refused before any I/O\n";

{   # the DBI DSN reaches the same check
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;database=D;port=70000;security_level=0",
                           'u', 'p', { RaiseError => 0, PrintError => 0 });
    check(!dials(), 'DBI: port=70000 must open no connection');
    check(!$dbh && ($DBI::errstr // '') =~ /port must be an integer/, 'DBI: port=70000 refused: ' . ($DBI::errstr // ''));
    print "ok #749 DBI port=70000 is refused before any I/O\n";
}

{   # control: a valid port (also as a string with blanks) passes the check and dials
    for my $p ($port, "$port", " $port ") {
        my (undef, $err) = try_port($p);
        check(dials() == 1 && $err =~ /version negotiation/, "port '$p' must pass the check and dial: $err");
    }
    print "ok #749 control: a valid port passes the check\n";
}

kill 'TERM', $acceptor; waitpid($acceptor, 0);
exit($fail ? 1 : 0);

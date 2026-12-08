#!/usr/bin/env perl
# Test for #238: a security_level outside 0 to 3 (negative, too large, not a
# whole number) must be refused before any network I/O. Before the fix the
# driver sent it to the server: -1 went out as 4294967295 and 4 reached the
# server, which answered with an error frame.
#
# Offline: a forked loopback listener accepts each connection, reports it
# through a pipe, and answers with a bad version byte. So a connect that is
# not refused ends at once ("version negotiation"), and the test fails fast
# with a clear message instead of a hang.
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

my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                               Listen => 5, ReuseAddr => 1) or die $!;
my $port = $ls->sockport;
pipe(my $r, my $w) or die $!;
my $acceptor = fork // die $!;
if (!$acceptor) {
    close $r;
    $w->autoflush(1);
    local $SIG{ALRM} = sub { exit 0 }; alarm 60;
    while (my $c = $ls->accept) { print {$w} "dial\n"; syswrite($c, 'X'); close $c }
    exit 0;
}
close $w; close $ls;
my $sel = IO::Select->new($r);
sub dials {    # the number of connections the listener saw since the last call
    my $n = 0;
    while ($sel->can_read(0.2)) { my $l = <$r>; last unless defined $l; $n++ }
    return $n;
}
sub try_level {
    my ($lvl) = @_;
    local $SIG{ALRM} = sub { die "no answer within 5 s\n" };
    alarm 5;
    my $c = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
        database => 'D', user => 'u', password => 'p', security_level => $lvl) };
    my $err = $@;
    alarm 0;
    return ($c, $err);
}

for my $lvl (-1, 4, 9, '-0', 'abc', '2x', '1.5', '', ' ') {
    my ($c, $err) = try_level($lvl);
    my $n = dials();
    check(!$n, "security_level '$lvl' was NOT refused before I/O: the driver opened $n connection(s) ($err)");
    check(!$c && $err =~ /security_level must be 0, 1, 2 or 3 \(got '\Q$lvl\E'\)/,
          "security_level '$lvl' must be refused with the range message, got: $err");
}
print "ok #238 an invalid security_level is refused before any I/O\n";

{   # the DBI DSN reaches the same check
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D;security_level=-1",
                           'u', 'p', { RaiseError => 0, PrintError => 0 });
    check(!dials(), 'DBI: security_level=-1 must open no connection');
    check(!$dbh && ($DBI::errstr // '') =~ /security_level must be/, 'DBI: security_level=-1 must be refused: ' . ($DBI::errstr // ''));
    print "ok #238 DBI security_level=-1 is refused before any I/O\n";
}

{   # control: valid values (also with blanks, from a DSN) pass the check and dial
    for my $lvl (0, 1, '2', ' 3 ', undef) {
        my (undef, $err) = try_level($lvl);
        my $d = defined $lvl ? "'$lvl'" : 'undef';
        check(dials() == 1 && $err =~ /version negotiation/, "security_level $d must pass the check and dial: $err");
    }
    print "ok #238 control: 0 to 3 and undef pass the check\n";
}

kill 'TERM', $acceptor; waitpid($acceptor, 0);
exit($fail ? 1 : 0);

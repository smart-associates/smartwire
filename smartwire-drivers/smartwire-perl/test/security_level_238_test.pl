#!/usr/bin/env perl
# Test for #238: a security_level outside 0 to 3 (negative, too large, not a
# whole number) must be refused before any network I/O. Before the fix the
# driver sent it to the server: -1 went out as 4294967295 and 4 reached the
# server, which answered with an error frame.
#
# Offline: a loopback listener that no test connects to on purpose. After each
# refused connect, the listener must have no connection waiting.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use DBI;
use IO::Socket::INET;
use IO::Select;

my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; return if $ok; $fail++; warn "FAILED: $msg\n" }

my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0,
                               Listen => 5, ReuseAddr => 1) or die $!;
my $port = $ls->sockport;
my $sel = IO::Select->new($ls);
sub no_dial {    # true when nobody connected; accepts and drops one that did
    return 1 unless $sel->can_read(0.3);
    my $c = $ls->accept; close $c if $c;
    return 0;
}

for my $lvl (-1, 4, 9, '-0', 'abc', '2x', '1.5', '', ' ') {
    local $SIG{ALRM} = sub { die "timeout\n" };
    alarm 5;
    my $c = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
        database => 'D', user => 'u', password => 'p', security_level => $lvl) };
    my $err = $@;
    alarm 0;
    check(!$c && $err =~ /security_level must be 0, 1, 2 or 3 \(got '\Q$lvl\E'\)/,
          "security_level '$lvl' must be refused: $err");
    check(no_dial(), "security_level '$lvl': no connection may be opened");
}
print "ok #238 an invalid security_level is refused before any I/O\n";

{   # the DBI DSN reaches the same check
    my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D;security_level=-1",
                           'u', 'p', { RaiseError => 0, PrintError => 0 });
    check(!$dbh && ($DBI::errstr // '') =~ /security_level must be/, 'DBI: security_level=-1 must be refused: ' . ($DBI::errstr // ''));
    check(no_dial(), 'DBI: no connection may be opened');
    print "ok #238 DBI security_level=-1 is refused before any I/O\n";
}

{   # control: valid values (also with blanks, from a DSN) reach the network
    for my $lvl (0, 1, '2', ' 3 ', undef) {
        my $pid = fork // die $!;
        if (!$pid) {    # answer the version byte with garbage so connect ends
            my $c = $ls->accept; syswrite($c, 'Q'); sleep 1; exit 0;
        }
        my $err = eval { Smart::Wire::Client->connect(host => '127.0.0.1', port => $port,
            database => 'D', user => 'u', password => 'p', security_level => $lvl); '' } // $@;
        waitpid($pid, 0);
        my $d = defined $lvl ? "'$lvl'" : 'undef';
        check($err =~ /version negotiation/, "security_level $d must pass the check and dial: $err");
    }
    print "ok #238 control: 0 to 3 and undef pass the check\n";
}

exit($fail ? 1 : 0);

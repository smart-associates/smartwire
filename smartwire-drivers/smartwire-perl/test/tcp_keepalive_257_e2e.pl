#!/usr/bin/env perl
# Live #257 (Perl part): the connected socket has keepalive 60/15/4 by default.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=.. SMARTWIRE_TEST_PASSWORD=..
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use Socket qw(:DEFAULT IPPROTO_TCP);

my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($user, $pass) = @ENV{qw(SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
my $db = $ENV{SMARTWIRE_TEST_DB} // 'SWTEST';
unless (@hosts && defined $user && defined $pass) { print "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"; exit 2 }
my $fail = 0;
sub check { my ($ok, $m) = @_; return if $ok; $fail++; print "FAILED: $m\n" }
sub opt { unpack('i', getsockopt($_[0]{s}, $_[1], $_[2])) }
for my $host (@hosts) {
    my %a = (host => $host, port => 5480, database => $db, user => $user, password => $pass);
    my $c = Smart::Wire::Client->connect(%a);
    my @got = (opt($c, SOL_SOCKET, SO_KEEPALIVE) ? 'on' : 'off', opt($c, IPPROTO_TCP, Socket::TCP_KEEPIDLE()),
               opt($c, IPPROTO_TCP, Socket::TCP_KEEPINTVL()), opt($c, IPPROTO_TCP, Socket::TCP_KEEPCNT()));
    check("@got" eq 'on 60 15 4', "default keepalive: @got");
    check($c->query('SELECT 1 AS n')->{rows}[0][0] == 1, 'the connection works');
    $c->disconnect;
    my $o = Smart::Wire::Client->connect(%a, tcp_keepalive => 0);
    check(opt($o, SOL_SOCKET, SO_KEEPALIVE) == 0, 'tcp_keepalive => 0 is off');
    $o->disconnect;
    print "default keepalive: @got\n";
}
print $fail ? "$fail failure(s)\n" : "[OK] tcp_keepalive_257_e2e\n";
exit($fail ? 1 : 0);

#!/usr/bin/env perl
# Test for #635: for one query or do of a text with several statements, the
# row count is the TOTAL of its INSERT, UPDATE and DELETE statements (owner
# rule, as the Go driver). A text with none of them keeps the last count
# (-1: a SELECT or DDL statement has no count). Before, last_update_count was
# the count of the LAST statement that had one, so "insert 3; update 2" gave 2.
#
# Offline: a forked loopback fake appliance answers each text with the frames
# that the live NPS 7.2 and 11.2 send (a tag per statement, one 'Z' at the end).
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use IO::Socket::INET;

$| = 1;
my $fail = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "  ok   $msg\n"; return } $fail++; warn "FAILED: $msg\n" }
sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub sel {
    my $v = shift;
    return msg('T', pack('n', 1) . "A\0" . pack('l> n l> C', 25, -1, -1, 0))
         . msg('D', "\x80" . pack('l>', 4 + length $v) . $v) . msg('C', "SELECT 1\0");
}
my %script = (
    'ins; upd; sel' => msg('C', "INSERT 0 3\0") . msg('C', "UPDATE 2\0") . sel('1'),
    'del; ins'      => msg('C', "DELETE 4\0") . msg('C', "INSERT 0 1\0"),
    'ddl; sel'      => msg('C', "CREATE TABLE\0") . sel('5'),
    'upd'           => msg('C', "UPDATE 2\0"),
    'ins; err'      => msg('C', "INSERT 0 1\0") . msg('E', "ERROR:  Divide by 0\n\0"),
);

my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1) or die $!;
my $port = $ls->sockport;
my $pid = fork // die $!;
if (!$pid) {
    local $SIG{ALRM} = sub { exit 1 }; alarm 60;
    my $n;
    while (1) {    # one child for each connection (the Client and the DBI one)
        $n = $ls->accept or exit 1;
        my $kid = fork // exit 1;
        last unless $kid;
        close $n;
    }
    my $rd = sub { my $k = shift; my $b = '';
        while (length $b < $k) { my $g = sysread($n, $b, $k - length $b, length $b); return undef unless $g } $b };
    while (1) {
        my $h = $rd->(4) // exit 1;
        my $p = $rd->(unpack('N', $h) - 4) // exit 1;
        last if unpack('n', $p) == 1000;
        syswrite($n, 'N');
    }
    syswrite($n, 'R' . pack('N', 0) . msg('K', pack('l> l>', 7, 9)) . msg('Z'));
    my $buf = '';
    while (1) {
        my $g = sysread($n, $buf, 65536, length $buf);
        last unless $g;
        while ($buf =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
            my $sql = $2; substr($buf, 0, length($1) + length($2) + 1, '');
            my $a = $sql =~ /^set /i ? msg('C', "SET VARIABLE\0") : ($script{$sql} // msg('E', "ERROR:  unscripted\n\0"));
            syswrite($n, $a . msg('Z'));
        }
    }
    exit 0;
}
close $ls;
my $c = Smart::Wire::Client->connect(host => '127.0.0.1', port => $port, database => 'D', user => 'u', password => 'p');
check($c->do('ins; upd; sel') == 5, 'do: insert 3 + update 2 + select = 5');
check($c->last_update_count == 5, 'last_update_count is the total 5');
check($c->do('del; ins') == 5, 'do: delete 4 + insert 1 = 5');
my $r = $c->query_multi('ins; upd; sel');
check(join(',', map { $_->{update_count} } @$r) eq '3,2,-1', 'query_multi keeps the count of each statement');
$c->query('ddl; sel');
check($c->last_update_count == -1, 'no DML: the last statement count stays (-1)');
check($c->do('ddl; sel') == 0, 'do with no DML gives 0');
check($c->do('upd') == 2, 'one UPDATE keeps its count');
check(!eval { $c->do('ins; err'); 1 } && $@ =~ /Divide by 0/, 'an error in statement 2 raises');
# DBI: do() and execute() of the same texts give the total as well.
use DBI;
my $dbh = DBI->connect("dbi:SmartWire:host=127.0.0.1;port=$port;database=D", 'u', 'p', { RaiseError => 0, PrintError => 0, AutoCommit => 1 });
SKIP: {
    last unless $dbh;
    my $d = $dbh->do('ins; upd; sel'); check(($d // 'undef') eq '5', "DBI do: insert 3 + update 2 + select = 5 (got $d / " . ($dbh->errstr // '') . ')');
    check($dbh->do('ddl; sel') eq '0E0' || $dbh->do('ddl; sel') == 1, 'DBI do: no DML keeps the result row count');
}
$c->disconnect if $c->can('disconnect');
kill 'TERM', $pid; waitpid($pid, 0);
exit($fail ? 1 : 0);

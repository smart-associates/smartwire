#!/usr/bin/env perl
# Offline test for #466 (an unload replaces the file; a relative name
# resolves against local_data_dir), #488 (SET DATESTYLE is refused before the
# send) and #450 (tcp_keepalive values). A fork()ed child plays the appliance.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Socket;
use IO::Handle;
use File::Temp qw(tempdir);
use Smart::Wire::Client;

my $failures = 0;
sub check { my ($ok, $msg) = @_; if ($ok) { print "ok $msg\n" } else { $failures++; warn "FAILED: $msg\n" } }
sub slurp { my $f = shift; open my $h, '<', $f or return undef; binmode $h; local $/; my $d = <$h>; close $h; $d }

sub unload {
    my ($dir, $path) = @_;
    socketpair(my $cli, my $srv, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        close $cli;
        $srv->autoflush(1);
        print {$srv} ("\0" x 26) . pack('N', length($path) + 1) . $path . "\0";
        read($srv, my $ack, 4);
        print {$srv} ("\0" x 4) . pack('NN', 1, 4) . "ROW\n" . pack('N', 3);
        1 while read($srv, my $b, 4096);
        exit 0;
    }
    close $srv;
    # #656: the #466 replace needs unload_overwrite
    my $self = bless { s => $cli, local_data_dir => $dir, unload_overwrite => 1 }, 'Smart::Wire::Client';
    local $SIG{ALRM} = sub { die "TIMEOUT\n" };
    alarm 10;
    my $ok = eval { my $fh = $self->_ext_unload_init; $self->_ext_unload_data($fh); 1 };
    alarm 0;
    close $cli;
    waitpid $pid, 0;
    return $ok ? $self->{ext_refused} : $@;
}

# #466: two unloads into a file with old content leave one row, with and
# without local_data_dir.
for my $with_root (1, 0) {
    my $root = Cwd::realpath(tempdir(CLEANUP => 1));
    my $t = "$root/out.txt";
    open my $h, '>', $t or die; print {$h} "OLD-ROW\n" x 5; close $h;
    my @err = map { unload($with_root ? $root : undef, $t) } 1 .. 2;
    check(!grep(defined, @err) && (slurp($t) // '') eq "ROW\n",
        "#466 unload replaces the file (local_data_dir " . ($with_root ? 'set' : 'unset') . ')');
}
{
    my $root = Cwd::realpath(tempdir(CLEANUP => 1));
    my $err = unload($root, 'rel466.txt');
    check(!defined $err && (slurp("$root/rel466.txt") // '') eq "ROW\n",
        '#466 a relative name resolves against local_data_dir ' . ($err // ''));
    unlink 'rel466.txt';
}

# #488: detection, and the refusal before any byte is sent.
for my $sql ("SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'", "  /* c */ Set  DateStyle = ISO",
             'select 1; SET DATESTYLE TO SQL', "SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german") {
    check(Smart::Wire::Client::_sets_datestyle($sql), "#488 detected: $sql");
}
for my $sql ("select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1", "SET TIME ZONE 'UTC'",
             'select datestyle from t', 'select 1 as "x;set datestyle"', 'SHOW DATESTYLE') {
    check(!Smart::Wire::Client::_sets_datestyle($sql), "#488 not refused: $sql");
}
{
    socketpair(my $cli, my $srv, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die;
    my $self = bless { s => $cli }, 'Smart::Wire::Client';
    my $ok = eval { $self->query("SET DATESTYLE TO 'GERMAN'"); 1 };
    my $err = $@;
    close $cli;
    my $got = '';
    1 while read($srv, my $b, 4096) and $got .= $b;
    check(!$ok && $err =~ /DATESTYLE/ && $err =~ /#488/ && $got eq '', '#488 query refuses SET DATESTYLE, nothing sent');
}

# #450: tcp_keepalive values.
for my $v (qw(no NO off false 0), ' Off ') {
    my $r = eval { Smart::Wire::Client::_keepalive_options(tcp_keepalive => $v) };
    check(!$@ && !defined $r, "#450 tcp_keepalive='$v' is off");
}
for my $v (qw(yes On TRUE 1)) {
    my $r = eval { Smart::Wire::Client::_keepalive_options(tcp_keepalive => $v) };
    check(!$@ && ref $r, "#450 tcp_keepalive='$v' is on");
}
for my $v ('maybe', '2', '', 'nein') {
    eval { Smart::Wire::Client::_keepalive_options(tcp_keepalive => $v) };
    check($@ =~ /tcp_keepalive/, "#450 tcp_keepalive='$v' refused");
}
exit($failures ? 1 : 0);

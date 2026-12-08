#!/usr/bin/env perl
# Regression test for #44: the server picks the external-table block size.
# 0 or a negative value made the load loop spin for ever (a zero-length read
# never looks like a short block). The driver must refuse 0, negative and
# over-16-MiB values with EXTAB_SOCK_ERROR and must not send file data.
# A fork()ed child plays the appliance over a socketpair, so no appliance is
# needed. A 10 s alarm turns a spin into a failure.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Socket;
use IO::Handle;
use File::Temp qw(tempfile);
use Smart::Wire::Client;

my $failures = 0;
sub check { my ($ok, $msg) = @_; return if $ok; $failures++; warn "FAILED: $msg\n" }

my ($fh, $file) = tempfile(UNLINK => 1);
binmode $fh;
print {$fh} 'dummy-data';
close $fh;

# Run one load conversation. Returns ($error_text_or_undef, $frame_the_server_got).
sub run_load {
    my ($block_size) = @_;
    socketpair(my $cli, my $srv, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        close $cli;
        $srv->autoflush(1);
        # 'l' was already consumed by query(): pad, name, NUL, host version
        print {$srv} pack('N', 0) . $file . "\0" . pack('N', 1);
        read($srv, my $ver, 4);
        print {$srv} pack('N', 1) . pack('l>', $block_size);
        # read whatever the client sends until it closes
        my $got = '';
        while (read($srv, my $buf, 4096)) { $got .= $buf }
        open my $out, '>', "$file.got" or die;
        binmode $out;
        print {$out} $got;
        close $out;
        exit 0;
    }
    close $srv;
    my $self = bless { s => $cli }, 'Smart::Wire::Client';
    my $err;
    local $SIG{ALRM} = sub { die "TIMEOUT\n" };
    alarm 10;
    eval { $self->_ext_load_file; 1 } or $err = $@;
    alarm 0;
    if (defined $err && $err eq "TIMEOUT\n") { kill 'KILL', $pid; waitpid $pid, 0; return ($err, '', $self) }
    # #292: a failed load keeps the connection and records the local reason.
    $err //= $self->{load_fail}{msg} if $self->{load_fail};
    $self->{kept_open} = $self->{s} ? 1 : 0;
    close $cli if $self->{s};
    waitpid $pid, 0;
    open my $in, '<', "$file.got" or die;
    binmode $in;
    local $/;
    my $got = <$in> // '';
    close $in;
    unlink "$file.got";
    return ($err, $got, $self);
}

for my $bs (0, -1, 16 * 1024 * 1024 + 1) {
    my ($err, $got, $self) = run_load($bs);
    check(!(defined $err && $err eq "TIMEOUT\n"), "block_size $bs: the driver must not loop");
    check(defined $err && $err =~ /invalid block size/, "block_size $bs: must croak the block size error, got: " . ($err // 'no error'));
        check(index($got, 'dummy-data') < 0, "block_size $bs: no file data sent");
    check($self->{kept_open}, "block_size $bs: the connection stays open (#292)");
    check($got eq "\0\0\0\2\0\2ER\0\2OR", "block_size $bs: the exact 12-byte frame, got " . unpack('H*', $got));
    print "ok block_size $bs refused\n";
}

# Control: a sane block size sends DATA then DONE and returns normally.
{
    my ($err, $got) = run_load(4096);
    check(!defined $err, "control: block_size 4096 must succeed, got: " . ($err // ''));
    check($got eq pack('NN', 1, 10) . 'dummy-data' . pack('N', 3), 'control: DATA then DONE expected');
    print "ok control block_size 4096 sends data\n";
}

if ($failures) { warn "$failures failure(s)\n"; exit 1 }
print "[OK] block_size_test\n";

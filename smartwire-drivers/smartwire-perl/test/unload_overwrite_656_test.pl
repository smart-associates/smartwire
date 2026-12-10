#!/usr/bin/env perl
# Offline test for #656: an unload must not replace an existing client file
# unless unload_overwrite is set. A server-named log file is created
# exclusively and never follows a symlink. With and without local_data_dir.
# A fork()ed child plays the appliance.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Socket;
use IO::Handle;
use Cwd ();
use File::Temp qw(tempdir);
use Smart::Wire::Client;

my $failures = 0;
sub check { my ($ok, $msg) = @_; if ($ok) { print "ok $msg\n" } else { $failures++; warn "FAILED: $msg\n" } }
sub slurp { my $f = shift; open my $h, '<', $f or return undef; binmode $h; local $/; my $d = <$h>; close $h; $d }
sub spew { my ($f, $d) = @_; open my $h, '>', $f or die "$f: $!"; print {$h} $d; close $h }

# Returns the refusal text, or undef when the unload succeeded.
sub unload {
    my ($dir, $path, $overwrite, $data, $timestamp) = @_;
    socketpair(my $cli, my $srv, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        close $cli;
        $srv->autoflush(1);
        print {$srv} ("\0" x 26) . pack('N', length($path) + 1) . $path . "\0";
        read($srv, my $ack, 4);
        print {$srv} ("\0" x 4) . pack('NN', 1, length $data) . $data . pack('N', 3);
        1 while read($srv, my $b, 4096);
        exit 0;
    }
    close $srv;
    my $self = bless { s => $cli, local_data_dir => $dir }, 'Smart::Wire::Client';
    $self->unload_overwrite($overwrite);
    $self->unload_timestamp($timestamp);
    local $SIG{ALRM} = sub { die "TIMEOUT\n" };
    alarm 10;
    my $ok = eval { my $fh = $self->_ext_unload_init; $self->_ext_unload_data($fh); 1 };
    alarm 0;
    close $cli;
    waitpid $pid, 0;
    return $ok ? $self->{ext_refused} : $@;
}

sub recv_log {
    my ($ldd, $dir, $name) = @_;
    my $payload = pack('N', length($dir) + 1) . "$dir\0" . "$name\0" . pack('N', 1)
                . pack('N', 4) . 'EVIL' . pack('N', 0);
    open(my $fh, '<', \$payload) or die;
    my $self = bless { s => $fh, local_data_dir => $ldd, ext_refused => undef }, 'Smart::Wire::Client';
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    my $ok = eval { $self->_ext_receive_log_file; 1 };
    return ($ok, $self->{ext_refused}, "@w");
}

for my $with_root (1, 0) {
    my $root = Cwd::realpath(tempdir(CLEANUP => 1));
    my $tag = $with_root ? 'local_data_dir set' : 'no local_data_dir';
    my $ldd = $with_root ? $root : undef;
    my $t = "$root/keep.txt";
    spew($t, "PRECIOUS\n");
    my $err = unload($ldd, $t, 0, "ROW\n");
    check(defined $err && index($err, $t) >= 0 && $err =~ /unload_overwrite/,
          "$tag: existing file refused (" . ($err // 'no error') . ')');
    check((slurp($t) // '') eq "PRECIOUS\n", "$tag: the existing file keeps its content");
    $err = unload($ldd, $t, 1, "ROW\n");
    check(!defined $err && (slurp($t) // '') eq "ROW\n", "$tag: unload_overwrite(1) replaces " . ($err // ''));
    # With unload_overwrite on, a symlink is still refused.
    spew($t, "BEHIND\n");
    symlink($t, "$root/lnk") or die "symlink: $!";
    $err = unload($ldd, "$root/lnk", 1, "EVIL\n");
    check(defined $err && slurp($t) eq "BEHIND\n", "$tag: unload_overwrite(1) refuses a symlink (" . ($err // 'none') . ')');
    unlink "$root/lnk";
    $err = unload($ldd, "$root/new.txt", 0, "NEW\n");
    check(!defined $err && (slurp("$root/new.txt") // '') eq "NEW\n", "$tag: a new file is created " . ($err // ''));

    # Log files: an existing file and a symlink are left alone; the statement is not failed.
    spew("$root/victim.txt", 'KEEP');
    spew("$root/LE.nzlog", 'OLDLOG');
    symlink("$root/victim.txt", "$root/LS.nzlog") or die "symlink: $!";
    # The log goes to a fresh name (.2), and a WARNING names it.
    my ($ok, $ref, $w) = recv_log($ldd, $root, 'LE');
    check($ok && !defined $ref && index($w, "$root/LE.nzlog.2") >= 0 && slurp("$root/LE.nzlog") eq 'OLDLOG'
          && (slurp("$root/LE.nzlog.2") // '') eq 'EVIL',
          "$tag: an existing log file is kept, the log goes to LE.nzlog.2");
    ($ok, $ref, $w) = recv_log($ldd, $root, 'LS');
    check($ok && !defined $ref && slurp("$root/victim.txt") eq 'KEEP' && index($w, "$root/LS.nzlog.2") >= 0
          && (slurp("$root/LS.nzlog.2") // '') eq 'EVIL',
          "$tag: a log symlink is not followed, the log goes to LS.nzlog.2");
}
# unload_timestamp: a taken name goes to NAME.YYYYMMDD-HHMMSS, then .2;
# overwrite wins when both are on.
for my $with_root (1, 0) {
    my $root = Cwd::realpath(tempdir(CLEANUP => 1));
    my $t = "$root/t.csv";
    spew($t, "OLD\n");
    my $e1 = unload($with_root ? $root : undef, $t, 0, "A\n", 1);
    my $e2 = unload($with_root ? $root : undef, $t, 0, "B\n", 1);
    opendir(my $dh, $root) or die; my @st = grep { /^t\.csv\.\d{8}-\d{6}(\.2)?$/ } readdir $dh; closedir $dh;
    check(!defined $e1 && !defined $e2 && slurp($t) eq "OLD\n" && @st == 2,
          "timestamp (root=$with_root): two stamped files, the taken file is kept (@st)");
    my $e = unload($with_root ? $root : undef, $t, 1, "OW\n", 1);
    check(!defined $e && slurp($t) eq "OW\n", "timestamp (root=$with_root): overwrite wins");
}

# A FIFO at a log name counts as taken: the log goes to NAME.2, with a
# reader and without one; the FIFO gets no byte.
for my $with_root (1, 0) {
    for my $reader (0, 1) {
        my $root = Cwd::realpath(tempdir(CLEANUP => 1));
        require POSIX;
        POSIX::mkfifo("$root/FL.nzlog", 0600) or die "mkfifo: $!";
        my $rd;
        sysopen($rd, "$root/FL.nzlog", Fcntl::O_RDONLY() | POSIX::O_NONBLOCK()) or die if $reader;
        my ($ok, $ref, $w) = recv_log($with_root ? $root : undef, $root, 'FL');
        my $got = '';
        sysread($rd, $got, 16) if $reader;
        check($ok && !defined $ref && (slurp("$root/FL.nzlog.2") // '') eq 'EVIL' && !length($got // ''),
              "FIFO at the log name (root=$with_root, reader=$reader): the log went to .2 ($w)");
        close $rd if $rd;
    }
}

# A FIFO with no reader: refused at once, never a hang.
for my $with_root (1, 0) {
    for my $ow (0, 1) {
        my $root = Cwd::realpath(tempdir(CLEANUP => 1));
        my $fifo = "$root/noreader";
        require POSIX;
        POSIX::mkfifo($fifo, 0600) or die "mkfifo: $!";
        my $err = unload($with_root ? $root : undef, $fifo, $ow, "ROW\n");
        check(defined $err && $err =~ /no reader/,
              "FIFO with no reader refused (root=$with_root, overwrite=$ow) (" . ($err // 'none') . ')');
        unlink $fifo;
    }
}
exit 1 if $failures;
print "unload_overwrite_656_test: all passed\n";

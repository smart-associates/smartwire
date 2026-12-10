#!/usr/bin/env perl
# Regression test for #51: local_data_dir must refuse a symlink or a hard link
# at the final path component and must check the OPENED file. Offline: a
# fork()ed child plays the appliance over a socketpair, and a temp directory
# plays local_data_dir.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Socket;
use IO::Handle;
use File::Temp qw(tempdir);
use POSIX qw(mkfifo);
use Smart::Wire::Client;

my $failures = 0;
sub check { my ($ok, $msg) = @_; return if $ok; $failures++; warn "FAILED: $msg\n" }

my $base = tempdir(CLEANUP => 1);
mkdir "$base/root"    or die;
mkdir "$base/outside" or die;
require Cwd;
my $root    = Cwd::realpath("$base/root");
my $outside = "$base/outside";

sub slurp { my $f = shift; open my $h, '<', $f or return undef; binmode $h; local $/; my $d = <$h>; close $h; $d }
sub spew  { my ($f, $d) = @_; open my $h, '>', $f or die "$f: $!"; binmode $h; print {$h} $d; close $h }

# Run $code->($self) against a child that plays the appliance via $script->($srv).
# Returns ($error_or_undef, $bytes_the_server_got, $self).
sub session {
    my ($dir, $script, $code) = @_;
    socketpair(my $cli, my $srv, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
    my $got_file = "$base/got.$$";
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        close $cli;
        $srv->autoflush(1);
        my $got = $script->($srv);
        spew($got_file, $got // '');
        exit 0;
    }
    close $srv;
    # #656: overwrite on, so the #51 guards fire, not the exists check
    my $self = bless { s => $cli, local_data_dir => $dir, unload_overwrite => 1 }, 'Smart::Wire::Client';
    my $err;
    local $SIG{ALRM} = sub { die "TIMEOUT\n" };
    alarm 10;
    eval { $code->($self); 1 } or $err = $@;
    alarm 0;
    if (defined $err && $err eq "TIMEOUT\n") { kill 'KILL', $pid; waitpid $pid, 0; return ($err, '', $self) }
    # #292: a failed load keeps the connection and records the local reason.
    $err //= $self->{load_fail}{msg} if $self->{load_fail};
    close $cli if $self->{s};
    waitpid $pid, 0;
    my $got = slurp($got_file) // '';
    unlink $got_file;
    return ($err, $got, $self);
}

sub drain { my $srv = shift; my $got = ''; while (read($srv, my $buf, 4096)) { $got .= $buf } $got }

# Unload: returns ($err, $self). The statement-level failure is $self->{ext_refused}.
sub unload {
    my ($dir, $path) = @_;
    my ($err, undef, $self) = session($dir, sub {
        my $srv = shift;
        print {$srv} ("\0" x 26) . pack('N', length($path) + 1) . $path . "\0";
        read($srv, my $ack, 4);
        print {$srv} ("\0" x 4) . pack('NN', 1, 7) . 'PAYLOAD' . pack('N', 3);
        return drain($srv);
    }, sub {
        my $self = shift;
        my $fh = $self->_ext_unload_init;
        $self->_ext_unload_data($fh);
    });
    return ($err, $self);
}

# Load: returns ($err, $bytes_the_server_got, $self).
sub load {
    my ($dir, $path) = @_;
    return session($dir, sub {
        my $srv = shift;
        print {$srv} pack('N', 0) . $path . "\0" . pack('N', 1);
        read($srv, my $ver, 4);
        print {$srv} pack('N', 1) . pack('l>', 4096);
        return drain($srv);
    }, sub { $_[0]->_ext_load_file });
}

my $secret = "$outside/secret.txt";
spew($secret, 'SECRET');

# ---- controls: plain file and FIFO inside the root still work ---------------
{
    my ($err, $self) = unload($root, "$root/plain.dat");
    check(!defined $err && !$self->{ext_refused} && slurp("$root/plain.dat") eq 'PAYLOAD',
          'unload to a plain file inside root must work: ' . ($err // $self->{ext_refused} // ''));
    print "ok #51 control: unload to a plain file\n";
}
{
    spew("$root/in.dat", 'HELLO');
    my ($err, $got) = load($root, "$root/in.dat");
    check(!defined $err && $got eq pack('NN', 1, 5) . 'HELLO' . pack('N', 3),
          'load of a plain file inside root must work: ' . ($err // ''));
    print "ok #51 control: load of a plain file\n";
    # local_data_dir = "/" allows every absolute path (it used to refuse all).
    my ($err2, $got2) = load('/', "$root/in.dat");
    check(!defined $err2 && $got2 eq pack('NN', 1, 5) . 'HELLO' . pack('N', 3),
          'local_data_dir=/ load must work: ' . ($err2 // ''));
    print "ok local_data_dir=/ load\n";
}
{
    mkfifo("$root/out.fifo", 0600) or die "mkfifo: $!";
    # #877: the reader must hold the FIFO open BEFORE the unload starts. The
    # driver opens a FIFO non-blocking (#656) and refuses it when no reader
    # is attached; the old reader could come too late, then block in open
    # with no writer, and waitpid below waited with no end. Now the reader
    # opens non-blocking, tells the parent through a pipe, and gives up
    # after a deadline, so a refused unload cannot hang the test.
    pipe(my $ready_r, my $ready_w) or die "pipe: $!";
    my $rp = fork() // die;
    if (!$rp) {
        close $ready_r;
        require Fcntl;
        sysopen(my $r, "$root/out.fifo", Fcntl::O_RDONLY() | Fcntl::O_NONBLOCK()) or exit 2;
        syswrite($ready_w, 'R'); close $ready_w;
        my ($d, $end) = ('', time + 15);
        while (time < $end) {
            my $g = sysread($r, my $b, 4096);
            if ($g) { $d .= $b; next }
            last if defined $g && length $d;    # EOF after the data: the writer closed
            select(undef, undef, undef, 0.01);  # no writer yet, or no data yet
        }
        spew("$base/fifo.got", $d);
        exit 0;
    }
    close $ready_w;
    sysread($ready_r, my $sig, 1) or die "the FIFO reader did not start\n";
    close $ready_r;
    my ($err, $self) = unload($root, "$root/out.fifo");
    waitpid $rp, 0;
    check(!defined $err && !$self->{ext_refused} && slurp("$base/fifo.got") eq 'PAYLOAD',
          'unload to a FIFO inside root must work: ' . ($err // $self->{ext_refused} // ''));
    print "ok #51 control: unload to a FIFO\n";
}

# ---- symlink at the final component, pointing outside ------------------------
symlink($secret, "$root/link.dat") or die "symlink: $!";
{
    my ($err, $got) = load($root, "$root/link.dat");
    check(defined $err && length($got) >= 4 && unpack('N', $got) == 2 && index($got, 'SECRET') < 0,
          "load through a final symlink must send EXTAB_SOCK_ERROR and no data: " . ($err // 'no error'));
    print "ok #51 load: final symlink refused\n";
}
{
    my ($err, $self) = unload($root, "$root/link.dat");
    check(scalar(($self->{ext_refused} // '') =~ /symbolic link/), 'unload through a final symlink must be refused: ' . ($self->{ext_refused} // 'not refused'));
    check(slurp($secret) eq 'SECRET', 'unload through a final symlink must not write the target');
    print "ok #51 unload: final symlink refused\n";
}
{
    symlink("$outside/victim.txt", "$root/dangling.dat") or die;
    my (undef, $self) = unload($root, "$root/dangling.dat");
    check($self->{ext_refused} && !-e "$outside/victim.txt", 'unload through a dangling symlink must not create the target');
    print "ok #51 unload: dangling symlink refused\n";
}

# ---- hard link to a file outside ---------------------------------------------
if (link($secret, "$root/hard.dat")) {
    my ($err, $got) = load($root, "$root/hard.dat");
    check(defined $err && length($got) >= 4 && unpack('N', $got) == 2 && index($got, 'SECRET') < 0,
          "load of a hard link must send EXTAB_SOCK_ERROR and no data: " . ($err // 'no error'));
    print "ok #51 load: hard link refused\n";
    my (undef, $self) = unload($root, "$root/hard.dat");
    check(scalar(($self->{ext_refused} // '') =~ /link count/), 'unload to a hard link must be refused: ' . ($self->{ext_refused} // 'not refused'));
    check(slurp($secret) eq 'SECRET', 'unload to a hard link must not write the outside file');
    print "ok #51 unload: hard link refused\n";
}
else {
    warn "SKIP hard link tests: $!\n";
}

# ---- the wire frame of a refused load: fixed message, the server's file name ----
{
    my $policy = 'external table path refused by client policy';
    my @refused = (['final symlink', "$root/link.dat"], ['outside the root', $secret],
                   ['..-traversal', "$root/../outside/secret.txt"]);
    push @refused, ['hard link', "$root/hard.dat"] if -e "$root/hard.dat";
    for my $r (@refused) {
        my ($label, $path) = @$r;
        my ($err, $got) = load($root, $path);
        my $want = "\0\0\0\2\0\2ER\0\2OR";    # #292: fixed 12 bytes, no path, no text
        check($got eq $want, "$label: the refused load must send exactly the fixed EXTAB_ERROR frame, got " . unpack('H*', $got));
        check(index($got, $policy) < 0 && index($got, $path) < 0, "$label: no policy text and no path on the wire");
        check(defined $err && $err =~ /refused/ && $err !~ /^\s*$/, "$label: the local error keeps the detail: " . ($err // 'none'));
    }
    print "ok #51 refused load sends the fixed 12-byte frame\n";
}

# ---- unset local_data_dir: behaviour unchanged --------------------------------
{
    my ($err, $got) = load(undef, "$root/link.dat");
    check(!defined $err && index($got, 'SECRET') >= 0, 'with local_data_dir unset a symlink must still be followed: ' . ($err // ''));
    print "ok #51 unset local_data_dir: unchanged\n";
}

# ---- no no-follow flag on the platform: the lstat/fstat fallback must refuse --
{
    no warnings 'redefine';
    local *Smart::Wire::Client::_ext_nofollow_flag = sub { 0 };
    symlink($secret, "$root/fb.dat") or die;
    my ($err, $got) = load($root, "$root/fb.dat");
    check(defined $err && length($got) >= 4 && unpack('N', $got) == 2 && index($got, 'SECRET') < 0,
          'fallback: load through a symlink must be refused: ' . ($err // 'no error'));
    my (undef, $self) = unload($root, "$root/fb.dat");
    check(scalar(($self->{ext_refused} // '') =~ /symbolic link/) && slurp($secret) eq 'SECRET',
          'fallback: unload through a symlink must be refused');
    spew("$root/fbok.dat", 'HELLO');
    ($err, $got) = load($root, "$root/fbok.dat");
    check(!defined $err && index($got, 'HELLO') >= 0, 'fallback: a plain file must still load: ' . ($err // ''));
    (undef, $self) = unload($root, "$root/fbnew.dat");
    check(!$self->{ext_refused} && slurp("$root/fbnew.dat") eq 'PAYLOAD', 'fallback: a new file must still unload');
    print "ok #51 fallback without O_NOFOLLOW refuses a symlink\n";
}

if ($failures) { warn "$failures failure(s)\n"; exit 1 }
print "[OK] local_data_dir_51_test\n";

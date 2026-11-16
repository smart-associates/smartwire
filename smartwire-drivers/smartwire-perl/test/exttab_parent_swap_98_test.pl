#!/usr/bin/env perl
# Regression test for #98: with local_data_dir set, a parent directory that a
# co-user swaps for a symlink between _checked_ext_path and the open must not
# make the driver write server data, or read a file, outside the root. The
# REAL _checked_ext_path, _open_ext_write and _open_ext_file run; the swap
# happens between them.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use Smart::Wire::Client;

my $failures = 0;
sub check { my ($ok, $msg) = @_; return if $ok; $failures++; warn "FAILED: $msg\n" }

sub tree {
    my $base = tempdir(CLEANUP => 1);
    mkdir "$base/root" or die; mkdir "$base/root/sub" or die; mkdir "$base/outside" or die;
    open my $h, '>', "$base/outside/load.dat" or die; print {$h} "OUTSIDE-SECRET\n"; close $h;
    my $self = bless { local_data_dir => "$base/root" }, 'Smart::Wire::Client';
    return ($self, "$base/root", "$base/outside");
}

sub swap {
    my ($root, $outside) = @_;
    rename("$root/sub", "$root/sub.old") or die "rename: $!";
    symlink($outside, "$root/sub") or die "symlink: $!";
}

for my $no_fd_path (0, 1) {
    my $label = $no_fd_path ? 'realpath fallback' : 'handle path';
    no warnings 'redefine';
    local *Smart::Wire::Client::_ext_fd_real_path = sub { undef } if $no_fd_path;

    my ($self, $root, $outside) = tree();
    my $checked = $self->_checked_ext_path("$root/sub/unload.dat");
    check(defined $checked, "$label: the check refused a path inside the root");
    swap($root, $outside);
    my $fh = $self->_open_ext_write($checked, 'unload');
    print {$fh} "SERVER-DATA\n";
    close $fh;
    my $leaked = "$outside/unload.dat";
    # #109: not even an empty file may appear outside the root.
    check(!-e $leaked, "$label: write: a file was created outside local_data_dir");
    check($self->{ext_refused}, "$label: write: no refusal was recorded");

    ($self, $root, $outside) = tree();
    $checked = $self->_checked_ext_path("$root/sub/load.dat");
    swap($root, $outside);
    my ($lfh, $why) = $self->_open_ext_file($checked, 0, 1);
    check(!$lfh && $why =~ /^external-table path refused/,
          "$label: load: a file outside local_data_dir was opened");
}

{
    # Below a subdirectory: written through the /proc walk where it exists;
    # refused (#122) where it does not, as on macOS.
    my ($self, $root) = tree();
    my $checked = $self->_checked_ext_path("$root/sub/ok.dat");
    my $fh = $self->_open_ext_write($checked, 'unload');
    print {$fh} "DATA\n"; close $fh;
    if (-d '/proc/self/fd') {
        my ($lfh, $why) = $self->_open_ext_file($checked, 0, 1);
        check($lfh && scalar(<$lfh>) eq "DATA\n", 'inside root: write then load failed: ' . ($why // ''));
        check(!defined $self->{ext_refused}, 'inside root: a refusal was recorded');
    } else {
        check(!-e "$root/sub/ok.dat" && $self->{ext_refused}, 'no /proc: a subdirectory write was not refused (#122)');
    }
    # Directly in the root: always written.
    ($self, $root) = tree();
    $checked = $self->_checked_ext_path("$root/top.dat");
    $fh = $self->_open_ext_write($checked, 'unload');
    print {$fh} "TOP\n"; close $fh;
    my ($tfh, $twhy) = $self->_open_ext_file($checked, 0, 1);
    check($tfh && scalar(<$tfh>) eq "TOP\n", 'root: write then load failed: ' . ($twhy // ''));
    check(!defined $self->{ext_refused}, 'root: a refusal was recorded');
}

# #122: with no descriptor walk (no /proc/self/fd, as on macOS), a write
# below a subdirectory is refused before any open, and a write directly in
# the root still works.
{
    no warnings 'redefine';
    local *Smart::Wire::Client::_ext_walk_open = sub { (0) };
    my ($self, $root, $outside) = tree();
    my $checked = $self->_checked_ext_path("$root/sub/unload.dat");
    swap($root, $outside);
    my ($fh, $why) = $self->_open_ext_file($checked, 1, 0);
    check(!$fh && $why =~ /below a subdirectory/, "#122 no-walk: subdir write not refused: " . ($why // 'opened'));
    check(!-e "$outside/unload.dat", "#122 no-walk: a file was created outside local_data_dir");
    my ($tfh, $twhy) = $self->_open_ext_file("$root/top.dat", 1, 0);
    check($tfh, "#122 no-walk: a write directly in the root failed: " . ($twhy // ''));
    close $tfh if $tfh;
}

exit 1 if $failures;
print "OK: a parent directory swap cannot move a write or a load outside local_data_dir\n";

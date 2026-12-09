#!/usr/bin/env perl
# Regression test (#520): with local_data_dir set, the server sends the load
# log for its own directory (/tmp). The rows are already committed at that
# time, so a refused log path must not fail the statement. The driver writes
# the log with the same file name inside local_data_dir, or skips it with a
# warning. The file data must never land outside the folder.
use strict; use warnings;
use FindBin; use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;
use File::Temp qw(tempdir);
my $fail = 0;
sub check { my ($ok, $m) = @_; if ($ok) { print "ok $m\n" } else { warn "FAILED: $m\n"; $fail++ } }
sub e_msg { my ($dir, $name, $data) = @_;
    return pack('N', length($dir) + 1) . "$dir\0" . "$name\0" . pack('N', 1)
         . pack('N', length $data) . $data . pack('N', 0) }
sub recv_log {
    my ($ldd, $payload) = @_;
    open(my $fh, '<', \$payload) or die;
    my $self = bless { s => $fh, local_data_dir => $ldd, ext_refused => undef }, 'Smart::Wire::Client';
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    my $ok = eval { $self->_ext_receive_log_file; 1 };
    return ($ok, $@, $self->{ext_refused}, "@w");
}
my $ldd = tempdir(CLEANUP => 1);
my $out = tempdir(CLEANUP => 1);
{   # the server log directory is outside local_data_dir
    my ($ok, $err, $refused, $w) = recv_log($ldd, e_msg($out, 'PL520_T.SWTEST', "log text\n"));
    check($ok, "log receive must not die: $err");
    check(!defined $refused, 'a log path outside local_data_dir must not fail the statement: ' . ($refused // ''));
    check(!-e "$out/PL520_T.SWTEST.nzlog", 'no file may be written outside local_data_dir');
    check(-e "$ldd/PL520_T.SWTEST.nzlog", 'the log must be written inside local_data_dir');
    open my $fh, '<', "$ldd/PL520_T.SWTEST.nzlog"; local $/; my $t = <$fh> // '';
    check($t eq "log text\n", 'the log content is kept');
    check($w =~ /WARNING.*log file.*inside local_data_dir/, "a warning names the new place: $w");
}
{   # a name with a directory part: only the base name is used
    my ($ok, $err, $refused) = recv_log($ldd, e_msg($out, '../../x/PL520_U', "y"));
    check($ok && !defined $refused, 'a name with a path part must not fail the statement');
    check(-e "$ldd/PL520_U.nzlog", 'the log goes to the base name inside local_data_dir');
}
{   # the place inside local_data_dir is a symlink: skip with a warning
    symlink("$out/evil", "$ldd/PL520_V.nzlog") or die $!;
    my ($ok, $err, $refused, $w) = recv_log($ldd, e_msg($out, 'PL520_V', "z"));
    check($ok && !defined $refused, 'a refused log file must not fail the statement');
    check(!-e "$out/evil", 'the symlink must not be followed');
    check($w =~ /WARNING.*log file.*skipped/, "a warning says the log was skipped: $w");
}
{   # the server directory is inside local_data_dir: written there, no warning
    my ($ok, $err, $refused, $w) = recv_log($ldd, e_msg($ldd, 'PL520_W', "w"));
    check($ok && !defined $refused && -e "$ldd/PL520_W.nzlog" && $w eq '', "a log inside local_data_dir is written as before: $w");
}
exit($fail ? 1 : 0);

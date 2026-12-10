#!/usr/bin/env perl
# Offline test for #862: a failed unload removes the file that the driver
# created in this statement (an exclusive create), so that a retry is not
# refused by the #656 no-overwrite rule. The driver removes the file only
# when the name still points at the file that it created. A replace
# (unload_overwrite) keeps the file, and a file from an earlier statement
# that ended without an error stays. A fork()ed child plays the appliance.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Cwd ();
use File::Temp qw(tempdir);
use IO::Socket::INET;
use Smart::Wire::Client;

$| = 1;
my $fail = 0;
sub check { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $fail++; warn "FAILED: $msg\n" }
sub slurp { my $f = shift; open my $h, '<', $f or return undef; binmode $h; local $/; my $d = <$h>; close $h; $d }
sub spew { my ($f, $d) = @_; open my $h, '>', $f or die "$f: $!"; print {$h} $d; close $h }

sub msg { my ($t, $b) = @_; $b //= ''; return $t . "\xff\xff\xff\xff" . pack('N', length $b) . $b }
sub tag { msg('C', "$_[0]\0") }
my $Z = msg('Z');
my $DELIM_ERR = "ERROR:  found delim '|' in a data field, specify escapeChar '\\' option";

sub rd { my ($c, $n) = @_; my $b = '';
    while (length $b < $n) { my $g = sysread($c, $b, $n - length $b, length $b); last unless $g } $b }

# The fake appliance. $plan->{$sql} is a list of steps for that SQL text:
#   ['unload', $path, $data]  the server unloads $data to the client file $path
#   ['swap', $path]           the "server" swaps the file at $path for another
#   ['raw', $bytes]           send bytes as they are
sub fake {
    my ($plan) = @_;
    my $ls = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1) or die $!;
    my $port = $ls->sockport;
    my $pid = fork // die $!;
    if ($pid) { close $ls; return ($port, $pid) }
    local $SIG{ALRM} = sub { exit 0 };
    alarm 30;
    my $c = $ls->accept or exit 0;
    my $buf = rd($c, 8);
    while (1) {
        $buf .= rd($c, 4 - length $buf) if length $buf < 4;
        my $l = unpack('N', $buf);
        my $p = substr($buf, 4) . rd($c, $l - length $buf); $buf = '';
        exit 0 if length($p) < 2;
        last if unpack('n', $p) == 1000;
        syswrite($c, 'N');
    }
    print STDERR "LOGIN DONE\n" if $ENV{T862_DEBUG};
    syswrite($c, 'R' . pack('N', 0) . msg('K', pack('l> l>', 1, 2)) . $Z);
    my $in = '';
    while (1) {
        my $g = sysread($c, $in, 65536, length $in);
        print STDERR "RAW: ", unpack("H*", substr($in, -($g||0))), "\n" if $ENV{T862_DEBUG};
        exit 0 unless $g;
        while ($in =~ /\A(P\xff\xff\xff\xff)(.*?)\0/s) {
            my $sql = $2; substr($in, 0, length($1) + length($2) + 1, '');
            print STDERR "FAKE: $sql\n" if $ENV{T862_DEBUG};
            my $steps = $plan->{$sql};
            if (!$steps) { syswrite($c, tag($sql =~ /^set /i ? 'SET VARIABLE' : $sql) . $Z); next }
            for my $s (@$steps) {
                my ($k, @a) = @$s;
                if ($k eq 'unload') {
                    my ($path, $data) = @a;
                    syswrite($c, 'u' . ("\0" x 30) . pack('N', length($path) + 1) . "$path\0");
                    rd($c, 4);    # the client's ack: the file is open
                    syswrite($c, 'U' . ("\0" x 8) . pack('NN', 1, length $data) . $data . pack('N', 3));
                }
                elsif ($k eq 'swap') {
                    my $path = $a[0];
                    rename($path, "$path.moved") or die "rename: $!";
                    spew($path, "SOMEONE ELSE\n");
                }
                else { syswrite($c, $a[0]) }
            }
        }
    }
}

sub run_sql {
    my ($plan, $sql, %opt) = @_;
    my ($port, $pid) = fake($plan);
    my $cl = Smart::Wire::Client->connect(host => '127.0.0.1', port => $port, database => 'D',
                                          user => 'u', password => 'p', security_level => 1, %opt);
    my @w;
    local $SIG{__WARN__} = sub { push @w, $_[0] };
    my $ok = eval { $cl->query($sql); 1 };
    my $err = $ok ? undef : "$@";
    eval { $cl->disconnect };
    kill 'TERM', $pid; waitpid $pid, 0;
    return ($err, join('', @w));
}

my $dir = Cwd::realpath(tempdir(CLEANUP => 1));
my $FAILS = [ 'raw', msg('E', "$DELIM_ERR\n\0") . $Z ];

{   # 1. The issue: a new file, the server refuses a row after the unload.
    my $f = "$dir/out.csv";
    my ($err) = run_sql({ UNLOAD => [ [ 'unload', $f, '' ], $FAILS ] }, 'UNLOAD',
                        local_data_dir => $dir);
    check(defined $err && index($err, 'found delim') >= 0, 'failed unload: the server error is the error (' . ($err // 'none') . ')');
    check(defined $err && $err !~ /not removed/, 'failed unload: no removal text when the removal works');
    check(!-e $f, 'failed unload: the file that the driver created is removed');
    # 2. The retry with the same name now works.
    ($err) = run_sql({ UNLOAD => [ [ 'unload', $f, "1|a\n" ], [ 'raw', tag('UNLOAD 1') . $Z ] ] },
                     'UNLOAD', local_data_dir => $dir);
    check(!defined $err && (slurp($f) // '') eq "1|a\n", 'retry: the unload writes the file ' . ($err // ''));
    unlink $f;
}

{   # 3. A partial file (data came, then the error) is removed too.
    my $f = "$dir/part.csv";
    my ($err) = run_sql({ UNLOAD => [ [ 'unload', $f, "1|a\n2|b\n" ], $FAILS ] }, 'UNLOAD');
    check(defined $err && !-e $f, 'partial file: removed after the failure');
}

{   # 4. Swapped name: someone puts another file at the name during the
    # statement. The driver must not remove it; it warns, and the error
    # keeps the server text and adds the reason.
    my $f = "$dir/swap.csv";
    my ($err, $w) = run_sql({ UNLOAD => [ [ 'unload', $f, "1|a\n" ], [ 'swap', $f ], $FAILS ] }, 'UNLOAD',
                            local_data_dir => $dir);
    check((slurp($f) // '') eq "SOMEONE ELSE\n", 'swapped name: the other file is not removed');
    check(defined $err && index($err, 'found delim') >= 0 && $err =~ /not removed/,
          'swapped name: the error keeps the server text and says the file was not removed (' . ($err // 'none') . ')');
    check($w =~ /WARNING .*not removed/, 'swapped name: a WARNING is logged');
    unlink $f, "$f.moved";
}

{   # 5. unload_overwrite: the driver replaced a file; it did not create it.
    # It stays, as before.
    my $f = "$dir/over.csv";
    spew($f, "OLD\n");
    my ($err) = run_sql({ UNLOAD => [ [ 'unload', $f, "1|a\n" ], $FAILS ] }, 'UNLOAD', unload_overwrite => 1);
    check(defined $err && -e $f, 'unload_overwrite: the file stays after a failure');
    unlink $f;
}

{   # 6. Two statements in one text: the unload ends with its tag, the
    # next statement fails. The good file stays.
    my $f = "$dir/multi.csv";
    my ($err) = run_sql({ 'UNLOAD; BAD' => [ [ 'unload', $f, "1|a\n" ], [ 'raw', tag('UNLOAD 1') ], $FAILS ] },
                        'UNLOAD; BAD');
    check(defined $err && (slurp($f) // '') eq "1|a\n", 'two statements: the file of the good statement stays');
    unlink $f;
}

{   # 7. unload_timestamp: the name is taken, the unload goes to a new name
    # and then fails. The new file is removed; the old file stays.
    my $f = "$dir/ts.csv";
    spew($f, "KEEP\n");
    my ($err) = run_sql({ UNLOAD => [ [ 'unload', $f, "1|a\n" ], $FAILS ] }, 'UNLOAD', unload_timestamp => 1);
    opendir my $dh, $dir or die; my @ts = grep { /^ts\.csv\./ } readdir $dh; closedir $dh;
    check(defined $err && (slurp($f) // '') eq "KEEP\n" && !@ts,
          'unload_timestamp: the new file is removed, the old file stays (left: ' . join(',', @ts) . ')');
    unlink $f;
}

{   # 8. The #656 refusal of an existing file never removes that file.
    my $f = "$dir/exists.csv";
    spew($f, "PRECIOUS\n");
    my ($err) = run_sql({ UNLOAD => [ [ 'unload', $f, "1|a\n" ], [ 'raw', tag('UNLOAD 1') . $Z ] ] }, 'UNLOAD');
    check(defined $err && (slurp($f) // '') eq "PRECIOUS\n", 'existing file: refused and kept');
    unlink $f;
}

print $fail ? "FAILED: $fail check(s)\n" : "all unload_cleanup_862 checks passed\n";
exit($fail ? 1 : 0);

#!/usr/bin/env perl
# Test for #984 (Kerberos) with the real Perl module GSSAPI and no KDC: an
# empty ticket cache gives the error that says "run kinit", and an error
# status of the GSS library is always an error (the boolean value of a
# GSSAPI::Status object is not enough). CI installs libgssapi-perl for it.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp ();
use Smart::Wire::Kerberos;

my $f = 0;
sub check($$) { my ($ok, $msg) = @_; if ($ok) { print "ok - $msg\n"; return } $f++; warn "FAILED: $msg\n" }

die "this test needs the Perl module GSSAPI (RHEL: perl-GSSAPI; Debian and Ubuntu: libgssapi-perl)\n"
    unless eval { require GSSAPI; 1 };

my $dir = File::Temp->newdir;
# No ticket cache and a minimal Kerberos configuration: no KDC is asked.
local $ENV{KRB5CCNAME} = "FILE:$dir/no-such-cache";
open my $cf, '>', "$dir/krb5.conf" or die $!;
print {$cf} "[libdefaults]\n default_realm = EXAMPLE.TEST\n dns_lookup_kdc = false\n";
close $cf;
local $ENV{KRB5_CONFIG} = "$dir/krb5.conf";

my $ctx = Smart::Wire::Kerberos::GSS->new('nps.example.test');
check(ref $ctx eq 'Smart::Wire::Kerberos::GSS', 'the SPN imports');
my @r = eval { $ctx->step(undef) };
my $e = $@ // '';
check(!@r && length $e, 'the first step with no ticket dies, never returns a token');
check($e =~ /no Kerberos ticket: run kinit/ || $e =~ /^Kerberos /,
    'the error is a Kerberos error: ' . ($e =~ s/ at .*//sr));
check($e !~ /Can't locate object method/, 'the status messages load (GSSAPI::Status)');

# The whole sendauth exchange stops before any byte goes to the server.
my @sent;
my $io = { write => sub { push @sent, $_[0] }, read => sub { die "no read expected\n" } };
my $ok = eval { Smart::Wire::Kerberos::sendauth($io, 'nps.example.test'); 1 };
check(!$ok && !@sent, 'sendauth with no ticket sends nothing');

print $f ? "$f FAILED\n" : "all passed\n";
exit($f ? 1 : 0);

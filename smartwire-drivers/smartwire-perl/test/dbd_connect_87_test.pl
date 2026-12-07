# Regression test (#87): DBD::SmartWire forwards ssl_verify, ssl_root_cert
# and local_data_dir from the DSN or the sw_ attributes to
# Smart::Wire::Client->connect, and refuses an unknown DSN key.
# A stub replaces Client->connect, so no appliance is necessary.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use Smart::Wire::Client;
my (%got, $calls);
{
    no warnings 'redefine';
    *Smart::Wire::Client::connect = sub { my ($c, %o) = @_; %got = %o; $calls++;
        return bless {}, 'Smart::Wire::Client' };
    *Smart::Wire::Client::disconnect = sub { 1 };
}
my $f = 0;
my $dbh = DBI->connect('dbi:SmartWire:host=h;database=D;security_level=3;'
    . 'ssl_verify=full;ssl_root_cert=/x/ca.pem;local_data_dir=/srv/d',
    'u', 'p', { RaiseError => 0, PrintError => 0 });
$f++, warn "FAILED DSN connect: $DBI::errstr\n" unless $dbh;
for (['ssl_verify', 'full'], ['ssl_root_cert', '/x/ca.pem'],
     ['local_data_dir', '/srv/d'], ['security_level', 3], ['database', 'D']) {
    my ($k, $v) = @$_;
    $f++, warn "FAILED DSN $k = " . ($got{$k} // 'undef') . "\n"
        unless defined $got{$k} && $got{$k} eq $v;
}
%got = ();
$dbh = DBI->connect('dbi:SmartWire:host=h;database=D', 'u', 'p',
    { RaiseError => 0, PrintError => 0, sw_ssl_verify => 'ca',
      sw_ssl_root_cert => '/y.pem', sw_local_data_dir => '/srv/e' });
$f++, warn "FAILED attr connect: $DBI::errstr\n" unless $dbh;
for (['ssl_verify', 'ca'], ['ssl_root_cert', '/y.pem'], ['local_data_dir', '/srv/e']) {
    my ($k, $v) = @$_;
    $f++, warn "FAILED attr $k = " . ($got{$k} // 'undef') . "\n"
        unless defined $got{$k} && $got{$k} eq $v;
}
$calls = 0;
$dbh = DBI->connect('dbi:SmartWire:host=h;database=D;ssl_verfy=full', 'u', 'p',
    { RaiseError => 0, PrintError => 0 });
$f++, warn "FAILED unknown DSN key accepted\n" if $dbh || $calls;
$f++, warn "FAILED error text: $DBI::errstr\n" unless ($DBI::errstr // '') =~ /unknown DSN key 'ssl_verfy'/;
# #134: require_forward_secrecy comes from the DSN or the sw_ attribute
%got = ();
$dbh = DBI->connect('dbi:SmartWire:host=h;database=D;require_forward_secrecy=1', 'u', 'p',
    { RaiseError => 0, PrintError => 0 });
$f++, warn "FAILED DSN require_forward_secrecy\n"
    unless $dbh && ($got{require_forward_secrecy} // '') eq '1';
%got = ();
$dbh = DBI->connect('dbi:SmartWire:host=h;database=D', 'u', 'p',
    { RaiseError => 0, PrintError => 0, sw_require_forward_secrecy => 1 });
$f++, warn "FAILED attr require_forward_secrecy\n"
    unless $dbh && ($got{require_forward_secrecy} // '') eq '1';
# prepare counts placeholders with the #80 lexer
$dbh = DBI->connect('dbi:SmartWire:host=h;database=D', 'u', 'p', { PrintError => 0 });
my $sth = $dbh->prepare(qq{SELECT "o'brien" FROM t -- it's ?\nWHERE a = '?' AND b = ?});
$f++, warn "FAILED NUM_OF_PARAMS\n" unless $sth && $sth->{NUM_OF_PARAMS} == 1;
exit 1 if $f;
print "[OK] dbd_connect_87_test\n";

package Smart::Wire::Kerberos;

# Kerberos login for Smart::Wire::Client (#984).
#
# NPS chooses the Kerberos exchange from the client type that the driver
# announces. This driver announces ODBC (2), and NPS then asks for code 2
# (AUTH_REQ_KRB5): the legacy krb5_sendauth exchange. Code 7 (AUTH_REQ_GSS)
# is the PostgreSQL-style GSS token exchange; it is here too, so that an
# appliance that offers it gives a clear result. This is the exchange of the
# Python driver (smartwire/kerberos.py) and the C driver, in Perl.
#
# The GSS calls go through the CPAN module GSSAPI (RHEL: perl-GSSAPI,
# Debian and Ubuntu: libgssapi-perl). The driver loads it only when the
# caller asks for Kerberos, so a password login still needs only core Perl.
#
# Security rules (Kerberos is a risk class):
# - The server must prove its identity: the GSS context must complete with
#   the mutual flag. Any other end is an error, never a login.
# - No token, ticket or key goes to a log or an error text.
# - Every failure dies. There is no fall back to a password.

use strict;
use warnings;
use Carp ();

our $VERSION = '0.2.11';

# The GSS backend class. A test replaces it with a fake class that has the
# same methods: new($spn_host) and step($token_in) giving
# ($token_out, $complete, $flags).
our $BACKEND = 'Smart::Wire::Kerberos::GSS';

use constant {
    GSS_C_MUTUAL_FLAG     => 2,
    AUTH_REQ_OK           => 0,
    AUTH_REQ_GSS_CONTINUE => 8,
    MAX_FIELD             => 1 << 20,
    KRB5_OID              => "\x2a\x86\x48\x86\xf7\x12\x01\x02\x02",
};

# ---- the legacy krb5_sendauth exchange (code 2) -------------------------------
# $io has two code references: write($bytes) sends raw bytes and flushes;
# read($n) gives exactly $n bytes or dies. Each int32 length in this
# exchange counts only the bytes after it (the normal NPS frame counts its
# own 4 bytes too), so the exchange writes raw bytes.
sub sendauth {
    my ($io, $host) = @_;
    my $ctx = $BACKEND->new($host);
    my ($token) = $ctx->step(undef);
    my $ap_req = strip_gss($token);
    # Two fields, each with its NUL inside the counted length (19 and 8),
    # as MIT krb5_sendauth sends them.
    $io->{write}->(_lp("KRB5_SENDAUTH_V1.0\0") . _lp("netezza\0"));
    # One ack byte (0 = accepted) comes before the server reads the AP-REQ.
    my $ack = ord $io->{read}->(1);
    Carp::croak(sprintf('Kerberos: the server refused the sendauth handshake (ack byte 0x%02x); '
        . 'the appliance may not have Kerberos enabled', $ack)) if $ack != 0;
    $io->{write}->(_lp($ap_req));
    my $status = unpack('l>', $io->{read}->(4));
    Carp::croak("Kerberos: the appliance refused the AP-REQ (status $status); the ticket is "
        . "for the wrong service principal, or the appliance keytab does not match the KDC")
        if $status != 0;
    my $ap_rep = _read_lp($io);
    Carp::croak(sprintf('Kerberos: expected a bare AP-REP (tag 0x6f), got %d bytes that start '
        . 'with 0x%02x', length $ap_rep, length $ap_rep ? ord $ap_rep : 0))
        unless length $ap_rep && ord($ap_rep) == 0x6f;
    # #42: only a verified AP-REP authenticates the server. A rogue server
    # can send any bytes with the tag 0x6f.
    my (undef, $complete, $flags) = $ctx->step(wrap_gss($ap_rep));
    require_mutual($complete, $flags, 'the sendauth AP-REP');
    return 1;
}

# ---- the GSS token exchange (code 7) -------------------------------------------
# $io also has send_framed($token) (the normal NPS frame) and read_i32().
# The exchange ends at the server's AUTH_OK, which it reads itself.
sub gss {
    my ($io, $host) = @_;
    my $ctx = $BACKEND->new($host);
    my ($token, $complete, $flags) = $ctx->step(undef);
    $io->{send_framed}->($token);
    while (1) {
        my $tag = $io->{read}->(1);
        Carp::croak("Kerberos: GSS exchange: expected 'R', got " . sprintf('0x%02x', ord $tag))
            unless $tag eq 'R';
        my $code = $io->{read_i32}->();
        if ($code == AUTH_REQ_OK) {
            # #42: AUTH_OK counts only after a complete, mutual context.
            # NPS 7.2 and 11.2 send AUTH_OK with no server token on this
            # path (measured for #107), so it fails here on purpose.
            require_mutual($complete, $flags, 'the GSS exchange');
            return 1;
        }
        Carp::croak("Kerberos: GSS exchange: unexpected authentication code $code (expected 8 or 0)")
            unless $code == AUTH_REQ_GSS_CONTINUE;
        my $in = _read_lp($io);
        ($token, $complete, $flags) = $ctx->step($in);
        $io->{send_framed}->($token) if defined $token && length $token;
    }
}

sub require_mutual {
    my ($complete, $flags, $what) = @_;
    return 1 if $complete && (($flags // 0) & GSS_C_MUTUAL_FLAG);
    Carp::croak(sprintf('Kerberos: %s did not complete mutual authentication (context '
        . 'complete=%s, flags=0x%x); the server is not authenticated', $what,
        $complete ? 'true' : 'false', $flags // 0));
}

sub _lp { return pack('N', length $_[0]) . $_[0] }

sub _read_lp {
    my $io = shift;
    my $n = unpack('l>', $io->{read}->(4));
    Carp::croak("Kerberos: implausible field length $n from the server")
        if $n < 0 || $n > MAX_FIELD;
    return $n ? $io->{read}->($n) : '';
}

# ---- GSS token surgery --------------------------------------------------------
# gss_init_sec_context gives an InitialContextToken:
#   0x60 <len> 0x06 <oid len> <mech OID> <2-byte token id> <AP-REQ>
# krb5_sendauth sends the bare AP-REQ. The BER lengths are parsed (short and
# long form); the AP-REQ tag check proves that the parse is right.
sub _asn1_len {
    my ($buf, $pos) = @_;
    Carp::croak('Kerberos: truncated GSS token') if $pos >= length $buf;
    my $first = ord substr($buf, $pos++, 1);
    return ($first, $pos) unless $first & 0x80;
    my $count = $first & 0x7f;
    Carp::croak('Kerberos: bad GSS token length')
        if $count == 0 || $count > 4 || $pos + $count > length $buf;
    my $len = 0;
    $len = ($len << 8) | ord substr($buf, $pos++, 1) for 1 .. $count;
    return ($len, $pos);
}

sub strip_gss {
    my $token = shift // '';
    Carp::croak(sprintf('Kerberos: the GSS token starts with 0x%02x, expected 0x60 '
        . '(InitialContextToken)', length $token ? ord $token : 0))
        unless length($token) >= 2 && ord($token) == 0x60;
    my (undef, $pos) = _asn1_len($token, 1);
    Carp::croak('Kerberos: the GSS token has no mech OID')
        unless $pos < length $token && ord(substr($token, $pos, 1)) == 0x06;
    my $oidlen;
    ($oidlen, $pos) = _asn1_len($token, $pos + 1);
    Carp::croak('Kerberos: truncated GSS token') if $pos + $oidlen + 2 >= length $token;
    $pos += $oidlen + 2;    # the mech OID, then the 2-byte token id
    my $tag = ord substr($token, $pos, 1);
    Carp::croak(sprintf('Kerberos: the stripped token starts with 0x%02x, not the AP-REQ tag '
        . '0x6e', $tag)) unless $tag == 0x6e;
    return substr($token, $pos);
}

# The server's bare AP-REP in a GSS token, so that gss_init_sec_context can
# complete the mutual authentication.
sub wrap_gss {
    my $ap_rep = shift;
    my $inner = "\x06" . chr(length KRB5_OID) . KRB5_OID . "\x02\x00" . $ap_rep;
    my $n = length $inner;
    my $len = $n < 0x80 ? chr($n) : $n <= 0xff ? "\x81" . chr($n) : "\x82" . pack('n', $n);
    return "\x60" . $len . $inner;
}

# ---- the GSSAPI backend ---------------------------------------------------------
package Smart::Wire::Kerberos::GSS;

my $LOADED;
sub _load {
    return 1 if $LOADED;
    # GSSAPI.pm does not load GSSAPI::Status, whose message methods _fail
    # needs (measured with GSSAPI 0.28: "Can't locate object method"). The
    # same cause makes the status object true for a failure; see _error.
    my $ok = eval { require GSSAPI; require GSSAPI::Status; 1 };
    unless ($ok) {
        (my $why = $@ // '') =~ s/ at .*//s;
        $why =~ s/\s+\z//;
        Carp::croak('Kerberos login needs the Perl module GSSAPI, which could not be loaded '
            . "($why). Install it (RHEL: perl-GSSAPI; Debian and Ubuntu: libgssapi-perl; "
            . 'or GSSAPI from CPAN), or connect with a password.');
    }
    $LOADED = 1;
}

# The SPN is netezza@<host>: the service name that the appliance keytab
# holds. The host must be the name in that keytab, not an IP address.
sub new {
    my ($class, $host) = @_;
    _load();
    my $name;
    my $st = GSSAPI::Name->import($name, "netezza\@$host", GSSAPI::OID::gss_nt_hostbased_service());
    _fail('SPN import', $st) if _error($st);
    return bless { name => $name, ctx => GSSAPI::Context->new }, $class;
}

sub step {
    my ($self, $in) = @_;
    my ($out, $flags);
    my $st = $self->{ctx}->init(GSSAPI::GSS_C_NO_CREDENTIAL(), $self->{name},
        GSSAPI::OID::gss_mech_krb5(), Smart::Wire::Kerberos::GSS_C_MUTUAL_FLAG, 0,
        GSSAPI::GSS_C_NO_CHANNEL_BINDINGS(), $in // '', undef, $out, $flags, undef);
    _fail('context initialisation', $st) if _error($st);
    my $complete = ($st->major & GSSAPI::GSS_S_CONTINUE_NEEDED()) ? 0 : 1;
    return ($out, $complete, $flags // 0);
}

# True when a GSS major status holds an error. The routine and calling
# error fields of the major status decide, as in C. Do not rely on the
# boolean value of the GSSAPI::Status object: its bool overload (!GSS_ERROR
# of the major status) exists only when GSSAPI::Status is loaded. With only
# `require GSSAPI`, the object was true for the failure 0x000d0000 (no such
# service in the KDC), measured with GSSAPI 0.28. The major-status check
# does not depend on the overload.
sub _error {
    my $st = shift;
    return 1 unless ref $st && $st->can('major');
    return ($st->major & 0xffff0000) ? 1 : 0;
}

# The texts of both status chains. The common causes get the step that
# fixes them. The texts hold no token and no key.
sub _fail {
    my ($what, $st) = @_;
    my $g = join '; ', grep { length } $st->generic_message;
    my $m = join '; ', grep { length } $st->specific_message;
    my $hay = "$m $g";
    Carp::croak("no Kerberos ticket: run kinit and retry ($what: $m)")
        if $hay =~ /credentials cache|No credentials|not found in cache|credentials available/;
    Carp::croak("Kerberos ticket expired: run kinit and retry ($what: $m)") if $hay =~ /expired/;
    Carp::croak('Kerberos: the SPN netezza/<host> is not in the KDC. The host must be the '
        . "appliance name as its keytab has it, not an IP address ($what: $m)")
        if $hay =~ /Server not found/;
    Carp::croak("Kerberos: the clock skew between this host and the KDC is too great ($what: $m)")
        if $hay =~ /Clock skew/i;
    Carp::croak("Kerberos $what failed: $g / $m");
}

1;

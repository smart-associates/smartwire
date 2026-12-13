package Smart::Wire::Client;

# The NPS wire protocol in pure Perl: handshake, authentication, query
# channel, dbos tuple decoding, and external tables — over IO::Socket::INET
# (upgraded in place by IO::Socket::SSL when the appliance negotiates TLS).
#
# Ported from Smart Associates' fully-debugged JDBC/Rust/.NET drivers and
# verified live against NPS 7.2 (CP_VERSION 3, MD5 auth) and NPS 11.2
# (CP_VERSION 5, SHA-256 auth). Every framing rule was confirmed by raw wire
# capture — see the program's PROTOCOL.md for the byte-level spec.
#
# Only core modules (+ IO::Socket::SSL for TLS, present on every distro):
# no CPAN build chain required, which matters in the locked-down enterprise
# environments Netezza actually lives in. A Kerberos login (#984) also needs
# the module GSSAPI (a distro package); the driver loads it only then.

use strict;
use warnings;
use File::Spec;          # devnull, for discarding a refused exttab stream
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_APPEND);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes  ();
use Smart::Wire::ErrorRules ();    # #817: SQLSTATE of a server error text
use Digest::MD5  ();
use Digest::SHA  ();
use MIME::Base64 ();
use Math::BigInt ();
use Carp         ();
use Scalar::Util ();

our $VERSION = '0.2.11';

# Seconds the driver waits for the end of a cancelled statement or a failed load (#188, #292).
our $DRAIN_SECONDS = 10;

# #1066 (docs/session-settings.md 9.10.1): the bounds of a held cancel. A
# cancel that reaches NPS after the 'Z' of the statement aborts an open
# transaction, so the driver holds the cancel while the reader still takes
# bytes that are already received. The cancel goes out when a probe read
# finds no byte in $HOLD_PROBE seconds, after $HOLD_MAX_BYTES bytes or
# $HOLD_MAX_READ seconds of reading with no 'Z', or $HOLD_HARD_CAP seconds
# after the cancel moment. $LATE_ERROR_WAIT is the wait for the late 'E' of
# a cancel that crossed the complete answer inside a transaction.
our ($HOLD_PROBE, $HOLD_MAX_BYTES, $HOLD_MAX_READ, $HOLD_HARD_CAP, $LATE_ERROR_WAIT)
    = (0.005, 8 << 20, 1, 30, 0.5);

# ---- HSV2 handshake opcodes / auth codes / the master key -------------------

# #292: the client's whole answer to a load that it cannot finish. NPS reads
# exactly 8 bytes after the int32 status, whatever the int16 lengths in them
# say. A longer frame (status, message, file name) made the server read byte
# 13 as a new command ("FATAL 1:  Socket command type g unknown") and end the
# session. 12 zero bytes and a 10-byte frame made the server wait (live raw
# probes, NPS 11.2). This frame (status 2, int16 2 "ER", int16 2 "OR") gets
# 'x', 'e', 'E' "Transaction rolled back by client" and 'Z', and the session
# stays usable (live, NPS 11.2 and 7.2). The two strings are fixed on purpose:
# no path and no errno text reach the server (#51). The local reason stays in
# the local error.
use constant EXTAB_ERROR_FRAME => "\x00\x00\x00\x02\x00\x02ER\x00\x02OR";

use constant {
    HSV2_CLIENT_BEGIN  => 1,
    HSV2_DB            => 2,
    HSV2_USER          => 3,
    HSV2_REMOTE_PID    => 6,
    HSV2_CLIENT_TYPE   => 8,
    HSV2_PROTOCOL      => 9,
    HSV2_SSL_NEGOTIATE => 11,
    HSV2_SSL_CONNECT   => 12,
    HSV2_64BIT_VARLENA => 17,
    HSV2_CLIENT_DONE   => 1000,
    CP_VERSION_5       => 5,

    # THE MASTER KEY (verified live NPS 7.2 + 11.2): announce as a "blessed"
    # client type and the appliance treats us as trusted on EVERY generation
    # — external tables, describes and decoding all work through one code
    # path. This driver announces ODBC (2); use REMOTESOURCE 'odbc' in SQL.
    CLIENT_TYPE_ODBC   => 2,

    AUTH_REQ_OK        => 0,
    AUTH_REQ_KRB5      => 2,    # legacy krb5_sendauth (#984)
    AUTH_REQ_GSS       => 7,    # GSS token exchange (#984)
    AUTH_REQ_PASSWORD  => 3,
    AUTH_REQ_MD5       => 5,
    AUTH_REQ_SHA256    => 6,

    # external-table block protocol statuses
    EXTAB_SOCK_DATA    => 1,
    EXTAB_SOCK_ERROR   => 2,
    EXTAB_SOCK_DONE    => 3,
    EXT_MAX_BLOCK_SIZE => 16 * 1024 * 1024,   # largest accepted load block (#44)
    # The largest .nzlog of a load (Smart::Wire::Load) that the driver keeps
    # in memory. A larger log is cut, and the load says so with a WARNING.
    LOAD_LOG_MAX       => 64 * 1024 * 1024,
};

# dbos field type codes (the DBOS engine enum, not PG OIDs)
use constant {
    SW_DOUBLE => 2,  SW_INT => 3,   SW_FLOAT => 4,  SW_DATE => 6,
    SW_NUMERIC => 7, SW_TIME => 8,  SW_TIMESTAMP => 9, SW_INTERVAL => 10,
    SW_TIMETZ => 11, SW_BOOL => 12, SW_INT1 => 13,  SW_BINARY => 14,
    SW_CHAR => 15,   SW_VARCHAR => 16, SW_UNKNOWN => 18, SW_INT2 => 19,
    SW_INT8 => 20,   SW_VARFIXEDCHAR => 21, SW_GEOMETRY => 22,
    SW_VARBINARY => 23, SW_NCHAR => 25, SW_NVARCHAR => 26,
    SW_JSON => 30,   SW_JSONB => 31, SW_JSONPATH => 32,
};

# ---- construction / connection ----------------------------------------------

# my $c = Smart::Wire::Client->connect(
#     host => ..., port => 5480, database => ..., user => ..., password => ...,
#     security_level => 0);   # 0 prefer clear, 1 only clear, 2 prefer TLS, 3 only TLS
# Once per PROCESS, not per connection: a pool opening hundreds of connections
# must not bury the log, but the operator must still be told the channel is
# unauthenticated.
my $TLS_WARNED = 0;

sub _warn_unverified_tls_once {
    return if $TLS_WARNED;
    $TLS_WARNED = 1;
    warn "smartwire: WARNING - TLS is encrypting this connection but NOT verifying "
       . "the server certificate, so it is not protected against an active "
       . "man-in-the-middle. Fix: ssl_verify => 'ca' with ssl_root_cert => <pem>, "
       . "pinning the appliance certificate from <data-dir>/security/server-cert.pem.\n";
}

use constant CLIENT_VERSION => 'Release 12.0.5.0';    # #1024: the release that the driver announces

use constant TLS_VERSIONS => 'SSLv23:!SSLv2:!SSLv3:!TLSv1:!TLSv1_1';    # TLS 1.2 and later
use constant TLS_CIPHERS  => 'DEFAULT:AES256-GCM-SHA384:AES128-GCM-SHA256:AES256-SHA256:'
                           . 'AES128-SHA256:AES256-SHA:AES128-SHA@SECLEVEL=1';
use constant TLS_FLOOR_FIX => 'set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart';
# Only a real version refusal names the fix. "wrong version number" and
# "record layer failure" mean the server sent non-TLS bytes after 'S' (a
# plaintext 'E' frame, a proxy, the wrong port), not an old TLS version.
use constant TLS_VERSION_FAILURE =>
    qr/protocol version|unsupported protocol|version too low|no protocols available/i;
use constant TLS_NOT_TLS =>
    qr/wrong version number|record layer failure|packet length too long|http request/i;
use constant TLS_NOT_TLS_TEXT =>
    'the server answered with non-TLS bytes after accepting TLS; check the host and port';

# #134: true when a TLS session with this protocol and OpenSSL cipher name
# has forward secrecy. TLS 1.3 always has it. Below TLS 1.3 only an ephemeral
# (EC)DHE key exchange has it; RSA key exchange (for example AES256-SHA256,
# which NPS 7.2 negotiates) and plain PSK do not.
sub forward_secret {
    my ($protocol, $cipher) = @_;
    return 1 if ($protocol // '') eq 'TLSv1.3';
    return (($cipher // '') =~ /^(?:ECDHE|DHE|EDH)-/) ? 1 : 0;
}

# require_forward_secrecy accepts 1/0, true/false, yes/no, on/off (any case)
# and undef (= false). Any other value is refused, so a misspelt value never
# drops the protection in silence.
sub _bool_option {
    my ($name, $v) = @_;
    return 0 unless defined $v;
    (my $t = lc $v) =~ s/^\s+|\s+$//g;
    return 1 if $t =~ /^(?:1|true|yes|on)$/;
    return 0 if $t =~ /^(?:0|false|no|off|)$/;
    Carp::croak("$name must be 1/0, true/false, yes/no or on/off (got '$v')");
}

use constant FS_NEEDS_TLS =>
    'require_forward_secrecy needs a TLS session, but the server declined TLS '
  . '(or the security level allows cleartext); the connection was closed before '
  . 'authentication.';

# ---- TCP keepalive (#257) -----------------------------------------------------
# NPS sends no signal when a connection dies. SO_KEEPALIVE alone waits for the
# OS default before the first probe (7200 s on Linux and macOS), so a dead peer
# of an idle connection stayed unknown for more than 2 hours. Idle 60 s plus 4
# probes 15 s apart find it in about 2 minutes. The names and defaults are those
# of the Python driver. The bounds are the Linux limits: a larger value would
# fail in setsockopt after the connect.
use constant TCP_KEEPALIVE_OPTIONS => (
    [tcp_keepalive_idle => 60, 32767], [tcp_keepalive_interval => 15, 32767],
    [tcp_keepalive_count => 4, 127]);
use constant MACOS_TCP_KEEPALIVE => 0x10;    # <netinet/tcp.h>

# Check the keepalive options before any network I/O. Returns undef when
# keepalive is off, or [idle, interval, count] when it is on.
sub _keepalive_options {
    my %o = @_;
    # #329: an empty tcp_keepalive= (an unset variable in a DSN) must not turn
    # keepalive off in silence. The numeric options refuse an empty value too.
    Carp::croak("tcp_keepalive must be 1/0, true/false, yes/no or on/off (got '$o{tcp_keepalive}'); no connection was opened")
        if defined $o{tcp_keepalive} && !ref $o{tcp_keepalive} && $o{tcp_keepalive} !~ /\S/;
    my $on = defined $o{tcp_keepalive} ? _bool_option('tcp_keepalive', $o{tcp_keepalive}) : 1;
    my @v;
    for my $d (TCP_KEEPALIVE_OPTIONS) {
        my ($name, $default, $top) = @$d;
        my $x = $o{$name} // $default;
        Carp::croak("$name must be an integer from 1 to $top (got '$x'); no connection was opened")
            unless !ref $x && $x =~ /\A\s*\+?(\d+)\s*\z/ && $1 >= 1 && $1 <= $top;
        push @v, $1 + 0;
    }
    return $on ? \@v : undef;
}

# The numeric value of a Socket constant, or undef where the platform has none.
sub _socket_const {
    my ($name, $sockmod) = @_;
    my $f = $sockmod->can($name) or return undef;
    # Socket on Windows has the name, and the call dies ("Your vendor has not
    # defined Socket macro"). A failed eval gives an empty list in list
    # context, and the caller builds its option list in list context: the
    # values then moved one place, and connect failed with "setsockopt
    # tcp_keepalive_interval: Invalid argument". The scalar keeps one value.
    my $v = eval { $f->() };
    return $v;
}

# Turn keepalive on and set idle (s), interval (s) and probe count on a TCP
# socket. Returns the option names that the platform cannot set; they keep
# the OS default, and a warning names them.
#   Linux: TCP_KEEPIDLE, TCP_KEEPINTVL, TCP_KEEPCNT.
#   macOS: TCP_KEEPALIVE is the idle time (0x10 when Socket lacks the name);
#          TCP_KEEPINTVL and TCP_KEEPCNT.
#   Windows: Perl's Socket module has none of the three, and Perl has no
#   WSAIoctl for SIO_KEEPALIVE_VALS. So only SO_KEEPALIVE is set and the
#   Windows default applies (2 h idle, 1 s interval).
our %KEEPALIVE_WARNED;
sub _set_tcp_keepalive {
    my ($sock, $idle, $interval, $count, $os, $sockmod) = @_;
    $os //= $^O;
    $sockmod //= 'Socket';
    setsockopt($sock, Socket::SOL_SOCKET(), Socket::SO_KEEPALIVE(), 1)
        or Carp::croak("setsockopt SO_KEEPALIVE: $!");
    my $tcp = Socket::IPPROTO_TCP();
    my $idle_opt = _socket_const('TCP_KEEPIDLE', $sockmod);
    $idle_opt = _socket_const('TCP_KEEPALIVE', $sockmod) // MACOS_TCP_KEEPALIVE
        if !defined $idle_opt && $os eq 'darwin';
    my @want = (['tcp_keepalive_idle', $idle_opt, $idle],
                ['tcp_keepalive_interval', _socket_const('TCP_KEEPINTVL', $sockmod), $interval],
                ['tcp_keepalive_count', _socket_const('TCP_KEEPCNT', $sockmod), $count]);
    my @missing;
    for my $w (@want) {
        my ($name, $opt, $v) = @$w;
        if (!defined $opt) { push @missing, $name; next }
        setsockopt($sock, $tcp, $opt, $v) or Carp::croak("setsockopt $name: $!");
    }
    # #329: the platform does not change during a run, so one warning per
    # process is enough. It printed on every connect before.
    if (@missing && !$KEEPALIVE_WARNED{"$os @missing"}++) {
        warn "smartwire: WARNING - TCP keepalive: this platform ($os) cannot set "
           . join(', ', @missing) . "; the OS default applies\n";
    }
    return @missing;
}

# ---- char_varchar_encoding (#951) ---------------------------------------------
# NPS stores CHAR, VARCHAR and VARFIXEDCHAR in one byte per character, and a
# table row carries these bytes unchanged. Most databases use LATIN9. Some
# sites store LATIN1 or raw UTF-8 bytes in them, and a LATIN9 decode then
# gives wrong characters with no sign. The option selects the decode. The
# spellings are the ones that the Python driver accepts; case is ignored.
our %CHAR_VARCHAR_ENCODINGS = (
    'latin9' => 'latin9', 'latin-9' => 'latin9', 'iso-8859-15' => 'latin9',
    'latin1' => 'latin1', 'latin'   => 'latin1', 'iso-8859-1'  => 'latin1',
    'utf8'   => 'utf8',   'utf-8'   => 'utf8',
);

# The canonical name of a char_varchar_encoding value; undef gives latin9.
# An unknown or empty value croaks: a silent fall back to LATIN9 would give
# wrong characters with no sign.
sub _char_varchar_encoding {
    my $v = shift;
    return 'latin9' unless defined $v;
    (my $k = lc $v) =~ s/^\s+|\s+$//g;
    return $CHAR_VARCHAR_ENCODINGS{$k} if !ref $v && $CHAR_VARCHAR_ENCODINGS{$k};
    Carp::croak("invalid char_varchar_encoding '$v'; allowed values: latin9 (default), "
        . 'latin-9, iso-8859-15, latin1, latin, iso-8859-1, utf8, utf-8; no connection was opened');
}

# ---- json_encoding (#1063, docs/session-settings.md 9.11) ---------------------
# NPS 11.2 has no fixed wire encoding for JSON, JSONB and JSONPATH. Measured
# on NPS 11.2 in a LATIN9 database: when every character of a value exists in
# LATIN9, the server sends LATIN9 bytes; otherwise it sends the UTF-8 bytes of
# the whole value. The table path and the text-row path are the same, and
# the wire has no marker. So 'auto' (the default) decodes UTF-8 first and
# LATIN9 when the bytes are not valid UTF-8; it never raises 22021. 'utf8'
# and 'latin9' force one decode.
our %JSON_ENCODINGS = (
    'auto'   => 'auto',
    'utf8'   => 'utf8',   'utf-8'   => 'utf8',
    'latin9' => 'latin9', 'latin-9' => 'latin9', 'iso-8859-15' => 'latin9',
);

# The canonical name of a json_encoding value; undef gives auto. An unknown
# or empty value croaks: a silent default would hide a misspelt option.
sub _json_encoding {
    my $v = shift;
    return 'auto' unless defined $v;
    (my $k = lc $v) =~ s/^\s+|\s+$//g;
    return $JSON_ENCODINGS{$k} if !ref $v && $JSON_ENCODINGS{$k};
    Carp::croak("invalid json_encoding '$v'; allowed values: auto (default), utf8, utf-8, "
        . 'latin9, latin-9, iso-8859-15; no connection was opened');
}

sub connect {
    my ($class, %o) = @_;
    # #951: checked before any I/O, so an unknown value never opens a session.
    my $cv_enc = _char_varchar_encoding($o{char_varchar_encoding});
    my $json_enc = _json_encoding($o{json_encoding});    # #1063: the same
    my $keepalive = _keepalive_options(%o);    # #257: checked before any I/O
    # CATALOG-AND-LOAD.md section 6: on_connect is a code reference. A value
    # that cannot run must fail now, not after the login.
    Carp::croak('on_connect must be a code reference; nothing was sent')
        if defined $o{on_connect} && ref $o{on_connect} ne 'CODE';
    my $require_fs = _bool_option('require_forward_secrecy', $o{require_forward_secrecy});
    # #984: Kerberos login from the ticket cache of the caller (KRB5CCNAME).
    # It is an explicit choice: without it a server that asks for Kerberos
    # gets an error, never a silent ticket login in place of the password.
    my $kerberos = _bool_option('kerberos', $o{kerberos});
    my $lvl = $o{security_level} // 0;
    # #238: the level goes on the wire as an unsigned 32-bit number, so -1
    # went out as 4294967295 and 4 reached the server, which answered with an
    # error frame. Refuse a value outside 0 to 3 here, before any I/O.
    Carp::croak("security_level must be 0, 1, 2 or 3 (got '$lvl')")
        unless $lvl =~ /\A\s*([0-3])\s*\z/;
    $lvl = $1 + 0;
    # #749: an unchecked port reached the OS wrapped (70000 became 4464), so
    # the login went to another service. An undefined port means the default;
    # any other value must be a whole number from 1 to 65535. Refuse it here,
    # before any I/O.
    my $port = 5480;
    if (defined $o{port}) {
        Carp::croak("port must be an integer from 1 to 65535 (got '$o{port}'); nothing was sent")
            unless $o{port} =~ /\A\s*([0-9]{1,6})\s*\z/ && $1 >= 1 && $1 <= 65535;
        $port = $1 + 0;
    }
    if ($require_fs) {
        # #134: the option needs TLS. Level 1 (only unsecured) never asks for
        # it: refuse before any I/O. Level 0 asks for TLS like level 2.
        Carp::croak(FS_NEEDS_TLS) if $lvl == 1;
        $lvl = 2 if $lvl == 0;
    }
    # #752: a certificate check (ssl_verify ca/full or ssl_root_cert) needs a
    # TLS session. Level 1 never asks for TLS, so the two options contradict
    # each other: refuse before any I/O. Before, the server answered 'N' and
    # the error blamed an on-path attacker. Level 0 asks for TLS like level 2,
    # or the server answers 'N' to level 0 even when it offers TLS.
    {
        my $vm = lc($o{ssl_verify} // 'none');
        $vm =~ s/^\s+|\s+$//g;
        if ($vm ne 'none' || defined $o{ssl_root_cert}) {
            Carp::croak("ssl_verify or ssl_root_cert needs TLS, but security_level=1 allows only "
                . "cleartext; use security_level 2 or 3, or remove the certificate setting. "
                . "No connection was opened.") if $lvl == 1;
            $lvl = 2 if $lvl == 0;
        }
    }
    # #816 (owner decision 2026-12-09): the no-data limit of the drain after
    # an early end of a stream. Default 60 s; it restarts at each message.
    my $drain_timeout = 60;
    if (defined $o{drain_timeout}) {
        Carp::croak("drain_timeout must be a number of seconds above 0 (got '$o{drain_timeout}'); "
            . 'nothing was sent')
            unless $o{drain_timeout} =~ /\A\s*([0-9]+(?:\.[0-9]+)?)\s*\z/ && $1 > 0;
        $drain_timeout = $1 + 0;
    }
    my $self = bless {
        drain_timeout => $drain_timeout,
        char_varchar_encoding => $cv_enc,    # #951
        json_encoding => $json_enc,          # #1063
        host     => $o{host},
        database => $o{database},
        user     => $o{user},
        last_update_count => -1,
        dbos     => undef,
        # GH #5: confine external-table local file I/O to this directory. undef
        # (the default) leaves behaviour unchanged. Honest threat model: the path
        # arrives in the appliance's external-table handshake, echoed from the
        # caller's OWN DATAOBJECT clause, so under the normal trust model it is not
        # attacker-controlled and this is NOT a live vulnerability. It is
        # defence-in-depth against a COMPROMISED OR SPOOFED appliance -- a real
        # scenario precisely because certificate verification is off by default,
        # which lets a man-in-the-middle choose these paths.
        local_data_dir => $o{local_data_dir},
        unload_overwrite => $o{unload_overwrite} ? 1 : 0,   # #656
        unload_timestamp => $o{unload_timestamp} ? 1 : 0,   # #656
        ext_refused    => undef,
        port           => $port,
        rbuf => '', rpos => 0,     # read buffer (#188)
        busy => 0, running => 0,   # statement state (#188)
    }, $class;

    my $sock = IO::Socket::INET->new(
        PeerAddr => $o{host},
        PeerPort => $port,
        Proto    => 'tcp',
    ) or Carp::croak("connect $o{host}: $!");
    $sock->sockopt(Socket::TCP_NODELAY(), 1);
    # #257: a dead peer of an idle connection is found by keepalive probes.
    _set_tcp_keepalive($sock, @$keepalive) if $keepalive;
    binmode $sock;
    $self->{s} = $sock;
    # #188: the cancel request dials the connected peer address, not a new
    # DNS lookup (no deadline; round-robin DNS can reach another server).
    @$self{qw(peer_ip peer_port)} = ($sock->peerhost, $sock->peerport);

    # 1. version negotiation: propose 6, walk down on 'M' + ASCII digit
    my $version = 6;
    $self->_send(pack('nn', HSV2_CLIENT_BEGIN, $version));
    my $hs_version;
    while (1) {
        my $r = $self->_byte;
        if    ($r eq 'N') { $hs_version = $version; last }
        elsif ($r eq 'M') {
            $version = ord($self->_byte) - ord('0');
            $self->_send(pack('nn', HSV2_CLIENT_BEGIN, $version));
        }
        else { Carp::croak("version negotiation: byte " . sprintf('0x%02x', ord $r)) }
    }

    # 2. database (string payloads are NUL-terminated)
    $self->_send(pack('n', HSV2_DB) . $o{database} . "\0");
    $self->_expect_n('send_database');

    # 3. secure session: 'S' = server will do TLS (send SSL_CONNECT then
    # upgrade the socket in place); 'N' = proceed in the clear.
    $self->_send(pack('nN', HSV2_SSL_NEGOTIATE, $lvl));
    my $sec = $self->_byte;
    if ($sec eq 'S') {
        $self->_send(pack('nN', HSV2_SSL_CONNECT, 0));
        require IO::Socket::SSL;
        # Certificate verification (GH #3) is controlled by ssl_verify /
        # ssl_root_cert and is OFF by default. That default is COMPATIBILITY,
        # not preference: appliances ship certificates no trust store contains
        # and which are, in the field, long expired, so verifying by default
        # would break every working security_level 2/3 connection the moment
        # someone upgraded this driver. Unverified TLS gives confidentiality
        # against a passive observer but NO protection against an active
        # man-in-the-middle, so it warns once per process.
        #
        # #179: TLS 1.2 is the floor and the OpenSSL security level is 1,
        # never 0. The static-RSA AES suites stay in the list: NPS 7.2
        # negotiates AES256-SHA256. A rack that offers only TLS 1.0 is refused
        # with the fix. The security level governs PARAMETER STRENGTH, not
        # whether the certificate is checked.
        my $mode = lc($o{ssl_verify} // 'none');
        $mode =~ s/^\s+|\s+$//g;
        my $root = $o{ssl_root_cert};
        # Naming a certificate to trust and then not verifying against it is
        # never what anyone means, so a root cert on its own implies 'ca'.
        $mode = 'ca' if $mode eq 'none' && defined $root;
        Carp::croak(
            "ssl_verify must be none, ca or full (got '" . ($o{ssl_verify} // '') . "'). "
          . "Use 'ca' with ssl_root_cert for a self-signed appliance certificate; "
          . "'full' also checks the hostname and cannot pass against a stock "
          . "appliance certificate.")
            unless $mode =~ /^(none|ca|full)$/;

        my %ssl = (SSL_version => TLS_VERSIONS, SSL_cipher_list => TLS_CIPHERS);
        if ($mode eq 'none') {
            $ssl{SSL_verify_mode} = IO::Socket::SSL::SSL_VERIFY_NONE();
            _warn_unverified_tls_once();
        }
        else {
            $ssl{SSL_verify_mode} = IO::Socket::SSL::SSL_VERIFY_PEER();
            # Hostname checking is 'full' only: a stock appliance certificate
            # has no subjectAltName, so demanding it in 'ca' would make the
            # workable mode unusable.
            $ssl{SSL_verifycn_scheme} = $mode eq 'full' ? 'http' : 'none';
            $ssl{SSL_verifycn_name}   = $o{host} if $mode eq 'full';
            if (defined $root) {
                $ssl{SSL_ca_file} = $root;
                # Treat the pinned certificate as a trust ANCHOR in its own
                # right. Appliance certificates are not necessarily self-signed
                # (one measured is a leaf CN=PSPL issued by CN=NTZA, sent with
                # no intermediate), so without this the chain cannot be built to
                # anything trusted and pinning what the appliance actually
                # presented fails. Same reason the C/Rust ports set
                # X509_V_FLAG_PARTIAL_CHAIN.
                $ssl{SSL_verify_callback} = undef;
            }
        }
        unless (IO::Socket::SSL->start_SSL($self->{s}, %ssl)) {
            my $err = IO::Socket::SSL::errstr();
            Carp::croak("TLS handshake failed: " . TLS_NOT_TLS_TEXT . " ($err).")
                if $err =~ TLS_NOT_TLS;
            Carp::croak("TLS handshake failed: the server offers no TLS 1.2 or later ($err). "
                . "This driver needs TLS 1.2: on the appliance, " . TLS_FLOOR_FIX . '.')
                if $err =~ TLS_VERSION_FAILURE;
            Carp::croak("TLS handshake failed: $err") if $mode eq 'none';
            Carp::croak(
                "TLS certificate verification failed for $o{host} (ssl_verify=$mode): $err. "
              . "Appliances ship certificates that no system trust store contains — pass "
              . "ssl_root_cert pointing at the appliance certificate (copy it from "
              . "<data-dir>/security/server-cert.pem). A stock appliance certificate has no "
              . "subjectAltName and is long expired, so neither ca nor full can pass against "
              . "one until it is rotated.");
        }
        # #134: read the negotiated protocol and cipher before the first
        # HSV2 user frame, so a refusal sends no user name, password or
        # Kerberos token. get_sslversion gives 'TLSv1_2'; show 'TLSv1.2'.
        (my $proto = $self->{s}->get_sslversion // '') =~ tr/_/./;
        my $cipher = $self->{s}->get_cipher // '';
        unless (forward_secret($proto, $cipher)) {
            if ($require_fs) {
                $self->{s}->close(SSL_fast_shutdown => 1);
                delete $self->{s};
                Carp::croak("TLS session has no forward secrecy (protocol $proto, cipher $cipher); "
                  . "require_forward_secrecy refuses it, so the connection was closed before "
                  . "authentication.");
            }
            warn "smartwire: WARNING - TLS session without forward secrecy ($proto $cipher): "
               . "a recorded session can be decrypted later with the server's RSA key; "
               . "set require_forward_secrecy to refuse such sessions\n";
        }
    }
    elsif ($sec eq 'N') {
        if ($require_fs) {    # (#134) cleartext has no forward secrecy
            my $s = delete $self->{s};
            shutdown($s, 2);
            close $s;
            Carp::croak(FS_NEEDS_TLS);
        }
        # The answer byte is CLEARTEXT: an on-path attacker can flip 'S' to
        # 'N' and strip the TLS the caller demanded. Level 3 = "only secured".
        Carp::croak("server (or an on-path attacker) refused TLS ('N') but "
              . "security_level 3 requires a secured session; refusing to "
              . "continue in cleartext") if $lvl >= 3;
        # Certificate verification requested is also a TLS requirement (#63).
        my $vmode = lc($o{ssl_verify} // 'none');
        $vmode =~ s/^\s+|\s+$//g;
        Carp::croak("server (or an on-path attacker) refused TLS ('N') but "
              . "certificate verification was requested (ssl_verify=$vmode"
              . (defined $o{ssl_root_cert} ? ", ssl_root_cert set" : "")
              . "); refusing to continue in cleartext")
            if $vmode ne 'none' || defined $o{ssl_root_cert};
    }
    else {
        Carp::croak("secure_session: byte " . sprintf('0x%02x', ord $sec) . " (security_level $lvl)");
    }

    # 4. HSV2 handshake
    $self->_send(pack('n', HSV2_USER) . $o{user} . "\0");
    $self->_expect_n('USER');
    $self->_send(pack('nnn', HSV2_PROTOCOL, 3, 5));
    $self->_expect_n('PROTOCOL');
    $self->_send(pack('nN', HSV2_REMOTE_PID, $$));
    $self->_expect_n('REMOTE_PID');
    $self->_send(pack('nn', HSV2_CLIENT_TYPE, CLIENT_TYPE_ODBC));
    $self->_expect_n('CLIENT_TYPE');
    if ($hs_version == CP_VERSION_5) {
        $self->_send(pack('nn', HSV2_64BIT_VARLENA, 1));
        $self->_expect_n('64BIT_VARLENA');
    }
    $self->_send(pack('n', HSV2_CLIENT_DONE) . "\0");    # no ack follows

    # 5. authenticate: 'R' + int32 code; MD5/SHA-256 of salt||password,
    # base64 with trailing '=' stripped.
    my $t = $self->_byte;
    $t = $self->_byte if $t eq 'N';
    # #273: a refusal can come in place of the authentication request.
    Carp::croak('authentication failed: ' . $self->_handshake_error_text) if $t eq 'E';
    Carp::croak("auth: expected 'R' got '$t'") unless $t eq 'R';
    my $code = unpack('N', $self->_read(4));
    if ($kerberos) {
        # #984 (#42): with kerberos the server must prove its identity in a
        # Kerberos exchange. A bare AUTH_OK or a password request proves
        # nothing, and the driver has no password to fall back to.
        Carp::croak('kerberos was requested but the server sent AUTH_OK with no Kerberos '
            . 'exchange; the server is not authenticated, so the driver refuses to continue')
            if $code == AUTH_REQ_OK;
        Carp::croak("kerberos was requested but the server offered authentication code $code "
            . "(not Kerberos 5); the user '$o{user}' is not Kerberos-mapped on this appliance")
            unless $code == AUTH_REQ_KRB5 || $code == AUTH_REQ_GSS;
        require Smart::Wire::Kerberos;
        my $s = $self->{s};
        my %io = (
            write => sub {
                local $SIG{PIPE} = 'IGNORE';
                (print {$s} $_[0]) && $s->flush or Carp::croak("Kerberos: write: $!");
            },
            read        => sub { $self->_read($_[0]) },
            read_i32    => sub { $self->_i32 },
            send_framed => sub { $self->_send($_[0]) },
        );
        # The SPN host is krb_host when given, else host: the name in the
        # appliance keytab, never an IP address.
        my $spn_host = $o{krb_host} // $o{host};
        if ($code == AUTH_REQ_KRB5) { Smart::Wire::Kerberos::sendauth(\%io, $spn_host) }
        else                        { Smart::Wire::Kerberos::gss(\%io, $spn_host) }
    }
    elsif ($code == AUTH_REQ_PASSWORD) {
        $self->_send($o{password} . "\0");
    }
    elsif ($code == AUTH_REQ_MD5 || $code == AUTH_REQ_SHA256) {
        my $salt   = $self->_read(2);
        my $digest = $code == AUTH_REQ_MD5
            ? Digest::MD5::md5($salt . $o{password})
            : Digest::SHA::sha256($salt . $o{password});
        (my $b64 = MIME::Base64::encode_base64($digest, '')) =~ s/=+$//;
        $self->_send($b64 . "\0");
    }
    elsif ($code == 1 || $code == AUTH_REQ_KRB5 || $code == AUTH_REQ_GSS) {
        # #753, #984: NPS asks for Kerberos for a Kerberos-mapped user, and
        # also for a user that does not exist. Name both causes, so that a
        # mistyped user name does not send the caller to Kerberos only.
        Carp::croak("the server asks for Kerberos login for this user (authentication code "
            . "$code). NPS sends this code also when the user name does not exist: check the "
            . 'user name, or connect with kerberos => 1 (DSN key kerberos=1) to use Kerberos');
    }
    elsif ($code != AUTH_REQ_OK) {
        Carp::croak("unsupported auth code $code");
    }
    # consume the auth response stream up to ReadyForQuery
    while (1) {
        my $r = $self->_byte;
        $self->_read(8) if $r !~ /[RNE]/;
        if    ($r eq 'R') { $self->_read(4) }
        elsif ($r eq 'K') {    # BackendKeyData: the key of the cancel request (#188)
            @{$self}{qw(backend_pid backend_key)} = unpack('l> l>', $self->_read(8));
        }
        elsif ($r eq 'Z') { last }
        elsif ($r eq 'E') {
            Carp::croak('authentication failed: ' . $self->_handshake_error_text);
        }
    }

    # 6. session bootstrap: UTF-8 for frontend-computed text (dbos tuples
    # keep the stored encoding — see decode paths) + ISO dates.
    # #1024 (owner decision): announce the client release first. NPS 11.2
    # returns JSON, JSONB and JSONPATH natively only to a client of release
    # 11.2 or later; with no CLIENT_VERSION, SELECT * on such a column
    # fails. NPS 7.2 accepts the statement.
    $self->query("SET CLIENT_VERSION = '" . CLIENT_VERSION . "'");
    $self->query("set nz_encoding to 'utf8'");
    {
        # #488: the only DateStyle statement the driver itself may send.
        local $self->{datestyle_own} = 1;
        # #984 (as JDBC #281): the same round trip measures the typmod
        # header. NPS adds a header to the length of CHAR and VARCHAR and to
        # the precision and scale of NUMERIC in the row descriptor: 16 on
        # NPS 11.2, 12 on NPS 7.2. A VARCHAR(1) column gives the header of
        # THIS server. DBI PRECISION and SCALE need it.
        my $all = eval {
            $self->_query("set DateStyle to 'ISO'; SELECT CAST('' AS VARCHAR(1)) AS SW_TYPMOD_PROBE");
        };
        if (!$all) {
            my $e = $@;
            # The server refused the text but answered: the session is in
            # step, so the probe must not cost the connection. Send SET
            # DateStyle alone, as before; a broken link fails here as before.
            die $e unless $self->{s} && $self->{server_error};
            warn "smartwire: WARNING - the typmod probe failed; DBI PRECISION and SCALE are "
               . 'undef (not known) for this session: ' . _strip_at($e) . "\n";
            $self->query("set DateStyle to 'ISO'");
        }
        $self->{typmod_header} = _typmod_header_of($all);
    }
    $self->_run_on_connect($o{on_connect}) if $o{on_connect};
    return $self;
}

# CATALOG-AND-LOAD.md section 6: on_connect => sub { my ($client) = @_; ... }
# runs after the login and the session setup, before connect returns. When it
# dies, the connection closes and the error goes to the caller. A callback
# that leaves a transaction open is an error too: the caller would get a
# connection that is not in its start state.
sub _run_on_connect {
    my ($self, $code) = @_;
    my $ok = eval { $code->($self); 1 };
    my $err = $@;
    if ($ok && $self->{s} && $self->transaction_status ne 'idle') {
        $err = 'on_connect left a transaction open: commit or roll back in the callback' . "\n";
        $ok = 0;
    }
    return if $ok;
    eval { $self->disconnect; 1 } or warn "smartwire: WARNING - closing the connection after a failed on_connect: $@";
    die $err;
}

# #984: the typmod header from the probe results (a VARCHAR(1) column):
# typmod - 1, or undef when the probe gave no usable value. Then DBI
# PRECISION and SCALE are undef ("not known"), never a guess.
sub _typmod_header_of {
    my $all = shift;
    return undef unless ref $all eq 'ARRAY';
    my ($res) = grep { $_->{columns} } @$all;
    return undef unless $res && @{ $res->{columns} } == 1;
    my $m = $res->{columns}[0]{typmod};
    return undef unless defined $m;
    my $h = $m - 1;
    return $h >= 0 && $h <= 64 ? $h : undef;
}

# #984: the typmod header of this session, or undef when not known.
sub typmod_header { $_[0]{typmod_header} }

# disconnect while a statement runs (#188, F2 addendum 4): this driver has no
# other thread, so this is a call from a signal handler (an alarm). Closing
# under the running query restarts an NPS 7.2 system, so disconnect sends the
# cancel request and query() closes the connection when the statement has
# ended.
sub disconnect {
    my $self = shift;
    # #816: a streamed result is open and no read runs now: end it with the
    # cancel and drain rules first, never close mid-answer (#188).
    if ((my $st = $self->{stream}) && !$self->{reading} && $self->{s}) {
        eval { $st->finish; 1 }
            or warn "smartwire: WARNING - early end of a streamed result failed: $@";
        $st->{closed_early} = 1;    # the next fetch fails, never a normal end
    }
    if ($self->{running} && $self->{s}) {
        $self->{close_pending} = 1;
        # #1066: no cancel after the complete answer; see cancel().
        $self->_cancel_or_hold if defined $self->{backend_pid} && $self->{busy};
        return 1;
    }
    # #1066: _close_quietly sends a held cancel before the close, and
    # records an open transaction (#237).
    $self->_close_quietly;
    1;
}

# #237: true when the connection closed while a transaction was open. The
# server then rolled that transaction back, so nothing of it is committed.
sub closed_in_transaction { $_[0]{closed_in_tx} ? 1 : 0 }
sub last_update_count { $_[0]{last_update_count} }

# CATALOG-AND-LOAD.md section 6: the command tag of the last statement that
# completed in the last query of this connection, for example 'INSERT 0 5'
# or 'SELECT', or undef. NPS sends the tag after the rows. When a later
# statement of a text fails, the value keeps the tag of the last statement
# that completed before it. When the first statement fails, it is undef.
sub status_message { $_[0]{status_message} }

# ---- low-level reads/writes (message envelope is BIG-endian) ----------------

sub _send {
    my ($self, $payload) = @_;
    local $SIG{PIPE} = 'IGNORE';    # a closed peer gives EPIPE, not a dead process
    # wire = [int32 totalLen][payload]; totalLen counts its own 4 bytes
    my $msg = pack('N', length($payload) + 4) . $payload;
    my $s = $self->{s};
    print {$s} $msg or Carp::croak("write: $!");
    $s->flush;
}

# Reads go through a buffer (#188). sysread appends to it in place, and the
# driver moves the read position with single statements, so a die from a
# signal handler (the usual alarm timeout) never loses a byte. 'resync' is
# the buffer offset of the next message boundary, or undef where the stream
# position is not known (an external-table exchange).
sub _fill {
    my ($self, $n) = @_;
    # PERF: the bytes are almost always in the buffer already (one read of
    # 64 KB holds hundreds of rows), so answer that case first.
    return if defined $self->{rbuf} && defined $self->{rpos}
        && length($self->{rbuf}) - $self->{rpos} >= $n;
    $self->{rbuf} //= '';
    $self->{rpos} //= 0;
    while (length($self->{rbuf}) - $self->{rpos} < $n) {
        if ($self->{rpos} > 65536) {    # compact, all in ONE list assignment
            ($self->{rbuf}, $self->{rpos}, $self->{resync}) = (
                substr($self->{rbuf}, $self->{rpos}), 0,
                defined $self->{resync} ? $self->{resync} - $self->{rpos} : undef);
        }
        my $want = $n - (length($self->{rbuf}) - $self->{rpos});
        my $fd = fileno $self->{s};
        # #857: sysread asks for at least 64 KB. sysread returns what has
        # arrived, so a small message does not wait for more. The old request
        # of only the missing bytes made three reads (and, in a drain, three
        # select calls) for each row: a drain of 100,000 rows took 17 s on an
        # idle host. Bytes past the message stay in the buffer for the next
        # read, as in _fill_until. Only for sysread: the buffered read() of
        # the other path waits until it has ALL the bytes it asks for.
        my $ask = defined $fd && $fd >= 0 && $want < 65536 ? 65536 : $want;
        # #1066: a cancel is held. Take the bytes that are already received
        # with probe reads; the cancel goes out at the first miss or bound.
        if ($self->{hold} && defined $fd && $fd >= 0) {
            next if $self->_hold_read;
            $self->{link_lost} = 1;    # EOF or a socket error
            Carp::croak(length($self->{rbuf}) == $self->{rpos}
                ? 'connection closed by server' : 'connection closed mid-message');
        }
        $self->_load_guard_wait if $self->{load_guard} && defined $fd && $fd >= 0;
        $self->_deadline_wait if $self->{wait_idle} && defined $fd && $fd >= 0;
        my $got = defined $fd && $fd >= 0
            ? $self->{s}->sysread($self->{rbuf}, $ask, length $self->{rbuf})
            : read($self->{s}, $self->{rbuf}, $want, length $self->{rbuf});    # in-memory handle (tests)
        next if !defined $got && $!{EINTR};    # a signal handler returned (cancel)
        unless ($got) {
            $self->{link_lost} = 1;    # #256: EOF or a socket error
            Carp::croak(length($self->{rbuf}) == $self->{rpos}
                ? 'connection closed by server' : 'connection closed mid-message');
        }
    }
}
# #292: the guard of the wait for the server's answer to a failed load. The
# server can wait for more frame bytes (probes E and I of issue #292) and a
# cancel alone does not end that wait: the server sent 'E' but no 'Z'. So wait
# for readable data in steps; at half of $DRAIN_SECONDS send a cancel, at the
# full deadline send another, then close the connection and raise (#188: never
# close without a cancel first, NPS 7.2 restarts).
sub _load_guard_wait {
    my $self = shift;
    my $g = $self->{load_guard};
    my $s = $self->{s};
    my $sel = IO::Select->new($s);
    while (1) {
        return if ($s->can('pending') ? $s->pending : 0);
        my $now = Time::HiRes::time();
        my $next = $g->{sent_half} ? $g->{full} : $g->{half};
        my $left = $next - $now;
        if ($left > 0) {
            return if $sel->can_read($left);
            next;
        }
        $self->_send_cancel if defined $self->{backend_pid};
        if (!$g->{sent_half}) { $g->{sent_half} = 1; next }
        my $lf = delete $self->{load_fail};
        delete $self->{load_guard};
        warn "smartwire: WARNING - external table load: no answer from the server after two "
           . "cancels in $DRAIN_SECONDS s; closing the connection\n";
        $self->_close_quietly;
        Carp::croak(($lf ? "external table load failed: $lf->{msg} (file '$lf->{name}'); " : '')
            . "the server did not end the failed load within $DRAIN_SECONDS s after two "
            . 'cancels, so the connection is closed');
    }
}
# #816: the grace time of an early stream finish. The wait for socket data
# itself wakes at the deadline, so a silent server cannot hold finish for
# longer than $DRAIN_SECONDS. Only silence counts: while rows flow, the
# drain goes on (wait_idle: seconds with no data).
sub _deadline_wait {
    my $self = shift;
    my $s = $self->{s};
    my $sel = IO::Select->new($s);
    my $limit = Time::HiRes::time() + $self->{wait_idle};
    while (1) {
        return if ($s->can('pending') ? $s->pending : 0);
        my $left = $limit - Time::HiRes::time();
        if ($left > 0) {
            return if $sel->can_read($left);
            next;    # a signal: check the clock again
        }
        $self->{deadline_hit} = 1;
        Carp::croak("the server sent nothing for $self->{wait_idle} s");
    }
}
sub _take {
    my ($self, $n) = @_;
    my $b = substr($self->{rbuf}, $self->{rpos}, $n);
    $self->{rpos} += $n;
    return $b;
}
sub _buffered {
    my $self = shift;
    return '' unless defined $self->{rbuf};
    return $self->_take(length($self->{rbuf}) - $self->{rpos});
}
sub _read {
    my ($self, $n) = @_;
    return '' if $n <= 0;
    # PERF: bytes already in the buffer are taken at once, with no call.
    if (defined $self->{rbuf} && defined $self->{rpos}
        && length($self->{rbuf}) - $self->{rpos} >= $n) {
        my $b = substr($self->{rbuf}, $self->{rpos}, $n);
        $self->{rpos} += $n;
        return $b;
    }
    $self->_fill($n);
    return $self->_take($n);
}
sub _byte { my $self = shift; return $self->_read(1) }

# PERF: the Julian day of 2000-01-01, the day zero of DATE and TIMESTAMP. It was
# computed again for every date value.
use constant JD_2000 => 2451545;
use constant STANDARD_TYPES => 'ZCTDXYNPLEIK';
use constant MAX_MESSAGE    => 1 << 30;

# #188: frame the next message. A standard message ([type][4-byte marker]
# [int32 length][body]) is read whole into the buffer, and 'resync' moves to
# its end, before any of it is parsed. Returns the type byte (consumed).
sub _next_type {
    my $self = shift;
    # PERF: the whole message is usually in the buffer already. Frame it with
    # no helper call. The result is the same as in the full path below.
    if (!$self->{hold} && defined $self->{rbuf} && defined $self->{rpos}) {
        my $avail = length($self->{rbuf}) - $self->{rpos};
        if ($avail >= 9) {
            my $t = substr($self->{rbuf}, $self->{rpos}, 1);
            if (index(STANDARD_TYPES, $t) >= 0) {
                my $len = unpack('l>', substr($self->{rbuf}, $self->{rpos} + 5, 4));
                if ($len >= 0 && $len <= MAX_MESSAGE && $avail >= 9 + $len) {
                    $self->{resync} = $self->{rpos} + 9 + $len;
                    $self->{rpos}++;
                    return $t;
                }
            }
        }
    }
    $self->_hold_deadline if $self->{hold};    # #1066: the 30 s bound
    $self->{resync} = $self->{rpos};      # at a boundary
    $self->_fill(1);
    my $t = substr($self->{rbuf}, $self->{rpos}, 1);
    if (index(STANDARD_TYPES, $t) >= 0) {
        $self->_fill(9);
        my $len = unpack('l>', substr($self->{rbuf}, $self->{rpos} + 5, 4));
        if ($len >= 0 && $len <= MAX_MESSAGE) {
            $self->_fill(9 + $len);
            $self->{resync} = $self->{rpos} + 9 + $len;
        }
    }
    else {
        $self->{resync} = undef;          # external table: position not known
    }
    return $self->_take(1);
}
sub _i32  { my $self = shift; return unpack('l>', $self->_read(4)) }
sub _body { my $self = shift; my $n = unpack('l>', $self->_read(4)); return $self->_read($n) }

# #273: the text of an 'E' during the handshake. NPS sends two forms
# (measured live on NPS 7.2 and 11.2): a bad password gives bare text up to
# a NUL; a wrong database gives a FRAMED 'E': an int32 0 marker, an int32
# length and the text ('FATAL 1:  Database "X" does not exist.'). The old
# reader cut the framed form at the first NUL of the marker and gave an
# empty reason. This reader also takes the length-only form, stops at the
# end of a frame, and stops at the deadline: the server can keep the socket
# open after a short frame.
our $HANDSHAKE_ERROR_SECONDS = 5;
use constant MAX_ERROR_TEXT => 65536;
sub _handshake_error_text {
    my $self = shift;
    my $s = $self->{s};
    my $was_blocking = $s->blocking;
    $s->blocking(0);
    my $text = eval { $self->_read_handshake_error(Time::HiRes::time() + $HANDSHAKE_ERROR_SECONDS) };
    $s->blocking($was_blocking);
    $text //= '';
    $text =~ s/\0.*$//s;
    $text =~ s/^\s+|\s+$//g;
    return length $text ? $text
         : 'the server gave no reason (check the database name, the user name and the password)';
}
sub _read_handshake_error {
    my ($self, $deadline) = @_;
    my $have = sub { length($self->{rbuf}) - $self->{rpos} };
    $self->_fill_until(4, $deadline);    # 0 at EOF or the deadline: use what is there
    if ($have->() >= 4 && substr($self->{rbuf}, $self->{rpos}, 1) =~ /[\0\xff]/) {
        my $len = unpack('l>', $self->_take(4));
        if ($len == 0 || $len == -1) {    # that was the marker; the length follows
            $self->_fill_until(4, $deadline) or return '';
            $len = unpack('l>', $self->_take(4));
        }
        return '' if $len < 0 || $len > MAX_ERROR_TEXT;
        $self->_fill_until($len, $deadline);
        return $self->_take($have->() < $len ? $have->() : $len);
    }
    while (1) {    # bare text up to a NUL
        my $z = index($self->{rbuf}, "\0", $self->{rpos});
        return $self->_take($z - $self->{rpos}) if $z >= 0;
        last if $have->() >= MAX_ERROR_TEXT;
        $self->_fill_until($have->() + 1, $deadline) or last;
    }
    return $self->_take($have->() < MAX_ERROR_TEXT ? $have->() : MAX_ERROR_TEXT);
}

sub _expect_n {
    my ($self, $step) = @_;
    my $r = $self->_byte;
    return if $r eq 'N';
    # #273: the server refused this step; say why.
    Carp::croak("$step: authentication failed: " . $self->_handshake_error_text . " (frame 'E')")
        if $r eq 'E';
    Carp::croak("$step: expected 'N' got '" . sprintf('0x%02x', ord $r) . "'");
}

# ---- query channel -----------------------------------------------------------

# Run a SQL statement. Row-returning statements give
#   { columns => [ { name =>, oid => }, ... ], rows => [ [v,...], ... ],
#     tag => 'SELECT 1', update_count => -1 }
# (undef value = SQL NULL); DDL/DML give undef — check last_update_count.
# A multi-statement text gives the LAST result that has columns (with none,
# undef); last_update_count is the total of the INSERT, UPDATE and DELETE
# counts of the text (#635), or -1 when it has none. Use
# query_multi() to get every result (#237).
#
# Timeout and interrupt (#188): a die while a statement runs (the usual
# `local $SIG{ALRM} = sub { die "timeout\n" }; alarm N` timeout) does not
# close the socket, because NPS 7.2 restarts when a client closes mid-query.
# The driver sends the cancel request, reads the answer to ReadyForQuery
# within $DRAIN_SECONDS, rolls back a transaction that a cancelled BEGIN or
# COMMIT left open, and then dies with the original error. It closes the
# connection only if that fails, or if the stream position is not known (an
# external-table exchange).
use constant { CANCEL_SECONDS => 5, CANCEL_REQUEST_CODE => 80877102 };

# #237 (the #153 class): NPS sends ReadyForQuery with NO transaction-status
# byte. After an error inside a transaction the server ignores every later
# statement and answers it with the tag "*ABORT STATE*" and no error, and it
# answers COMMIT with the tag "COMMIT" while it rolls back. Only the driver
# can know that the transaction failed, so it keeps the state from the tags
# and the errors itself (in_tx, tx_failed).
use constant ABORTED_MSG => 'the transaction is aborted because an earlier statement '
                          . 'failed; roll back (SQLSTATE 25P02)';
use constant NOT_COMMITTED_MSG => 'the transaction was rolled back, not committed: '
                                . 'a statement in it failed (SQLSTATE 40000)';

# CATALOG-AND-LOAD.md section 6: run $code inside one transaction.
#
#   $c->transaction(sub { my ($c) = @_; $c->query('insert ...'); ... });
#
# The block commits when $code returns. When $code dies, the transaction is
# rolled back and the same error goes on to the caller. When a statement of
# the block failed and $code caught the error, the end of the block raises
# the "rolled back, not committed" error (SQLSTATE 40000): never a false
# success. The block must start with no open transaction: NPS has no
# savepoints, so a nested call, or a call while a transaction is open, croaks
# and sends nothing. Inside the block a COMMIT or ROLLBACK statement
# croaks: only the end of the block ends the transaction. A failed ROLLBACK
# after an error of $code is a warning, and the error of $code goes on.
# Returns what $code returns.
sub transaction {
    my ($self, $code) = @_;
    Carp::croak('transaction() needs a code reference') unless ref $code eq 'CODE';
    Carp::croak('the connection is closed') unless $self->{s};
    Carp::croak('nested transaction(): NPS has no savepoints, so a block cannot hold another block')
        if $self->{tx_block};
    # An open transaction would be committed with the work of the block.
    Carp::croak('transaction(): a transaction is already open; commit or roll back before the block')
        if $self->transaction_status ne 'idle';
    $self->query('BEGIN');
    my $want = wantarray;
    my @ret;
    local $self->{tx_block} = 1;
    my $ok = eval {
        if ($want) { @ret = $code->($self) } elsif (defined $want) { $ret[0] = $code->($self) } else { $code->($self) }
        1;
    };
    my $err = $@;
    local $self->{tx_block} = 0;    # the end of the block is the one place that may end it
    if ($ok) {
        # A failed transaction: query('COMMIT') rolls back and croaks (SQLSTATE 40000).
        $self->query('COMMIT');
        return $want ? @ret : $ret[0];
    }
    if ($self->{s} && $self->transaction_status ne 'idle') {
        eval { $self->query('ROLLBACK'); 1 }
            or warn "smartwire: WARNING - transaction(): the ROLLBACK after an error failed: " . _strip_at($@) . "\n";
    }
    die $err;
}

# 'idle', 'active' or 'failed': the transaction state that the driver keeps
# from the command tags and errors (#237).
sub transaction_status {
    my $self = shift;
    return $self->{tx_failed} ? 'failed' : $self->{in_tx} ? 'active' : 'idle';
}

use constant DATESTYLE_REFUSED => 'SET DATESTYLE is refused: the driver reads DATE and '
    . 'TIMESTAMP text in the ISO style only, and another DateStyle makes it decode dates '
    . 'wrongly (#488); format a date in SQL with TO_CHAR';

# The offset after the block comment that starts at offset $i of the SQL
# text, or -1 when it does not end. NPS block comments NEST (measured live on
# NPS 7.2 and 11.2): '/* a /* b */ c */' is one comment, so the scanner
# counts the depth. A scanner that ends the comment at the first '*/' would
# read the text 'c */' as code, and a ';' in it as the end of a statement.
sub _block_comment_end {
    my ($sql, $i) = @_;
    my $depth = 1;
    pos($sql) = $i + 2;
    while ($depth) {
        $sql =~ m{\G.*?(/\*|\*/)}gcs or return -1;
        $depth += $1 eq '/*' ? 1 : -1;
    }
    return pos($sql);
}

# #488: true when a statement of the SQL text is SET [SESSION|LOCAL]
# DATESTYLE. Literals, quoted identifiers and comments are removed first, so
# the words in them do not count. Block comments nest. An unterminated
# literal leaves its text in place, so the check can only refuse too much.
# An open comment runs to the end of the text: NPS refuses that text, so
# nothing in it runs.
sub _sets_datestyle {
    my ($sql) = @_;
    return 0 unless $sql =~ /DATESTYLE/i;
    my $code = '';
    pos($sql) = 0;
    while (pos($sql) < length $sql) {
        # A '--' comment ends at the first CR or LF, as on NPS: after a bare
        # CR the server runs the text as code, so the check must read it too.
        if ($sql =~ m{\G(?:'(?:[^']|'')*'|--[^\r\n]*)}gc) { $code .= ' '; next }
        # A quoted name counts by its content (review of #1126, live on NPS
        # 7.2 and 11.2): NPS takes SET "DATESTYLE" and SET "datestyle" as SET
        # DATESTYLE. Any other quoted name is not the word.
        if ($sql =~ m{\G"((?:[^"]|"")*)"}gc) {
            (my $name = $1) =~ s/""/"/g;
            $code .= lc($name) eq 'datestyle' ? ' DATESTYLE ' : ' ';
            next;
        }
        if ($sql =~ m{\G/\*}gc) {
            my $at = pos($sql) - 2;
            my $end = _block_comment_end($sql, $at);
            last if $end < 0;    # an open comment runs to the end of the text, and the server refuses such a text
            pos($sql) = $end;
            $code .= ' ';
            next;
        }
        $sql =~ m{\G([^'"/\-]+|.)}gcs and $code .= $1;
    }
    return $code =~ /(?:\A|;)\s*SET\s+(?:(?:SESSION|LOCAL)\s+)?DATESTYLE(?![A-Za-z0-9_])/i ? 1 : 0;
}

# #237: the first keyword of the SQL text, after blanks, ';', -- comments and
# /* */ comments (they nest), without regard to case. Used only to let
# ROLLBACK through, and to turn COMMIT into ROLLBACK, in a failed
# transaction.
sub _first_keyword_is {
    my ($sql, $kw) = @_;
    my $s = $sql;
    pos($s) = 0;
    while (1) {
        $s =~ m{\G[\s;]+}gc;
        next if $s =~ m{\G--[^\r\n]*}gc;    # NPS ends '--' at CR or LF
        if ($s =~ m{\G/\*}gc) {
            my $end = _block_comment_end($s, pos($s) - 2);
            return 0 if $end < 0;
            pos($s) = $end;
            next;
        }
        last;
    }
    return $s =~ m{\G\Q$kw\E(?![A-Za-z0-9_])}gci ? 1 : 0;
}

# #256: the server rolled back the transaction that a COMMIT was to end.
use constant ROLLED_BACK_MSG => 'the transaction was rolled back, not committed: ';
# #256: the link failed before the answer to COMMIT. The server can have
# committed or rolled back: the driver cannot know which.
use constant COMMIT_UNKNOWN_MSG => 'commit outcome unknown: the connection was lost before '
                                 . 'the server answered COMMIT, so the transaction can be '
                                 . 'committed or rolled back (SQLSTATE 08007): ';

# #1066: a timeout or an interrupt ended the wait for the answer to COMMIT.
use constant COMMIT_CANCELLED_MSG => 'commit outcome unknown: the statement was interrupted '
                                   . 'before the server answered COMMIT, so the transaction '
                                   . 'can be committed or rolled back (SQLSTATE 08007): ';

# #256: the upper-case first keyword of each statement of a SQL text, in
# order ('' when a statement does not start with a keyword). Returns undef
# when the text is not certain to split the way the server splits it, so
# that a caller can only MISS a rolled-back COMMIT, never invent one. It
# follows the NPS rules (measured live on 7.2 and 11.2): a backslash in a
# '...' literal is not an escape, /* */ comments nest, and only a CREATE [OR
# REPLACE] PROCEDURE has a BEGIN_PROC ... END_PROC body whose ';' do not end
# the statement.
sub _statement_heads {
    my ($sql) = @_;
    return undef unless defined $sql;
    my (@heads, @w);
    my $body = 0;
    my $tok = sub {
        my $t = shift;
        push @w, $t if @w < 4;
        return 1 unless $t eq 'BEGIN_PROC' || $t eq 'END_PROC';
        my $proc = @w >= 2 && $w[0] eq 'CREATE'
            && ($w[1] eq 'PROCEDURE' || (@w >= 4 && $w[1] eq 'OR' && $w[2] eq 'REPLACE' && $w[3] eq 'PROCEDURE'));
        return 0 unless $proc;
        if ($t eq 'BEGIN_PROC') { return 0 if $body; $body = 1 }
        else                    { return 0 unless $body; $body = 0 }
        return 1;
    };
    # One alternation per step. A pattern with a required substring (such as
    # /\G--/ alone) makes perl search the rest of the text for that
    # substring at every step: quadratic, and every query runs this lexer.
    # A '--' comment ends at the first CR or LF, as NPS ends it (live on 7.2
    # and 11.2): a statement after a bare CR is a statement of the text.
    pos($sql) = 0;
    while ($sql =~ m{\G(?:(\s+|--[^\r\n]*)|(/\*)|('[^']*(?:''[^']*)*'|"[^"]*(?:""[^"]*)*")|(['"])|(;)
                         |([A-Za-z_][A-Za-z0-9_\$]*)|([^\sA-Za-z_'";/\-]+|.))}gcsx) {
        next if defined $1;
        if (defined $2) {
            my $depth = 1;
            while ($depth) {
                $sql =~ m{\G(?:([^/*]+)|(/\*)|(\*/)|([/*]))}gc or return undef;    # an open comment
                $depth++ if defined $2;
                $depth-- if defined $3;
            }
            next;
        }
        if (defined $3) { $tok->(''); next }
        return undef if defined $4;    # an open literal or identifier
        if (defined $5) {
            next if $body;
            push @heads, $w[0] if @w;
            @w = ();
            next;
        }
        if (defined $6) { $tok->(uc $6) or return undef; next }
        $tok->('');
    }
    return undef if $body;
    push @heads, $w[0] if @w;
    return \@heads;
}

# True when a statement of the SQL text ends a transaction: COMMIT, COMMIT
# WORK, END, ROLLBACK or ABORT. When the text cannot be split (an open
# literal), the check reads the first keyword and every ROLLBACK or ABORT
# word, so that it can only miss a case, never refuse a good text.
sub _ends_transaction {
    my ($sql) = @_;
    my $heads = _statement_heads($sql);
    return scalar grep { $_ eq 'COMMIT' || $_ eq 'END' || $_ eq 'ROLLBACK' || $_ eq 'ABORT' } @$heads if $heads;
    return 1 if _first_keyword_is($sql, 'COMMIT') || _first_keyword_is($sql, 'END');
    return $sql =~ /\b(?:ROLLBACK|ABORT)\b/i ? 1 : 0;
}

# #256: does the command tag fit the statement head? A mismatch means that
# the statement count is not in step with the server, so the check stops.
sub _tag_fits {
    my ($head, $tag) = @_;
    return 1 if $tag eq '*ABORT STATE*' || $head eq '';
    my ($th) = split ' ', uc $tag;
    $th //= '';
    return $th eq 'COMMIT' || $th eq 'ROLLBACK' if $head eq 'COMMIT';
    return $th eq $head if $head =~ /\A(?:BEGIN|ROLLBACK|INSERT|UPDATE|DELETE)\z/;
    return 1;
}

# #256: true when the text has a COMMIT statement that the server has not
# answered yet.
sub _commit_unanswered {
    my ($q, $sql) = @_;
    my $h = $q->{heads};
    if ($h && $q->{aligned}) {
        return scalar grep { $h->[$_] eq 'COMMIT' } $q->{ntags} .. $#$h;
    }
    return $q->{ntags} == 0 && _first_keyword_is($sql, 'COMMIT');
}

sub _strip_at { my $e = shift // ''; chomp $e; $e =~ s/ at \S+ line \d+\.?\z//; return $e }

sub query {
    my ($self, $sql) = @_;
    my $all = $self->_query($sql);
    for my $res (reverse @$all) { return $res if $res->{columns} }
    return undef;
}

# #237: run a text of one or more statements and return a reference to an
# array with one result per statement, in order. A row-returning statement
# gives { columns, rows, tag, update_count }; any other statement gives
# { tag, update_count } (update_count -1 when the tag has no count).
#   my $all = $c->query_multi('select 1 as a; select 2 as b');   # 2 results
# The server stops at the first failed statement. query_multi then raises
# "statement K of the text failed: <server error>". The statements before
# statement K ran, and outside a transaction they are committed.
sub query_multi {
    my ($self, $sql) = @_;
    my $all = eval { $self->_query($sql) };
    return $all if $all;
    my $err = $@;
    my $k = $self->{failed_statement};
    die $err unless $k;
    $err =~ s/ at \S+ line \d+\.?\n?\z//;
    Carp::croak("statement $k of the text failed: $err");
}

# #816: run ONE statement and read its rows from the socket as the caller
# asks for them, so memory stays flat for any row count. query() reads the
# whole answer first and keeps it in memory.
#   my $st = $c->query_stream('select id, name from big_table');
#   my $cols = $st->columns;           # undef: the statement gives no rows
#   while (my $row = $st->next_row) { ... }
#   $st->finish;                       # optional: an early end
# Only one statement: a text of more than one statement croaks (use query
# or query_multi). One connection carries one answer at a time. Another
# statement on the connection while a stream is open croaks with BUSY_MSG
# and sends nothing; the stream stays open and usable.
# An early finish (finish, the stream going out of scope, a die in the loop
# of the caller) never closes the socket mid-answer (NPS 7.2 restarts,
# #188) and never cancels: it reads and discards the rest of the rows. A
# server that sends nothing for drain_timeout seconds (a connect option,
# default 60; the wait restarts at each message) gets a close, with no
# cancel, and finish raises an error.
sub query_stream {
    my ($self, $sql) = @_;
    my $heads = defined $sql ? _statement_heads($sql) : undef;
    Carp::croak('query_stream takes exactly one statement; use query or query_multi')
        unless $heads && @$heads == 1;
    local $SIG{PIPE} = 'IGNORE';
    $sql = $self->_query_start($sql);
    my $st = bless { c => $self, sql => $sql }, 'Smart::Wire::Client::Stream';
    my $ok = eval {
        my $s = $self->{s};
        $self->{busy} = 1;
        $self->{tx_tag} = undef;
        $self->{resync} = undef;
        my $q = $self->{q};
        $q->{sent} = 1;
        unless ((print {$s} 'P' . "\xff\xff\xff\xff" . $sql . "\0") && $s->flush) {
            $self->{link_lost} = 1;
            Carp::croak("write: $!");
        }
        $self->{resync} = $self->{rpos};    # #1066: see _run_query
        $self->{rq} = { results => [], res => undef, unload_fh => undef };
        $q->{results} = $self->{rq}{results};
        $self->{last_update_count} = -1;
        $self->{status_message} = undef;
        $self->{dbos} = undef;
        1;
    };
    if (!$ok) { $self->_query_end($sql, $@) }    # raises
    $self->{stream} = $st;
    Scalar::Util::weaken($self->{stream});
    # Read up to the row descriptor (or to the end for a statement with no rows).
    $st->_pull(1);
    return $st;
}

use constant BUSY_MSG => "busy: a streamed result is open on this connection; "
    . "fetch it to the end or finish it first, or use a second connection\n";

# Batch B2 (live test dbi_e2e.pl): the longest wait for the end of an open
# stream whose caller has taken every row.
our $SETTLE_WAIT = 0.25;

# What follows the read position: 'end' when the buffer holds only complete
# 'C', 'N' and 'Z' messages up to a 'Z'; 'rows' when a row or any other
# message comes first; 'partial' when the buffer ends before a 'Z'.
sub _rest_of_answer {
    my $self = shift;
    my ($buf, $p) = ($self->{rbuf} // '', $self->{rpos} // 0);
    while (length($buf) - $p >= 9) {
        my $t = substr($buf, $p, 1);
        return 'rows' if index('CNZ', $t) < 0;
        my $len = unpack('l>', substr($buf, $p + 5, 4));
        return 'rows' if $len < 0 || $len > MAX_MESSAGE;
        return 'partial' if length($buf) - $p < 9 + $len;
        return 'end' if $t eq 'Z';
        $p += 9 + $len;
    }
    return 'partial';
}

# Batch B2 (root cause of the live failure "busy: a streamed result is open"
# of dbi_e2e.pl): a DBI caller takes the one row of a result with
# fetchrow_array and runs the next statement. The server had sent the end of
# the answer ('C' and 'Z') right after the row, but the stream stayed open
# until a fetch read past the last row, so the next statement failed. Now a
# new statement first looks at the bytes that are already received (and
# waits up to $SETTLE_WAIT seconds for more): when they hold only the end of
# the answer, the stream ends here, as a fetch past the last row would end
# it, and the statement goes on. A row in the bytes, an error, a held
# cancel or no end within the wait keeps the #816 rule: busy, nothing sent,
# and no row is read out of the stream. An error of the ended stream goes to
# its next fetch. Returns 1 when the stream ended.
sub _settle_stream {
    my $self = shift;
    my $st = $self->{stream} or return 1;
    return 0 if $self->{hold} || !$self->{s} || $st->{done};
    my $end = Time::HiRes::time() + $SETTLE_WAIT;
    while (1) {
        my $rest = $self->_rest_of_answer;
        return 0 if $rest eq 'rows';
        last if $rest eq 'end';
        my $left = $end - Time::HiRes::time();
        return 0 if $left <= 0;
        my $got = $self->_probe_read($left);
        return 0 unless defined $got && $got > 0;
    }
    my $row = eval { $st->_pull(0) };
    $st->{settle_err} = $@ if $@;
    # Only 'C', 'N' and 'Z' were in the buffer, so no row can come here.
    Carp::croak('internal error: a row after the end of the answer') if $row;
    return $self->{stream} ? 0 : 1;
}

# The checks and the state reset before a SQL text goes to the server.
sub _query_start {
    my ($self, $sql) = @_;
    # #816: one connection carries one answer at a time. Refuse a second
    # statement while a stream is open, and send nothing. Review of PR #827:
    # the old way read the rest of the stream into memory first, so the
    # common loop "while (fetch) { do(INSERT) }" held every row. Memory must
    # stay flat; the caller finishes the stream or uses a second connection.
    if ($self->{stream}) {
        # #1066: this call is a moment at which the driver runs, so it
        # applies the 30 s bound of a held cancel of the open stream.
        $self->_hold_deadline if $self->{hold};
        Carp::croak(BUSY_MSG) unless $self->_settle_stream;
    }
    $self->{failed_statement} = undef;
    $self->{unload_created} = [];    # #862: the files that this text creates
    Carp::croak('connection is closed') unless $self->{s};
    utf8::encode($sql) if utf8::is_utf8($sql);
    # #237: NPS answers an empty or blank text with EmptyQueryResponse. That
    # is never what the caller meant (an empty variable, a bad split), so
    # refuse it here and send nothing.
    Carp::croak('empty SQL statement: nothing was sent to the server')
        unless defined $sql && $sql =~ /\S/;
    # #488: the driver reads DATE and TIMESTAMP text in the ISO style only.
    # After another DateStyle the reads give wrong values or text. Refuse
    # SET DATESTYLE here, before anything is sent.
    Carp::croak(DATESTYLE_REFUSED) if !$self->{datestyle_own} && _sets_datestyle($sql);
    # #1066: a cancel went out for the statement before this one. Its late
    # answer ('E' and 'Z') can wait in the socket. Read it now, or this
    # statement would read it as its own answer, and each later statement
    # would get the answer of the statement before it.
    $self->_absorb_late_cancel if $self->{cancel_sent};
    # CATALOG-AND-LOAD.md section 6: inside transaction() only the end of the
    # block commits or rolls back. A COMMIT or ROLLBACK in the SQL text would
    # end it in the middle, and the rest of the block would run in a second
    # transaction that the caller did not ask for.
    Carp::croak('COMMIT or ROLLBACK in the SQL text inside transaction(): the block commits or rolls back at its end')
        if $self->{tx_block} && _ends_transaction($sql);
    # #237: in a failed transaction the server ignores every statement but
    # still answers with a tag, and it answers COMMIT with "COMMIT" while it
    # rolls back. So refuse the statement here and send nothing, and make
    # COMMIT a ROLLBACK that raises: nothing may read as committed.
    if ($self->{tx_failed} && !_first_keyword_is($sql, 'ROLLBACK')) {
        Carp::croak(ABORTED_MSG) unless _first_keyword_is($sql, 'COMMIT');
        my $ok = eval { $self->query('ROLLBACK'); 1 };
        (my $why = $@ // '') =~ s/ at \S+ line \d+\.?\n?\z//;
        Carp::croak($ok ? NOT_COMMITTED_MSG
            : 'COMMIT refused: the transaction failed, and the ROLLBACK sent in its '
            . "place failed too: $why");
    }
    $self->{running} = ++$self->{stmt_seq};
    $self->{close_pending} = 0;
    $self->{server_error} = 0;
    $self->{link_lost} = 0;
    # #1066: the cancel state belongs to one statement.
    @$self{qw(cancel_sent user_cancel drain_error)} = (0, 0, 0);
    delete $self->{hold};
    # #292: the connection stays open after a failed load, so a reason or a
    # guard from an earlier statement must never reach this one.
    delete @$self{qw(load_fail load_guard parser_abort)};
    delete $self->{char_err};    # #951: a decode error belongs to one text
    # #984: the notices of this text. A new array, so that a DBI statement
    # handle keeps the notices of its own execute.
    $self->{notices} = [];
    $self->{q} = { heads => _statement_heads($sql), aligned => 1, ntags => 0 };
    return $sql;    # the encoded text: the caller sends this one
}

sub _query {
    my ($self, $sql) = @_;
    # Review of PR #295: a write to a socket that the server has closed
    # raises SIGPIPE, and its default action kills the whole process. Ignore
    # it here, so the write fails with EPIPE and the caller gets an error.
    # The scope covers the query write, the #237 and #188 ROLLBACK writes and
    # the external-table upload writes.
    local $SIG{PIPE} = 'IGNORE';
    $sql = $self->_query_start($sql);
    my @res = eval { $self->_run_query($sql) };
    return $self->_query_end($sql, $@, @res);
}

# #816: the end of a statement, after 'Z' or after a die: recover, settle
# the transaction and COMMIT outcome, and raise or return the results. A
# stream calls it when its statement ends.
sub _query_end {
    my ($self, $sql, $err, @res) = @_;
    delete @$self{qw(load_fail load_guard)};    # #292: they end with the statement
    # #862: take the list now; the #237 ROLLBACK below starts a new text.
    my $created = delete $self->{unload_created};
    my $q = $self->{q};
    # Review of PR #295: read these now. The #237 ROLLBACK below runs a
    # nested query that sets them again for its own text.
    my ($lost, $srv_err) = @$self{qw(link_lost server_error)};
    # #984: the notices of this text; a nested ROLLBACK below must not drop them.
    my $notices = $self->{notices};
    my $open_at_loss = $self->{in_tx};
    my ($old_alarm, $t0, @noted) = (0, 0);
    # #256: the socket is dead (EOF, reset or a failed write). Nothing more
    # may be sent on it, so close it without a drain (#188). Review of PR
    # #295: first send the cancel request on its own connection (no drain):
    # after a TLS error or a reset from a middlebox the server can still run
    # the statement.
    if ($err && $lost) {
        delete $self->{hold};    # #1066: the cancel goes out now, once
        $self->_send_cancel if $self->{busy} && defined $self->{backend_pid} && !$self->{early_end};
        $self->_close_quietly;
    }
    my $recovered = 0;
    if ($err && $self->{busy} && $self->{s}) {
        $t0 = Time::HiRes::time();
        $recovered = 1;
        ($old_alarm, @noted) = $self->_recover($sql);
    }
    # #1066: the statement ended with no error, but a cancel went out for
    # it. When the cancel came after the 'Z', NPS aborts the open
    # transaction and sends a late 'E' and 'Z'. Wait a short time for them.
    # The statement then fails: the work of the transaction is lost.
    if (!$err && $self->{cancel_sent} && $self->{in_tx} && $self->{s}) {
        my $late = eval { $self->_late_cancel_error };
        $err = defined $late ? $late : ($@ || '');
    }
    $self->{running} = 0;
    if ($self->{close_pending}) {    # disconnect() during the statement
        $self->{close_pending} = 0;
        $self->_close_quietly;
    }
    # #237: the server answered COMMIT itself with an error while the
    # transaction is still open by the tags. NPS ends the transaction there;
    # send ROLLBACK (as JDBC #140 and C #153 do), so that the driver and the
    # server agree that it is over.
    if ($err && $self->{server_error} && $self->{in_tx} && $self->{s}
        && _first_keyword_is($sql, 'COMMIT')) {
        my $k = $self->{failed_statement};
        my $ok = eval { $self->query('ROLLBACK'); 1 };
        $self->{failed_statement} = $k;      # for query_multi
        $self->_close_quietly unless $ok;    # state not known: rule F of #153
        @$self{qw(in_tx tx_failed)} = (0, 0);
        chomp $err;
        $err =~ s/ at \S+ line \d+\.?\z//;
        $err = "$err; the transaction is rolled back"
             . ($ok ? '' : ' (the ROLLBACK failed; connection closed)') . "\n";
    }
    # #256: the outcome of a COMMIT in the text. A rolled-back COMMIT (40000)
    # wins over every later failure, because the caller must not read the
    # transaction as committed. Then a link lost before the answer to a
    # COMMIT is 08007: the server can have done either. A COMMIT tag that
    # arrived before the loss is a commit.
    my $commit_err;
    if (defined(my $why = $self->_rolled_back($q, $err))) {
        @$self{qw(in_tx tx_failed tx_tag)} = (0, 0, 'ROLLBACK');
        # The link is gone too: the closed session holds no commit.
        $self->{closed_in_tx} = 1 unless $self->{s};
        $commit_err = ROLLED_BACK_MSG . $why . ' (SQLSTATE 40000)'
                    . ($err ? '; then: ' . _strip_at($err) : '') . "\n";
    }
    # Review of PR #295: a server error ends the text, and an error on COMMIT
    # rolls back. So after a server error the outcome is known: never 08007.
    elsif ($err && $lost && !$srv_err && $q->{sent} && _commit_unanswered($q, $sql)) {
        warn "smartwire: WARNING - the connection to $self->{host} was lost during COMMIT: "
           . "the commit outcome is unknown\n";
        # The server rolled back or committed: neither "rolled back" nor
        # "in a transaction" is known, so the state says neither.
        @$self{qw(in_tx tx_failed closed_in_tx)} = (0, 0, 0);
        $commit_err = COMMIT_UNKNOWN_MSG . _strip_at($err) . "\n";
    }
    # #1066 (9.10): a timeout or an interrupt hit a COMMIT, and the drain
    # gave no COMMIT or ROLLBACK tag for it. The server can have done either,
    # so the error must say that the outcome is not known (08007).
    elsif ($err && $recovered && !$srv_err && $q->{sent} && _commit_unanswered($q, $sql)) {
        @$self{qw(in_tx tx_failed closed_in_tx)} = (0, 0, 0);
        $commit_err = COMMIT_CANCELLED_MSG . _strip_at($err) . "\n";
    }
    elsif ($err && $lost && !$srv_err && !$open_at_loss && $q->{heads} && $q->{aligned}
           && $q->{ntags} == @{ $q->{heads} } && $q->{heads}[-1] eq 'COMMIT') {
        # Every statement got its tag, the last one is COMMIT, and no
        # transaction was open at the loss: committed. Review of PR #295: a
        # COMMIT earlier in the text is not enough, because a later BEGIN
        # opens a transaction that the server rolls back at the loss.
        warn "smartwire: WARNING - the connection to $self->{host} was lost after the server "
           . "answered every statement (the COMMIT committed); the connection is closed\n";
        $self->{closed_in_tx} = 0;
        $err = '';
        @res = ($q->{results});
    }
    $self->{notices} = $notices;    # #984
    if ($commit_err) {
        $self->{failed_statement} = undef;    # query_multi: the whole text
        $err = $commit_err;
    }
    # Give the caller back its pending alarm (less the drain time), and raise
    # again each signal that arrived during the drain: the caller's handlers
    # run now that the statement has ended.
    if ($old_alarm) {
        my $left = $old_alarm - (Time::HiRes::time() - $t0);
        alarm($left >= 1 ? int($left + 0.5) : 1);
    }
    kill $_, $$ for @noted;
    # #817 (review of PR #827): a server error gives an error object with
    # ->sqlstate; as a string it is the same text as before. Only server
    # text is mapped: a driver-made text stays a plain string.
    if ($err) {
        # #862: the original error stays the error; only a failed removal
        # adds its text.
        my $more = _remove_failed_unloads($created);
        $err = _strip_at($err) . $more . "\n" if $more && !ref $err;
    }
    $err = Smart::Wire::Client::Error->new($err) if $err && $srv_err && !ref $err;
    die $err if $err;
    return $res[0] // [];
}

# #256: the reason why a COMMIT of the text rolled back, or undef. The
# ROLLBACK tag counts only when the statement count stayed in step with the
# server: at 'Z' all statements answered; after an error or a lost link, the
# tags so far.
sub _rolled_back {
    my ($self, $q, $err) = @_;
    my $h = $q->{heads};
    # #282: the link failed after a "COMMIT ignored" notice. The notice is
    # the server's own word that it rolled back; bind it only where it can
    # belong to a COMMIT of the text and to nothing else.
    if ($err && !defined $q->{ignored} && $h && $q->{aligned}) {
        if (defined $q->{after_notice} && $q->{ntags} == @$h) {
            $q->{ignored} = $q->{after_notice};
        }
        elsif (defined $q->{notice} && ($h->[$q->{ntags}] // '') eq 'COMMIT') {
            $q->{ignored} = $q->{notice};
        }
    }
    return qq{the server ignored COMMIT ("$q->{ignored}")} if defined $q->{ignored};
    return undef unless defined $q->{rollback_tag} && $q->{aligned};
    return undef if !$err && $q->{ntags} != @{ $q->{heads} };
    return 'the server answered COMMIT with ROLLBACK';
}

sub _run_query {
    my ($self, $sql) = @_;
    # ['P'][0xFFFFFFFF marker][sql][NUL] — the simple-query message
    my $s = $self->{s};
    $self->{busy} = 1;
    $self->{tx_tag} = undef;
    $self->{resync} = undef;              # a partial write: position not known
    my $q = $self->{q} //= { aligned => 1, ntags => 0 };
    $q->{sent} = 1;    # #256: from here the server can have the text
    unless ((print {$s} 'P' . "\xff\xff\xff\xff" . $sql . "\0") && $s->flush) {
        $self->{link_lost} = 1;
        Carp::croak("write: $!");
    }
    # #1066: the whole text is written, and the answer has not started: the
    # stream is at a message boundary. Before, a die between the write and
    # the first read ("position not known") closed the connection under the
    # running query.
    $self->{resync} = $self->{rpos};

    # #237: one result per statement, in order
    $self->{rq} = { results => [], res => undef, unload_fh => undef };
    $q->{results} = $self->{rq}{results};
    $self->{last_update_count} = -1;
    $self->{status_message} = undef;
    $self->{dbos} = undef;    # descriptor is per-statement
    while (1) {
        my $r = $self->_step;
        return $r if ref $r;
    }
}

# #816: read and handle ONE message of the answer. Returns the array of
# results at 'Z', 'T' after a row descriptor, 'row' after a row (the row is
# the last element of $self->{rq}{res}{rows}), and '' after any other
# message. A stream calls it once per row, so rows never pile up in memory.
sub _step {
    my $self = shift;
    my $rq = $self->{rq};
    my $q  = $self->{q};
    my $r = $self->_next_type;
    $self->_read(4);      # 4-byte marker follows every control byte
    # #282: a message other than a notice, a log or a tag belongs to a
    # later statement: a notice from here on is not the COMMIT's.
    $q->{after_commit} = 0 if index('NLC', $r) < 0;
    if ($r eq 'Z') {      # ReadyForQuery: length (always 0) + empty body
        $self->{busy} = 0;
        delete $self->{hold};          # #1066: the answer is complete, so a held cancel is void
        delete $self->{load_guard};    # #292: the answer to the failed load ended
        # #282: a "COMMIT ignored" notice after the last tag of the text
        # can only belong to that COMMIT.
        $q->{ignored} //= delete $q->{after_notice} if defined $q->{after_notice};
        # GH #5: the server is ready again, so the connection is back in sync
        # and a recorded containment refusal can now be surfaced.
        if (defined $self->{ext_refused}) {
            my $why = $self->{ext_refused};
            $self->{ext_refused} = undef;
            # Review of PR #1120: a refusal of the load guard (a log outside
            # the work directory, an unload) fails the load, but the INSERT
            # ran on the server. In the caller's transaction its rows must
            # not reach a COMMIT, so the transaction is failed: only ROLLBACK
            # may follow, as after a failed load (#292).
            $self->{tx_failed} = 1 if $self->{in_tx} && $self->{load_expect};
            $self->_body;          # consume the (empty) ReadyForQuery body
            Carp::croak($why);
        }
        $self->_body;
        if (my $lf = delete $self->{load_fail}) {
            # #292: the server ended the failed load with no 'E' of its
            # own. The load failed: report the local reason, and keep the
            # connection. The server rolled back an open transaction.
            $self->{tx_failed} = 1 if $self->{in_tx};
            # #329: set the same flags as the 'E' path, or query_multi names
            # the wrong statement (it reads failed_statement).
            $self->{server_error} = 1;
            $self->{failed_statement} = @{ $rq->{results} } + 1;
            Carp::croak(_load_fail_text($lf, undef));
        }
        # Batch B2: the server sent 'x' (parser abort) and no 'E'. The
        # answer has ended, so the connection is in step; the statement
        # failed all the same, and an open transaction is aborted.
        if (delete $self->{parser_abort}) {
            $self->{tx_failed} = 1 if $self->{in_tx};
            $self->{server_error} = 1;
            $self->{failed_statement} = @{ $rq->{results} } + 1;
            Carp::croak('external table: cancelled by server (parser abort)');
        }
        # #951: a CHAR or VARCHAR value that char_varchar_encoding cannot
        # decode. The answer has ended here, so the connection is in step
        # and needs no cancel. The error never becomes NULL or empty text.
        if (defined(my $ce = delete $self->{char_err})) {
            die Smart::Wire::Client::Error->new($ce);
        }
        push @{ $rq->{results} }, $rq->{res} if $rq->{res};    # rows but no tag (not seen live)
        Carp::croak('the server ignored the statement: ' . ABORTED_MSG) if $q->{abort_state};
        return $rq->{results};
    }
    elsif ($r eq 'I') {
        # #237: EmptyQueryResponse (a comment-only text). Live NPS 7.2
        # and 11.2 frame it like every other message: marker, int32
        # length 1, one NUL, and then 'Z' follows. The old code returned
        # here and left the body and the 'Z' in the stream, so the next
        # call failed ("unexpected message type 0x00"). It gives no result.
        $self->_body;
    }
    elsif ($r eq 'T') {                  # row descriptor
        my $body = $self->_body;
        my $pos  = 0;
        my $n    = unpack('n', substr($body, $pos, 2)); $pos += 2;
        my @cols;
        for (1 .. $n) {
            my $z = index($body, "\0", $pos);
            my $name = substr($body, $pos, $z - $pos); $pos = $z + 1;
            my $oid = unpack('l>', substr($body, $pos, 4)); $pos += 4;
            # #984: atttypmod gives the declared size for DBI PRECISION and
            # SCALE (with the session header, see _typmod_header_of).
            my $typmod = unpack('l>', substr($body, $pos + 2, 4));
            $pos += 2 + 4 + 1;           # typlen, atttypmod, format
            push @cols, { name => $name, oid => $oid, typmod => $typmod };
        }
        $rq->{res} = { columns => \@cols, rows => [] };
        return 'T';
    }
    elsif ($r eq 'D') {   # PG-style row: null bitmap (MSB first) + len-prefixed values
        my $body = $self->_body;
        Carp::croak("'D' before 'T'") unless $rq->{res};
        # #1001: after a decode error, and in an early end of a stream, read
        # and drop the rest of the rows, as the 'Y' path does (#951). A row
        # that the caller never fetches must never raise a decode error.
        return '' if defined $self->{char_err} || $self->{discard_rows};
        my $n  = @{ $rq->{res}{columns} };
        my $bm = substr($body, 0, int(($n + 7) / 8));
        my $pos = length $bm;
        my @row;
        for my $i (0 .. $n - 1) {
            my $present = (ord(substr($bm, int($i / 8), 1)) >> (7 - $i % 8)) & 1;
            if (!$present) { push @row, undef; next }
            my $incl = unpack('l>', substr($body, $pos, 4)); $pos += 4;
            my $v = substr($body, $pos, $incl - 4); $pos += $incl - 4;
            my $oid = $rq->{res}{columns}[$i]{oid};
            if ($oid == 16) {
                # (#666) The text row path (a query with no FROM) must give
                # the value the table path gives for the same type. NPS
                # sends BOOLEAN as t/f; the table path gives true/false.
                $v = 'true'  if $v eq 't';
                $v = 'false' if $v eq 'f';
            }
            elsif ($oid == 2568 || $oid == 2569 || $oid == 2552) {
                # (#666) VARBINARY (2569: a hex literal) comes as the text
                # X'00FF'. The table path gives the raw bytes. A text in
                # another form dies: wrong bytes must never look like data.
                # ST_GEOMETRY (2552) comes in the same form (measured live on
                # NPS 7.2 and 11.2: CAST(X'0102FF' AS ST_GEOMETRY(20)) is
                # the text X'0102FF'). Before, the caller got that text,
                # while a table row gave the 3 bytes.
                Carp::croak(($oid == 2552 ? 'ST_GEOMETRY' : 'VARBINARY') . " text is not X'..': $v")
                    unless $v =~ /\A[Xx]'((?:[0-9A-Fa-f]{2})*)'\z/;
                push @row, pack('H*', $1);
                next;
            }
            # #1063: JSON (2652), JSONB (2653) and JSONPATH (2654) have no
            # fixed encoding, also in a text row (measured live): see
            # _json_decode. Every other 'D' value is UTF-8.
            my $json = $oid == 2652 || $oid == 2653 || $oid == 2654;
            # UTF-8 session: every 'D' value is UTF-8. #1001: utf8::decode
            # left invalid bytes in the value with no error. The strict check
            # records the error; it goes to the caller at 'Z' (SQLSTATE 22021).
            my $u = eval {
                $json ? _json_decode($self->{json_encoding}, $v, $i)
                      : _utf8_strict($v, $i, 'a text-format');
            };
            if (!defined $u) {
                my $e = $@;
                die $e unless ref $e eq 'HASH';
                $self->{char_err} = $self->_decode_err_text($e);
                return '';
            }
            push @row, $u;
        }
        push @{ $rq->{res}{rows} }, \@row;
        return 'row';
    }
    elsif ($r eq 'X') {   # dbos tuple descriptor (real-table scans)
        $self->{dbos} = _dbos_parse($self->_body);
    }
    elsif ($r eq 'Y') {   # dbos data tuple
        my $body = $self->_body;
        Carp::croak("'Y' before 'T'") unless $rq->{res};
        Carp::croak("'Y' before 'X'") unless $self->{dbos};
        # #951: after a CHAR or VARCHAR decode error, read and drop the rest
        # of the rows. The error goes to the caller at 'Z'. A die here would
        # end the read mid-answer, and the recovery sends a cancel; a close
        # mid-answer restarts NPS 7.2 (#188).
        return '' if defined $self->{char_err};
        # #951: an early end of a stream drops the rest of the rows unread,
        # so they are not decoded: a row that the caller never fetches must
        # never raise a decode error (coordinator rule).
        return '' if $self->{discard_rows};
        my $row = eval {
            _dbos_decode($self->{dbos}, $body, scalar @{ $rq->{res}{columns} },
                $self->{char_varchar_encoding}, $self->{json_encoding});
        };
        if (!$row) {
            my $e = $@;
            die $e unless ref $e eq 'HASH' && defined $e->{col};    # a malformed row
            $self->{char_err} = $self->_decode_err_text($e);
            return '';
        }
        push @{ $rq->{res}{rows} }, $row;
        return 'row';
    }
    elsif ($r eq 'C') {   # CommandComplete: tag like "INSERT 0 5"
        my $tag = $self->_body;
        # #862: the statement ended without an error, so an unload file
        # that it created is a good result: a later failure in the same
        # text must not remove it.
        $self->{unload_created} = [];
        $tag =~ s/\0.*$//s;
        $self->{status_message} = $tag;    # section 6: the command tag of the last completed statement
        $self->_note_tx_tag($tag);
        my ($th) = split ' ', uc $tag;
        $self->_commit_notice($q, $th // '');
        $self->_check_commit_tag($q, $tag);
        $q->{after_commit} = ($th // '') eq 'COMMIT' ? 1 : 0;
        if ($tag eq '*ABORT STATE*') {
            # #237: the server ignored this statement in a failed
            # transaction. It must never read as success. Normally the
            # driver refuses the statement before the send; this catches
            # a failed transaction that the driver did not see (for
            # example an NZPLSQL procedure that caught its own error).
            # #282: read on to 'Z' (the raise comes there): a later
            # COMMIT of the text ends the transaction on the server, with
            # a "COMMIT ignored" notice, and its tag must reach the state.
            $q->{abort_state} = 1;
        }
        my $count = -1;
        if    ($tag =~ /^INSERT \d+ (\d+)/)      { $count = $1 }
        elsif ($tag =~ /^(?:UPDATE|DELETE) (\d+)/) { $count = $1 }
        # #635: one call gives ONE count, the TOTAL of its INSERT, UPDATE
        # and DELETE statements (owner rule, as the Go driver). Only
        # those statements have a count. Before, it was the count of the
        # last of them, so "insert 3; update 2; select 1" gave 2.
        $self->{last_update_count} = ($self->{last_update_count} < 0 ? 0 : $self->{last_update_count}) + $count
            if $count >= 0;
        # #237: each CommandComplete ends one statement (live NPS 7.2 and
        # 11.2: "SELECT 1; SELECT 2" gives T D C T D C Z). The old code
        # kept only the last row descriptor, so earlier results were lost.
        $rq->{res} //= {};
        @{ $rq->{res} }{qw(tag update_count)} = ($tag, $count);
        push @{ $rq->{results} }, $rq->{res};
        $rq->{res} = undef;
    }
    elsif ($r eq 'E') {
        # Server error. Drain to ReadyForQuery BEFORE croaking, or the
        # connection desyncs one message per statement (found live).
        my $emsg = $self->_body;
        $emsg =~ s/\0.*$//s;
        $emsg =~ s/^\s+|\s+$//g;
        $self->_commit_notice($q, '');    # #282: the notice ends with its statement
        # #237: an error inside a transaction aborts it on the server.
        $self->{tx_failed} = 1 if $self->{in_tx};
        $self->{server_error} = 1;
        $self->{failed_statement} = @{ $rq->{results} } + 1;    # for query_multi
        delete $self->{parser_abort};    # B2: the 'E' is the error of the abort
        $self->_drain_to_ready;
        # #292: after a failed local-file load, give the local reason
        # with the server text (the connection stays open).
        Carp::croak(_load_fail_text(delete $self->{load_fail}, $emsg))
            if $self->{load_fail};
        Carp::croak($emsg);
    }
    elsif ($r eq 'N') {
        # #282: NPS answers the COMMIT of a transaction that the server
        # aborted with this notice and the tag COMMIT, and rolls back.
        (my $n = $self->_body) =~ s/\0.*$//s;
        $self->_add_notice($n);    # #984
        if ($n =~ /COMMIT ignored/i) {
            $n =~ s/^\s*NOTICE:\s*//;
            $n =~ s/^\s+|\s+$//g;
            $q->{notice} = $n;
            $q->{after_notice} = $n if $q->{after_commit};
        }
    }
    elsif ($r =~ /[PL]/) { $self->_body }    # portal / log
    # ---- external-table data channel (REMOTESOURCE 'odbc') -------------
    elsif ($r eq 'u') { $rq->{unload_fh} = $self->_ext_unload_init }
    elsif ($r eq 'U') {
        Carp::croak("'U' before 'u'") unless $rq->{unload_fh};
        $self->_ext_unload_data($rq->{unload_fh});
        $rq->{unload_fh} = undef;
    }
    elsif ($r eq 'l') { $self->_ext_load_file }
    elsif ($r eq 'x') {
        $self->_read(4);
        # #292: after the client's own ERROR frame the server answers 'x'
        # (abort), then 'e', 'E' and 'Z': read on to 'Z'.
        # Batch B2 (found live by the Rust load run): a load whose bad rows
        # reach MAXERRORS gets the same answer, with no ERROR frame of the
        # client. A croak here stopped the read mid-answer: the recovery then
        # sent a cancel and closed the socket, and a close mid-answer can
        # restart NPS 7.2. So only note the abort and read on: the 'E' that
        # follows gives the server error, and a 'Z' with no 'E' raises at 'Z'.
        $self->{parser_abort} = 1 unless $self->{load_fail};
    }
    elsif ($r eq 'e') { $self->_ext_receive_log_file }
    else {
        Carp::croak('unexpected message type ' . sprintf('0x%02x', ord $r));
    }
    return '';
}

# #951, #1001: the text of a decode error ({ col, byte, at, kind }) of the
# current result. It names the column (number and name), the byte and its
# offset, and carries SQLSTATE 22021. Only a CHAR or VARCHAR error (no kind)
# names the char_varchar_encoding option: the other types are always UTF-8.
sub _decode_err_text {
    my ($self, $e) = @_;
    my $name = $self->{rq}{res}{columns}[ $e->{col} ]{name} // '';
    my $kind = $e->{kind} // 'a CHAR or VARCHAR';
    return sprintf('column %d (%s): the bytes of %s value are not valid UTF-8 '
        . '(invalid byte 0x%02x at byte offset %d)%s (SQLSTATE 22021)',
        $e->{col} + 1, $name, $kind, $e->{byte}, $e->{at},
        defined $e->{hint} ? "; $e->{hint}"
        : defined $e->{kind} ? '' : '; set char_varchar_encoding to the encoding of the database');
}

# #984: keep a NOTICE of the server for the caller (notices()). The rule of
# docs/session-settings.md 9.7 and of the Python driver: at most the last 100
# notices of one SQL text, at most MAX_NOTICE_BYTES in all (the oldest go
# first); the text without "NOTICE:", the NUL and the outer white space.
use constant { MAX_NOTICES => 100, MAX_NOTICE_BYTES => 1 << 20 };
sub _add_notice {
    my ($self, $n) = @_;
    $n =~ s/\A\s*NOTICE:\s*//;
    $n =~ s/^\s+|\s+$//g;
    # Notice text is diagnostic, so invalid UTF-8 never raises 22021. Decode
    # with replacement: each invalid byte becomes U+FFFD, and no raw byte
    # reaches the caller.
    require Encode;
    $n = Encode::decode('UTF-8', $n, Encode::FB_DEFAULT());
    my $list = $self->{notices} //= [];
    push @$list, _tail_bytes($n, MAX_NOTICE_BYTES);
    splice(@$list, 0, @$list - MAX_NOTICES) if @$list > MAX_NOTICES;
    # The limit counts bytes of UTF-8, not characters.
    my $total = 0;
    $total += _utf8_len($_) for @$list;
    $total -= _utf8_len(shift @$list) while $total > MAX_NOTICE_BYTES && @$list > 1;
}

sub _utf8_len { my $b = Encode::encode('UTF-8', $_[0]); return length $b }

# The last $max bytes of the UTF-8 form of $s, cut at a character boundary.
sub _tail_bytes {
    my ($s, $max) = @_;
    my $b = Encode::encode('UTF-8', $s);
    return $s if length $b <= $max;
    $b = substr($b, -$max);
    $b =~ s/\A[\x80-\xBF]+//;    # drop the rest of a cut character
    return Encode::decode('UTF-8', $b);
}

# #984: the NOTICE texts of the last SQL text (also of an open stream), in
# order, as a new array reference.
sub notices { return [ @{ $_[0]{notices} // [] } ] }

# After a server error: consume the stream up to ReadyForQuery so the
# connection stays usable for the next statement.
sub _drain_to_ready {
    my $self = shift;
    # DRAIN AFTER 'E' (review of PR #1120): the answer of a failed load can
    # hold a parser abort 'x', a log file 'e' and a file request 'l' after
    # the 'E'. They are not framed as type, marker, int32 length and body.
    # The old loop read them so, took a wrong length and hung or lost the
    # position. _drain_until reads every frame type of the load to 'Z'.
    my $ok = eval { $self->_drain_until(Time::HiRes::time() + ($self->{drain_timeout} // 60)) };
    if (!$ok) {
        # Not a complete answer: the position is not known, so the socket
        # cannot go on. The caller still raises the server error.
        warn "smartwire: WARNING - the answer after a server error did not end; closing the connection\n";
        $self->_close_quietly;
        return;
    }
    delete $self->{load_guard};
}

# ---- cancel and drain (#188) --------------------------------------------------

# Ask the server to stop the statement that runs on this connection. Call it
# from a signal handler (for example an alarm handler that does not die).
# It sends the NPS CancelRequest (int32 16, int32 80877102, backend pid, key)
# in plaintext on a new connection (NPS has no TLS on that connection; the
# request carries only the session key), and reads that connection until
# the server closes it, with ONE 5 s deadline for both. The statement then
# fails with "Query was cancelled." (or "Current transaction block is
# aborted ..." inside an NZPLSQL procedure). Returns 1 when the server took
# the request. When no statement runs it sends nothing and returns 0.
#
# #1066 (docs/session-settings.md 9.10.1): a cancel that reaches NPS after
# the 'Z' of the statement aborts an open transaction. So cancel() sends
# the request at once only when the reader waits on the server: no byte in
# the driver buffer, and a probe read of 5 ms finds none. Otherwise it HOLDS
# the cancel and returns 1: the reader takes the bytes that are already
# received, and the driver sends the cancel at the first probe miss or
# bound (see $HOLD_PROBE). At the 'Z' the held cancel is void, the driver
# sends nothing, and the statement ends as normal.
# Limit of Perl: the driver has no thread and no timer of its own (the
# alarm belongs to the caller). So the 30 s bound of a held cancel is
# checked each time the driver runs: at each message read, at each fetch,
# at finish, at disconnect, at ping and at the next statement. While the
# caller does not call the driver, a held cancel stays held.
sub cancel {
    my $self = shift;
    return 0 unless $self->{running} && $self->{busy} && $self->{s}
                 && defined $self->{backend_pid};
    $self->{user_cancel} = 1;
    return $self->_cancel_or_hold;
}

# #1066: send the cancel now, or hold it (rules of 9.10.1). Returns 1 when
# the request went out or is held, 0 when the send failed.
sub _cancel_or_hold {
    my $self = shift;
    return 1 if $self->{hold};    # held already: one cancel for one statement
    # A cancel for this statement went out already, or an external-table
    # load sends its file (the server reads, it sends no answer): at once.
    return $self->_send_cancel if $self->{cancel_sent} || $self->{ext_sending};
    if (length($self->{rbuf} // '') - ($self->{rpos} // 0) <= 0) {
        # No buffered byte. The probe read appends to the buffer, so it
        # loses no byte. A miss means that the reader waits on the server.
        my $got = $self->_probe_read($HOLD_PROBE);
        return $self->_send_cancel unless defined $got && $got > 0;
    }
    $self->{hold} = { t0 => Time::HiRes::time(), bytes => 0, spent => 0 };
    return 1;
}

# #1066: one non-blocking read into the buffer, with a wait of at most
# $wait seconds for the first byte. Returns the byte count (above 0), 0 at
# EOF, -1 when no byte came in time, undef at a socket error. The bytes are
# appended in place, so no byte is lost or reordered, also when a signal
# handler dies here. The guard object restores the blocking mode of the
# socket on every way out. On TLS a readable socket can hold no data byte
# (a partial record), so the probe is a real read, never only a select.
sub _probe_read {
    my ($self, $wait) = @_;
    my $s = $self->{s} or return undef;
    my $fd = fileno $s;
    return undef unless defined $fd && $fd >= 0;    # an in-memory handle (tests)
    $self->{rbuf} //= '';
    my $end = Time::HiRes::time() + $wait;
    my $guard = Smart::Wire::Client::NonBlocking->new($s);
    while (1) {
        my $got = $s->sysread($self->{rbuf}, 65536, length $self->{rbuf});
        return $got if defined $got;
        next if $!{EINTR};
        return undef unless $!{EAGAIN} || $!{EWOULDBLOCK};
        my $left = $end - Time::HiRes::time();
        return -1 if $left <= 0;
        my $rin = '';
        vec($rin, $fd, 1) = 1;
        select($rin, undef, undef, $left);    # a signal ends it early: read again
    }
}

# #1066: the reader needs bytes from the socket while a cancel is held.
# Send the cancel when a bound has passed or the probe finds no byte.
# Returns 1 to go on (bytes arrived, or the cancel went out), 0 at EOF or a
# socket error.
sub _hold_read {
    my $self = shift;
    my $h = $self->{hold} or return 1;
    my $now = Time::HiRes::time();
    if ($h->{bytes} >= $HOLD_MAX_BYTES || $h->{spent} >= $HOLD_MAX_READ
        || $now - $h->{t0} >= $HOLD_HARD_CAP) {
        $self->_release_hold;
        return 1;
    }
    my $got = $self->_probe_read($HOLD_PROBE);
    $h->{spent} += Time::HiRes::time() - $now;
    return 0 unless defined $got && $got != 0;
    if ($got > 0) {
        $h->{bytes} += $got;
        $self->{last_data} = Time::HiRes::time() if defined $self->{last_data};
        return 1;
    }
    $self->_release_hold;    # a miss: the reader waits on the server
    return 1;
}

# #1066: the wall-clock bound of a held cancel. The driver has no timer, so
# each entry of the driver checks it (see cancel()).
sub _hold_deadline {
    my $self = shift;
    my $h = $self->{hold} or return;
    $self->_release_hold if Time::HiRes::time() - $h->{t0} >= $HOLD_HARD_CAP;
}

# #1066: public form of the check, for a caller that pauses a streamed
# fetch for a long time: it sends a cancel that is held for 30 s or more.
sub check_held_cancel { $_[0]->_hold_deadline; return $_[0]{hold} ? 1 : 0 }

# #1066: the held cancel goes out now. Inside the drain of an interrupted
# statement the send starts the drain deadline (9.10: only a cancel that was
# really sent starts it).
sub _release_hold {
    my $self = shift;
    delete $self->{hold} or return 0;
    my $ok = $self->_send_cancel;
    if ($self->{in_recover}) {
        my $now = Time::HiRes::time();
        $self->{drain_deadline} = $now + $DRAIN_SECONDS;
        $self->{resend_at}      = $now + $DRAIN_SECONDS / 2;
    }
    return $ok;
}

# #1066: the next unread byte of the answer stream, or '' when none comes
# within $wait seconds. It reads nothing out of the buffer.
sub _peek_byte {
    my ($self, $wait) = @_;
    my $have = sub { length($self->{rbuf} // '') - ($self->{rpos} // 0) };
    $self->_probe_read($wait) if $have->() <= 0;
    return $have->() > 0 ? substr($self->{rbuf}, $self->{rpos}, 1) : '';
}

# #1066: read the late answer of a cancel: 'E' then 'Z' (measured on NPS
# 11.2: the server sends both when the cancel reaches a session that is idle
# in a transaction). Returns the server text. An 'E' with no 'Z' after it
# leaves the stream position unknown: close and raise.
sub _take_late_error {
    my $self = shift;
    my $deadline = Time::HiRes::time() + CANCEL_SECONDS;
    local @$self{qw(drain_deadline resend_at early_end)} = (undef, undef, 0);
    my $guard = Smart::Wire::Client::NonBlocking->new($self->{s});
    my $text;
    for my $want ('E', 'Z') {
        my $ok = $self->_fill_until(9, $deadline)
              && substr($self->{rbuf}, $self->{rpos}, 1) eq $want;
        my $len = $ok ? unpack('l>', substr($self->{rbuf}, $self->{rpos} + 5, 4)) : -1;
        $ok &&= $len >= 0 && $len <= MAX_MESSAGE && $self->_fill_until(9 + $len, $deadline);
        unless ($ok) {
            undef $guard;
            $self->_close_quietly;
            Carp::croak("malformed server message: a late cancel error without ReadyForQuery; "
                . 'the connection is closed');
        }
        $self->_take(9);
        my $body = $self->_take($len);
        $text = $body if $want eq 'E';
    }
    $text =~ s/\0.*$//s;
    $text =~ s/^\s+|\s+$//g;
    return $text;
}

# #1066: the late cancel aborted the transaction on the server. Mark it
# failed, so that commit raises 40000 and reports no commit that the server
# did not do.
sub _late_cancel_marks_tx {
    my ($self, $text) = @_;
    warn "smartwire: WARNING - a cancel request reached the server after the statement had "
       . "ended; server: $text" . ($self->{in_tx} ? '; the open transaction is aborted' : '') . "\n";
    $self->{tx_failed} = 1 if $self->{in_tx};
}

# #1066: between statements: read a late cancel answer that is already
# here. It looks without a wait. The connection stays open.
sub _absorb_late_cancel {
    my $self = shift;
    return unless $self->{cancel_sent} && $self->{s} && !$self->{busy};
    for (1 .. 2) {    # at most the first cancel and its one repeat
        last unless $self->_peek_byte(0) eq 'E';
        $self->_late_cancel_marks_tx($self->_take_late_error);
    }
    $self->{cancel_sent} = 0;
}

# #1066: after the 'Z' of a statement that ended with no error, inside a
# transaction, with a cancel sent: wait at most $LATE_ERROR_WAIT for the
# late 'E'. Returns the error to raise, or undef when no late answer came.
sub _late_cancel_error {
    my $self = shift;
    return undef unless $self->_peek_byte($LATE_ERROR_WAIT) eq 'E';
    my $text = $self->_take_late_error;
    $self->{cancel_sent} = 0;
    $self->_late_cancel_marks_tx($text);
    return Smart::Wire::Client::Error->new('the statement ended, but its cancel request '
        . 'reached the server after the end: the server aborted the open transaction; roll '
        . "back; server: $text (SQLSTATE 57014)\n");
}

sub _send_cancel {
    my $self = shift;
    # #1066: only one cancel send runs at one time (a signal handler can
    # call cancel() while a send waits for its EOF).
    return 1 if $self->{cancel_sending};
    local $self->{cancel_sending} = 1;
    local $SIG{PIPE} = 'IGNORE';    # a closed peer gives EPIPE, not a dead process
    my $deadline = Time::HiRes::time() + CANCEL_SECONDS;
    my $c = IO::Socket::INET->new(PeerAddr => $self->{peer_ip} // $self->{host},
                                  PeerPort => $self->{peer_port} // $self->{port},
                                  Proto => 'tcp', Timeout => CANCEL_SECONDS);
    unless ($c) { warn "smartwire: WARNING - the cancel request failed: $!\n"; return 0 }
    my $ok = 0;
    if ((syswrite($c, pack('l> l> l> l>', 16, CANCEL_REQUEST_CODE,
                           $self->{backend_pid}, $self->{backend_key})) // 0) == 16) {
        # #1066: from here the server can have the request, so its late
        # answer is possible until the next statement has looked for it.
        $self->{cancel_sent} = 1;
        # Read to EOF: the server closes this connection after it has applied
        # the cancel. Without this wait a late cancel can stop the NEXT
        # statement of this session.
        my $sel = IO::Select->new($c);
        while ((my $left = $deadline - Time::HiRes::time()) > 0) {
            next unless $sel->can_read($left);
            my $got = sysread($c, my $junk, 512);
            next if !defined $got && $!{EINTR};
            if (!$got) { $ok = 1; last }
        }
        warn "smartwire: WARNING - the server did not close the cancel connection within "
           . CANCEL_SECONDS . " s\n" unless $ok;
    }
    close $c;
    return $ok;
}

# A die while the statement ran: cancel, drain to 'Z' within ONE deadline,
# roll back a transaction that a cancelled BEGIN or COMMIT left open, and
# close only if that fails or the position is not known.
# Returns the caller's pending alarm (seconds) and the signals that arrived
# during the drain; query() restores the alarm and raises the signals again.
sub _recover {
    my ($self, $sql) = @_;
    my @noted;    # a second interrupt waits until the drain has ended
    local $SIG{ALRM} = sub { push @noted, 'ALRM' };
    local $SIG{INT}  = sub { push @noted, 'INT' };
    my $old_alarm = alarm 0;
    $self->_recover_drain($sql);
    return ($old_alarm, @noted);
}

sub _recover_drain {
    my ($self, $sql) = @_;
    # Owner rule (#816, review of PR #827): an early end of a stream never
    # sends a cancel, also after an error that is not a timeout (a decode
    # error). It only drains to 'Z', and closes after the deadline.
    my $cancel = defined $self->{backend_pid} && !$self->{early_end};
    if (!defined $self->{resync}) {
        warn "smartwire: WARNING - interrupted where the stream position is not known; "
           . "closing the connection\n";
        # #1066: the statement still runs on the server, and NPS 7.2
        # restarts when a client closes under a running query (#188). So
        # the cancel goes out first; the send waits until the server has
        # applied it.
        delete $self->{hold};
        $self->_send_cancel if $cancel;
        $self->_close_quietly;
        return;
    }
    $self->{rpos} = $self->{resync};      # skip the rest of a framed message
    my $start = Time::HiRes::time();
    local $self->{in_recover} = 1;
    local $self->{drain_q} = $self->{q};    # the drain applies the verdict rules to this text
    # At half the deadline, send the cancel once more: a first cancel can be
    # lost (sent before the query started, or ignored). Close only at the end.
    local @$self{qw(drain_deadline resend_at)} = ($start + $DRAIN_SECONDS, undef);
    if ($cancel && $self->{cancel_sent}) {
        # A cancel for this statement went out already: send at once (9.10.1).
        delete $self->{hold};
        $self->_send_cancel;
        $self->{resend_at} = $start + $DRAIN_SECONDS / 2;
    }
    elsif ($cancel) {
        # #1066: the complete answer can be here already (in the driver
        # buffer or in the socket). A cancel sent now would reach the
        # server after the 'Z' and abort an open transaction. So hold the
        # cancel: the drain takes the bytes that are already received, and
        # the cancel goes out at the first probe miss or bound
        # (_hold_read). Only that send starts the drain deadline.
        $self->{hold} //= { t0 => $start, bytes => 0, spent => 0 };
        $self->{drain_deadline} = undef;
    }
    my $ok = eval { $self->_drain_until($start + $DRAIN_SECONDS) };
    $self->{resend_at} = undef;
    $self->{drain_q} = undef;    # the tags below are not tags of the text
    # #1066: the cancel crossed the complete answer. Inside a transaction
    # the server then sends a late 'E' and 'Z': read them, or the ROLLBACK
    # below (or the next statement) reads them as its own answer.
    if ($ok && $self->{cancel_sent} && $self->{in_tx} && !$self->{drain_error}) {
        $ok = eval {
            if ($self->_peek_byte($LATE_ERROR_WAIT) eq 'E') {
                $self->_late_cancel_marks_tx($self->_take_late_error);
                $self->{cancel_sent} = 0;
            }
            1;
        };
    }
    if ($ok && $self->_rollback_needed($sql)) {
        my $s = $self->{s};
        $self->{drain_deadline} = Time::HiRes::time() + CANCEL_SECONDS;
        $ok = eval { $self->_absorb_late_cancel; 1 }
           && (print {$s} "P\xff\xff\xff\xffROLLBACK\0") && $s->flush
           && eval { $self->_drain_until($self->{drain_deadline}) };
    }
    return if $ok;
    return unless $self->{s};    # closed already, with its own error
    warn "smartwire: WARNING - the cancelled statement did not end within $DRAIN_SECONDS s; "
       . "closing the connection\n";
    $self->_close_quietly;
}

# #282: bind a "COMMIT ignored" notice to its COMMIT, at the tag or error
# that ends a statement ($th: the first word of the tag, '' for an error).
# A notice before the tag belongs to that statement: it counts when the tag
# is COMMIT. A notice right after a COMMIT tag belongs to that COMMIT, unless
# the statement that ends now could send such a notice itself (a COMMIT, or
# a SELECT, CALL or EXECUTE that runs a procedure) or the count is not known:
# then the driver misses it, and never invents a 40000.
sub _commit_notice {
    my ($self, $q, $th) = @_;
    my $before = delete $q->{notice};
    my $after  = delete $q->{after_notice};
    if (defined $before && $th eq 'COMMIT') { $q->{ignored} //= $before; return }
    return unless defined $after;
    my $h = $q->{heads};
    my $head = $h && $q->{aligned} ? $h->[$q->{ntags}] : undef;
    $q->{ignored} //= $after
        if defined $head && $head ne '' && $head !~ /\A(?:SELECT|CALL|EXEC|EXECUTE|WITH|COMMIT)\z/;
}

# #256: step the statement count with each command tag, and note a COMMIT
# statement that the server answered with ROLLBACK.
sub _check_commit_tag {
    my ($self, $q, $tag) = @_;
    my $i = $q->{ntags}++;
    my $h = $q->{heads};
    return unless $h && $q->{aligned};
    if ($i > $#$h || !_tag_fits($h->[$i], $tag)) { $q->{aligned} = 0; return }
    my ($th) = split ' ', uc $tag;
    $q->{rollback_tag} = $i if $h->[$i] eq 'COMMIT' && ($th // '') eq 'ROLLBACK';
}

sub _note_tx_tag {
    my ($self, $tag) = @_;
    my $t = uc $tag; $t =~ s/^\s+|\s+$//g;
    $self->{tx_tag} = $t if $t =~ /^(?:BEGIN|COMMIT|ROLLBACK)$/;
    # #237: the transaction state follows the tags in stream order, so
    # "BEGIN; SELECT 1/0" ends with an open, failed transaction.
    if    ($t eq 'BEGIN')                       { @$self{qw(in_tx tx_failed)} = (1, 0) }
    elsif ($t eq 'COMMIT' || $t eq 'ROLLBACK')  { @$self{qw(in_tx tx_failed)} = (0, 0) }
    elsif ($t eq '*ABORT STATE*')               { @$self{qw(in_tx tx_failed)} = (1, 1) }
}

sub _rollback_needed {
    my ($self, $sql) = @_;
    my $tag = $self->{tx_tag} // '';
    return 1 if $tag eq 'BEGIN';
    return ($sql =~ /^\s*COMMIT\b/i && $tag ne 'COMMIT' && $tag ne 'ROLLBACK') ? 1 : 0;
}

# Read standard messages to 'Z' before $deadline. 1 at 'Z'; 0 at the
# deadline, at EOF, or at a message whose framing is not standard.
sub _drain_until {
    my ($self, $deadline) = @_;
    my $s = $self->{s};
    my $was_blocking = $s->blocking;
    $s->blocking(0);
    my $ok = eval {
        while (1) {
            $self->_fill_until(1, $deadline) or return 0;
            my $t = substr($self->{rbuf}, $self->{rpos}, 1);
            # DRAIN TYPES (review of PR #1120): a load can send the parser
            # abort 'x', a log file 'e' and a file request 'l', and these are
            # not framed like the standard messages. A drain that stopped at
            # them closed the socket in the middle of the answer (#188) after
            # a timeout or a die from an alarm handler. Read them as _step
            # does, to a null sink, and read on to 'Z'.
            if ($t eq 'x') { $self->_fill_until(9, $deadline) or return 0; $self->_take(9); next }
            if ($t eq 'e') { $self->_drain_log_frame($deadline) or return 0; next }
            if ($t eq 'l') { $self->_drain_load_request($deadline) or return 0; next }
            return 0 if index(STANDARD_TYPES, $t) < 0;
            $self->_fill_until(9, $deadline) or return 0;
            my $len = unpack('l>', substr($self->{rbuf}, $self->{rpos} + 5, 4));
            return 0 if $len < 0 || $len > MAX_MESSAGE;
            $self->_fill_until(9 + $len, $deadline) or return 0;
            $self->_take(9);
            my $body = $self->_take($len);
            # #1066: the drain applies the verdict rules of the main loop
            # (_step) to the text that it drains: the statement count, a
            # COMMIT that the server answered with ROLLBACK (#256) and the
            # "COMMIT ignored" notice (#282). Without them a drained COMMIT
            # that rolled back was not reported as rolled back (40000).
            my $q = $self->{drain_q};
            $q->{after_commit} = 0 if $q && $t !~ /[NLC]/;
            if ($t eq 'C') {
                (my $tag = $body) =~ s/\0.*$//s;
                $self->_note_tx_tag($tag);
                if ($q) {
                    my ($th) = split ' ', uc $tag;
                    $self->_commit_notice($q, $th // '');
                    $self->_check_commit_tag($q, $tag);
                    $q->{after_commit} = ($th // '') eq 'COMMIT' ? 1 : 0;
                }
            }
            elsif ($t eq 'N' && $q) {
                (my $n = $body) =~ s/\0.*$//s;
                $self->_add_notice($n);
                if ($n =~ /COMMIT ignored/i) {
                    $n =~ s/^\s*NOTICE:\s*//;
                    $n =~ s/^\s+|\s+$//g;
                    $q->{notice} = $n;
                    $q->{after_notice} = $n if $q->{after_commit};
                }
            }
            elsif ($t eq 'E') {
                # #237: a cancelled statement inside a transaction aborts it.
                $self->{tx_failed} = 1 if $self->{in_tx};
                $self->{drain_error} = 1;
                $self->_commit_notice($q, '') if $q;
            }
            if ($t eq 'Z') {
                $self->{busy} = 0;
                delete $self->{hold};    # #1066: complete answer: the held cancel is void
                $q->{ignored} //= delete $q->{after_notice} if $q && defined $q->{after_notice};
                return 1;
            }
        }
    };
    $s->blocking($was_blocking) if $self->{s};
    return $ok;
}

# The drain reads a log file frame 'e' to nowhere: type, marker, int32
# length and directory, name to NUL, int32 type, then chunks (int32 length
# and data) to a length 0. It takes each part as it comes. 1 at the end of
# the frame, 0 at the deadline, at EOF or at a framing that is not valid.
sub _drain_log_frame {
    my ($self, $deadline) = @_;
    $self->_fill_until(9, $deadline) or return 0;
    my $dlen = unpack('l>', substr($self->{rbuf}, $self->{rpos} + 5, 4));
    return 0 if $dlen < 0 || $dlen > MAX_EXT_NAME();
    $self->_take(9);
    $self->_fill_until($dlen, $deadline) or return 0;
    $self->_take($dlen);
    $self->_drain_cname($deadline) or return 0;
    $self->_fill_until(4, $deadline) or return 0;
    $self->_take(4);
    my $dropped = 0;
    while (1) {
        $self->_fill_until(4, $deadline) or return 0;
        my $n = unpack('l>', $self->_take(4));
        if ($n == 0) {
            # The drain gives up the statement, so the server log goes to
            # nowhere. A DEBUG line says so: a log that vanishes must leave a trace.
            my $log = $Smart::Wire::Load::LOG;
            $log->('debug', "the drain dropped a server log file of $dropped bytes") if ref $log eq 'CODE';
            return 1;
        }
        return 0 if $n < 0 || $n > MAX_MESSAGE;
        $self->_fill_until($n, $deadline) or return 0;
        $self->_take($n);
        $dropped += $n;
    }
}

# A NUL-terminated name in the drain, up to MAX_EXT_NAME bytes.
sub _drain_cname {
    my ($self, $deadline) = @_;
    while (1) {
        my $at = index($self->{rbuf}, "\0", $self->{rpos});
        if ($at >= 0) { $self->_take($at - $self->{rpos} + 1); return 1 }
        my $have = length($self->{rbuf}) - $self->{rpos};
        return 0 if $have > MAX_EXT_NAME();
        $self->_fill_until($have + 1, $deadline) or return 0;
    }
}

# A file request 'l' that reaches the drain: the statement is given up, so
# the driver answers with its version and then the EXTAB_ERROR frame (#292).
# The server then ends the load with 'x', 'e', 'E' and 'Z', which the drain
# reads.
sub _drain_load_request {
    my ($self, $deadline) = @_;
    $self->_fill_until(9, $deadline) or return 0;
    $self->_take(9);                                  # type, marker, pad
    $self->_drain_cname($deadline) or return 0;
    $self->_fill_until(4, $deadline) or return 0;
    $self->_take(4);                                  # host version
    $self->_drain_write(pack('N', 1), $deadline) or return 0;
    $self->_fill_until(8, $deadline) or return 0;
    $self->_take(8);                                  # format and block size
    return $self->_drain_write(EXTAB_ERROR_FRAME, $deadline);
}

# Write all bytes on the non-blocking socket of the drain before $deadline.
sub _drain_write {
    my ($self, $bytes, $deadline) = @_;
    my $s = $self->{s};
    local $SIG{PIPE} = 'IGNORE';
    my $sel = IO::Select->new($s);
    while (length $bytes) {
        my $left = $deadline - Time::HiRes::time();
        return 0 if $left <= 0;
        next unless $sel->can_write($left);
        my $n = syswrite($s, $bytes);
        if (!defined $n) { next if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR}; return 0 }
        substr($bytes, 0, $n, '');
    }
    return 1;
}

sub _fill_until {
    my ($self, $n, $deadline) = @_;
    my $s = $self->{s};
    my $sel = IO::Select->new($s);
    while (length($self->{rbuf}) - $self->{rpos} < $n) {
        # #1066: a cancel is held: take the bytes that are already here.
        # No deadline runs yet; the send of the cancel starts it.
        if ($self->{hold}) {
            $self->_hold_read or return 0;
            next;
        }
        $deadline = $self->{drain_deadline} if defined $self->{drain_deadline};
        # #816 (review of PR #827): in an early end of a stream only silence
        # counts. Each read moves the deadline, so a long rest of rows is read
        # to its end and the socket never closes mid-answer (#188).
        if ($self->{early_end} && defined $self->{last_data}) {
            my $d = $self->{last_data} + $self->{drain_timeout};
            $deadline = $d if $d > $deadline;
        }
        if ($self->{rpos} > 65536) {    # compact: a long drain must not grow the buffer
            ($self->{rbuf}, $self->{rpos}, $self->{resync}) = (
                substr($self->{rbuf}, $self->{rpos}), 0,
                defined $self->{resync} ? $self->{resync} - $self->{rpos} : undef);
        }
        if (defined $self->{resend_at} && Time::HiRes::time() >= $self->{resend_at}) {
            $self->{resend_at} = undef;
            $self->_send_cancel;
        }
        my $left = $deadline - Time::HiRes::time();
        return 0 if $left <= 0;
        if (defined $self->{resend_at}) {
            my $r = $self->{resend_at} - Time::HiRes::time();
            $left = $r if $r < $left;
            $left = 0.001 if $left <= 0;
        }
        my $pending = $s->can('pending') ? $s->pending : 0;
        next unless $pending || $sel->can_read($left);
        my $got = $s->sysread($self->{rbuf}, 65536, length $self->{rbuf});
        if (!defined $got) {
            next if $!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK};
            return 0;
        }
        return 0 unless $got;
        $self->{last_data} = Time::HiRes::time();
    }
    return 1;
}

sub _close_quietly {
    my $self = shift;
    # #1066 (9.10.1): a close that comes before the 'Z' sends a held cancel
    # first. The statement can still run on the server, and NPS 7.2 restarts
    # when a client closes under a running query (#188).
    if (delete $self->{hold} and $self->{s} && !$self->{link_lost}
        && defined $self->{backend_pid}) {
        $self->_send_cancel;
    }
    my $s = delete $self->{s};
    close $s if $s;
    $self->{busy} = 0;
    # #237: the server rolls back an open transaction when the session ends.
    # Record that one was open, so a later commit can say so.
    $self->{closed_in_tx} = 1 if $self->{in_tx};
    @$self{qw(in_tx tx_failed)} = (0, 0);
}

# DDL/DML helper: returns the affected-row count (0 when the tag has none).
# For a multi-statement text it is the TOTAL of its INSERT, UPDATE and DELETE
# counts (#635).
sub do {
    my ($self, $sql) = @_;
    $self->query($sql);
    my $n = $self->{last_update_count};
    return $n < 0 ? 0 : $n;
}

# Injection-safe '?' parameter binding by client-side interpolation (NPS's
# simple-query channel has no server-side binds). Strings are single-quoted
# with every quote doubled — on NPS a backslash is a literal character, so
# quote-doubling is the complete defence. Placeholders inside string
# literals, quoted identifiers and comments are left untouched (#80).
sub query_params {
    my ($self, $sql, @params) = @_;
    return $self->query(render_params($sql, @params));
}

# The indexes of the code characters of the SQL text (a character outside
# literals, quoted names and comments; a literal or a quoted name counts once,
# at its opening quote), or with $only the indexes of that one character.
# Blanks are not code. Block comments nest and the scanner counts the depth,
# as NPS does. Returns (undef, $message) for an unterminated literal, quoted
# identifier or block comment. The one statement scanner for the render of
# '?' and for the check of the catalog text (#944).
sub _code_positions {
    my ($sql, $only) = @_;
    my @pos;
    my ($i, $n) = (0, length $sql);
    while ($i < $n) {
        my $c = substr($sql, $i, 1);
        if ($c eq "'" || $c eq '"') {
            my $j = $i + 1;
            while (1) {
                my $k = index($sql, $c, $j);
                if ($k < 0) {
                    my $kind = $c eq "'" ? 'string literal' : 'quoted identifier';
                    return (undef, "unterminated $kind at offset $i");
                }
                if ($k + 1 < $n && substr($sql, $k + 1, 1) eq $c) { $j = $k + 2; next }
                push @pos, $i unless defined $only;
                $i = $k + 1;
                last;
            }
        }
        elsif ($c eq '-' && substr($sql, $i, 2) eq '--') {
            # NPS ends a '--' comment at the first CR or LF (live on NPS 7.2
            # and 11.2: 'SELECT 1 AS a --x' CR ', 2 AS b' gives two columns).
            # A scan to LF alone would read the code after a bare CR as
            # comment: a '?' there would not be bound, and a quote there
            # would hide a bound value from the literal scan.
            pos($sql) = $i;
            $i = $sql =~ /\G--[^\r\n]*[\r\n]?/gc ? pos($sql) : $n;
        }
        elsif ($c eq '/' && substr($sql, $i, 2) eq '/*') {
            my $end = _block_comment_end($sql, $i);
            return (undef, "unterminated /* comment at offset $i") if $end < 0;
            $i = $end;
        }
        else {
            push @pos, $i if defined $only ? $c eq $only : $c !~ /\s/;
            $i++;
        }
    }
    return (\@pos, undef);
}

# Indexes of each '?' outside '...' literals, "..." identifiers (both with
# doubled-quote escapes), -- comments and /* */ comments (#80). An
# unterminated literal, identifier or block comment croaks. A nested block
# comment is one comment: NPS nests them.
sub _placeholder_positions {
    my ($sql) = @_;
    my ($pos, $why) = _code_positions($sql, '?');
    Carp::croak($why) unless $pos;
    return @$pos;
}

# Render '?' placeholders as literals (#80). A plain function, for tests.
sub render_params {
    my ($sql, @params) = @_;
    my ($out, $prev, $p) = ('', 0, 0);
    for my $i (_placeholder_positions($sql)) {
        Carp::croak('parameter ' . ($p + 1) . ' not supplied') if $p >= @params;
        $out .= substr($sql, $prev, $i - $prev) . _literal($params[$p++]);
        $prev = $i + 1;
    }
    $out .= substr($sql, $prev);
    Carp::croak(scalar(@params) . " parameters supplied but $p placeholders")
        if $p != @params;
    return $out;
}

# A typed parameter (#484): { value => $v, type => 'text' } always goes as
# quoted text; { value => $v, type => 'number' } goes bare when it is a
# number. DBI bind_param uses this for its SQL type.
sub _literal {
    my $v = shift;
    my $type = '';
    if (ref $v eq 'HASH') { ($v, $type) = ($v->{value}, $v->{type} // '') }
    return 'NULL' unless defined $v;
    # #484: the old rule sent every value that LOOKS like a number bare, so
    # the string '02134' was stored as 2134 and '1e5' as 100000. Now only a
    # Perl number goes bare: a scalar with a numeric value and no string
    # value (the rule of JSON::PP). A string always goes quoted; NPS converts
    # a quoted number where the column or operator needs a number.
    # (#113) ASCII [0-9] only: \d also matches Unicode digits (U+0661,
    # U+FF11) in a utf8-flagged string, and those must stay quoted text.
    my $is_num = $type eq 'number' ? 1 : $type eq 'text' ? 0 : _is_perl_number($v);
    # #533: a Perl double with no integer value: all its digits, not 15.
    my $is_dbl = $is_num && !ref $v && _is_perl_double($v);
    if ($is_dbl) { $v = _fmt_double($v); $v =~ s/^Infinity\z/Inf/ }
    if ($is_num && $v =~ /^-?(?:[0-9]+|[0-9]*\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z/) {
        # #677: NPS reads a bare number as NUMERIC first. A double with 17
        # digits and a large or small exponent (1.2345678901234567e+38,
        # DBL_MAX, DBL_MIN) then fails with "make_const: numeric value out of
        # range". The cast sends the text to the float8 input, which reads it
        # back bit for bit. JDBC does the same (#268/#358). A Perl double
        # and any number text with an exponent go as the cast; an integer
        # and a plain decimal stay bare, so NUMERIC keeps its exact digits.
        return " CAST('$v' AS DOUBLE PRECISION)" if $is_dbl || $v =~ /[eE]/;
        return " $v";
    }
    # The simple-query wire message is the SQL text followed by a single
    # trailing NUL, so the appliance reads the query as a NUL-terminated
    # string. A parameter value containing "\0" would truncate the rendered
    # SQL at that byte -- silently dropping everything after it, including
    # the closing quote and any trailing predicate an application relies on
    # for authorization. That's a NUL-truncation injection vector, so it is
    # refused rather than passed through.
    Carp::croak("parameter value contains a NUL byte, which would truncate the query on the wire")
        if index($v, "\0") >= 0;
    (my $q = $v) =~ s/'/''/g;
    return "'$q'";
}

sub _is_perl_double {
    require B;
    my $flags = B::svref_2object(\$_[0])->FLAGS;
    return ($flags & B::SVp_NOK()) && !($flags & (B::SVp_IOK() | B::SVp_POK())) ? 1 : 0;
}

sub _is_perl_number {
    require B;
    my $flags = B::svref_2object(\$_[0])->FLAGS;
    return ($flags & (B::SVp_IOK() | B::SVp_NOK())) && !($flags & B::SVp_POK()) ? 1 : 0;
}

# ---- external tables ----------------------------------------------------------
# The appliance streams table data over THIS socket; the client reads/writes
# the local file named in the SQL's DATAOBJECT clause.

# ---- external-table path containment (GH #5) -------------------------------

# Record a containment refusal without disturbing the wire.
#
# It cannot be croaked where it happens: the external-table channel is
# mid-conversation, and abandoning it leaves the connection one message out of
# phase for every later statement (the same desync trap as surfacing a server 'E'
# without draining to 'Z'). So the refusal is recorded, the protocol carried to
# its normal end with the data discarded, and the statement failed once the server
# is ready again.
sub _ext_refuse {
    my ($self, $message) = @_;
    $self->{ext_refused} //= $message;   # keep the FIRST reason
    return undef;
}

# Resolve a server-supplied exttab path; undef when refused.
#
# Compares CANONICAL paths. A string-prefix test is worthless: it passes '..', an
# absolute path, a symlink pointing out, and a sibling directory that merely
# shares the prefix ('/allowedevil' vs '/allowed'). The path often does not exist
# yet (an unload creates it), so the PARENT is resolved and the file name
# re-attached.
sub _checked_ext_path {
    my ($self, $candidate) = @_;
    my $cfg = $self->{local_data_dir};
    return $candidate unless defined $cfg && length $cfg;

    require Cwd;
    require File::Basename;
    my $root = Cwd::realpath($cfg);
    return $self->_ext_refuse(
        "external-table containment: local_data_dir '$cfg' cannot be resolved")
        unless defined $root;

    # #466: a relative name resolves against local_data_dir, not the process
    # working directory. All drivers use the same rule.
    $candidate = "$root/$candidate" unless File::Spec->file_name_is_absolute($candidate);
    my $base = File::Basename::basename($candidate);
    return $self->_ext_refuse(
        "external-table path refused: the server asked for '$candidate', whose "
      . "final component is not a file name")
        if !length $base || $base eq '.' || $base eq '..';

    my $parent = File::Basename::dirname($candidate);
    my $preal  = Cwd::realpath($parent);
    return $self->_ext_refuse(
        "external-table path refused: the server asked for '$candidate', whose "
      . "directory cannot be resolved")
        unless defined $preal;

    my $resolved = "$preal/$base";
    (my $rtrim = $root) =~ s{/+$}{};
    unless ($resolved eq $rtrim || index($resolved, "$rtrim/") == 0) {
        return $self->_ext_refuse(
            "external-table path refused: the server asked for '$candidate', which "
          . "resolves to '$resolved', outside the configured local_data_dir "
          . "'$rtrim'. This is the GH #5 containment check; it fires when an "
          . "appliance (or something impersonating one) names a path outside the "
          . "allowlist.");
    }
    return $resolved;
}

# (#51) Open a path that _checked_ext_path approved.
# Returns ($fh, undef) or (undef, $reason). With local_data_dir unset this is the
# plain open the driver always did. With it set:
#   1. sysopen with O_NOFOLLOW, so a symlink at the final component fails
#      (ELOOP) instead of being followed;
#   2. check the OPENED handle, not the name: a FIFO is allowed, a regular file
#      must have link count 1 (a hard link to an outside file has 2 or more),
#      anything else is refused;
#   3. the kernel path of the opened handle must be inside the root, for a
#      write and a load (#98: a parent directory swapped after the check).
# A plain open failure returns ($fh undef, "cannot open ...: $!") with $! kept
# in the reason, so the callers keep their existing error text.
# The no-follow open flag, or 0 where the platform has none. Its own sub so a
# test can force the fallback.
sub _ext_nofollow_flag {
    return do { local $@; eval { Fcntl::O_NOFOLLOW() } } // 0;
}

# (#98) The path of an OPEN handle from the kernel: Linux /proc/self/fd/N, macOS
# fcntl F_GETPATH. undef when the platform has neither. Its own sub so a test
# can force the fallback.
sub _ext_fd_real_path {
    my ($self, $fh) = @_;
    my $fd = fileno($fh);
    return undef unless defined $fd;
    my $link = readlink("/proc/self/fd/$fd");
    return $link if defined $link;
    if ($^O eq 'darwin') {
        my $buf = "\0" x 1024;
        return undef unless fcntl($fh, 50, $buf);   # F_GETPATH
        $buf =~ s/\0.*//s;
        return length $buf ? $buf : undef;
    }
    return undef;
}

# (#109) Open $path component by component from a handle on the real
# local_data_dir, through /proc/self/fd/<dirfd>/<component> with O_NOFOLLOW
# (and O_DIRECTORY for the directories). A symlink anywhere below the root
# fails with ELOOP, so the open can never create a file outside the root.
# Returns (1, $fh) on success, (1, undef) with $! set on failure, and (0)
# when the walk does not apply (no /proc, or the path is not a plain
# descendant of the root).
sub _ext_walk_open {
    my ($self, $path, $flags) = @_;
    return (0) unless -d '/proc/self/fd';
    require Cwd;
    my $root = Cwd::realpath($self->{local_data_dir});
    return (0) unless defined $root;
    (my $prefix = $root) =~ s{/+$}{};
    $prefix .= '/';
    return (0) unless index($path, $prefix) == 0;
    my @comps = grep { length } split m{/}, substr($path, length $prefix);
    return (0) if !@comps || grep { $_ eq '.' || $_ eq '..' } @comps;
    my $nf  = $self->_ext_nofollow_flag;
    my $dir = do { local $@; eval { Fcntl::O_DIRECTORY() } } // 0;
    my $leaf = pop @comps;
    sysopen(my $d, $root, O_RDONLY | $nf | $dir) or return (1, undef);
    for my $c (@comps) {
        my $ok = sysopen(my $n, '/proc/self/fd/' . fileno($d) . "/$c", O_RDONLY | $nf | $dir);
        unless ($ok) { my $e = $!; close $d; $! = $e; return (1, undef) }
        close $d;
        $d = $n;
        unless (-d $d) { close $d; require POSIX; $! = POSIX::ENOTDIR(); return (1, undef) }
    }
    my $ok = sysopen(my $fh, '/proc/self/fd/' . fileno($d) . "/$leaf", $flags, 0666);
    my $e = $!;
    close $d;
    $! = $e;
    return (1, $ok ? $fh : undef);
}

# (#122) True when the real directory of $path is not the real root. An
# unresolvable directory counts as below, so the caller refuses.
sub _ext_below_subdir {
    my ($self, $path) = @_;
    require Cwd;
    require File::Basename;
    my $root = Cwd::realpath($self->{local_data_dir});
    my $dir  = Cwd::realpath(File::Basename::dirname($path));
    return 1 unless defined $root && defined $dir;
    s{/+$}{} for $root, $dir;
    return $dir ne $root;
}

# (#656, owner decision) The server names an unload or log path. Refuse a
# file that exists already: a silent replace could destroy any client file.
# The text starts with "external-table path refused", so the caller takes the
# refusal path and the protocol stays in step.
# (#656) A FIFO with no reader would block the open for ever. Every write
# open carries O_NONBLOCK: ENXIO then means "no reader", and the unload is
# refused (the statement drains to 'Z'). O_NONBLOCK is cleared after the
# open, so the writes block as normal.
sub _ext_no_reader {
    my ($path) = @_;
    return "external-table path refused: the FIFO '$path' has no reader, so the unload "
         . "cannot start. Start the reader first (#656)";
}

# (#656) O_NONBLOCK where the platform has it. Windows has no fcntl and no
# FIFO, so the flag is 0 there and nothing is cleared.
sub _ext_nonblock {
    return 0 if $^O eq 'MSWin32';
    require POSIX;
    return POSIX::O_NONBLOCK();
}

sub _ext_clear_nonblock {
    my ($fh) = @_;
    return 1 unless _ext_nonblock();
    require POSIX;
    my $fl = fcntl($fh, POSIX::F_GETFL(), 0);
    return defined $fl && fcntl($fh, POSIX::F_SETFL(), $fl & ~POSIX::O_NONBLOCK());
}

sub _ext_exists_refusal {
    my ($path) = @_;
    return "external-table path refused: the file '$path' exists already. The driver "
         . "does not replace a file unless you set the unload_overwrite option "
         . "(connect(unload_overwrite => 1) or \$client->unload_overwrite(1)) (#656)";
}

# (#656) Get or set the unload timestamp option. 0 (default). 1: an unload
# to a taken name writes NAME.YYYYMMDD-HHMMSS (then .2, .3). Overwrite wins.
sub unload_timestamp {
    my $self = shift;
    $self->{unload_timestamp} = $_[0] ? 1 : 0 if @_;
    return $self->{unload_timestamp} ? 1 : 0;
}

# (#656) Get or set the unload overwrite policy. 0 (default): an unload
# refuses a file that exists already. 1: an unload replaces it. A log file
# is never replaced.
sub unload_overwrite {
    my $self = shift;
    $self->{unload_overwrite} = $_[0] ? 1 : 0 if @_;
    return $self->{unload_overwrite} ? 1 : 0;
}

sub _open_ext_file {
    my ($self, $path, $write, $check_root, %opt) = @_;
    my $cfg = $self->{local_data_dir};
    my $replace = $write && $opt{replace} ? 1 : 0;
    my $fh;
    unless (defined $cfg && length $cfg) {
        unless ($write) {
            open($fh, '<', $path) or return (undef, "cannot open $path: $!");
            binmode $fh;
            return ($fh, undef);
        }
        # (#656) O_EXCL makes the existence check and the create one atomic
        # step: an existing file keeps its data and no partial file appears.
        # A FIFO holds no data to lose and stays allowed. A log file never
        # follows a symlink. $replace restores the #466 truncate.
        # (#656, coordinator decision) Never follow a symlink, also with
        # unload_overwrite on: a replace may only hit a regular file. The
        # file is emptied after the stat, not by O_TRUNC in the open.
        my $extra = $self->_ext_nofollow_flag;
        my $link_msg = "external-table path refused: '$path' is a symbolic link; the driver "
                     . "never writes through a link, also with unload_overwrite (#656)";
        return (undef, $link_msg) if !$extra && -l $path;
        require POSIX;
        my $nb = _ext_nonblock();
        my $ok = sysopen($fh, $path, O_WRONLY | O_CREAT | $extra | $nb
                         | ($replace ? 0 : POSIX::O_EXCL()), 0666);
        if (!$ok && $!{EEXIST}) {
            # (#656) A log never goes into an existing FIFO: the name is taken.
            return (undef, _ext_exists_refusal($path)) unless -p $path && !-l $path && !$opt{log};
            $ok = sysopen($fh, $path, O_WRONLY | $extra | $nb);
            # The name can change after the check: the OPENED file must be a FIFO.
            if ($ok && !-p $fh) { close $fh; return (undef, _ext_exists_refusal($path)) }
        }
        return (undef, _ext_no_reader($path)) if !$ok && $!{ENXIO};
        return (undef, $link_msg) if !$ok && $!{ELOOP};
        return (undef, "cannot open $path: $!") unless $ok;
        unless (_ext_clear_nonblock($fh)) { my $e = $!; close $fh; return (undef, "cannot open $path: $e") }
        unless (-p $fh) {
            unless (-f $fh) {
                close $fh;
                return (undef, "external-table path refused: '$path' is not a regular file or a FIFO (#656)");
            }
            if ($replace && !truncate($fh, 0)) {
                my $e = $!; close $fh;
                return (undef, "cannot empty $path: $e");
            }
        }
        binmode $fh;
        return ($fh, undef);
    }
    my $nofollow = $self->_ext_nofollow_flag;
    # No no-follow open flag here: never open blindly. lstat the final component
    # and refuse a symlink; after the open, the handle must be the same file
    # (dev + ino) as the name (checked below).
    my @pre;
    if (!$nofollow) {
        @pre = lstat($path);
        return (undef, "external-table path refused: '$path' is a symbolic link "
                     . "and local_data_dir forbids following links")
            if @pre && -l _;
    }
    # #466: no O_APPEND; the file is emptied after the checks below, so a
    # refused file (a hard link) keeps its content.
    # (#656) O_EXCL unless the caller allows a replace; it also refuses a
    # symlink in the final component.
    require POSIX;
    my $flags = ($write ? (O_WRONLY | O_CREAT | _ext_nonblock() | ($replace ? 0 : POSIX::O_EXCL()))
                        : O_RDONLY)
              | $nofollow;
    # (#109) Walk from a root descriptor where the platform allows it, so a
    # parent directory swapped after the check cannot move the O_CREAT
    # outside the root. Otherwise keep the name-based open.
    my ($walked, $wfh) = $nofollow ? $self->_ext_walk_open($path, $flags) : (0);
    $fh = $wfh if $walked;
    # (#122) No walk (no /proc/self/fd, as on macOS): a write below a
    # subdirectory would be a name-based O_CREAT that follows a swapped
    # directory and creates the file outside the root. Refuse it; a file
    # directly in the root stays allowed.
    if ($write && !$walked && $self->_ext_below_subdir($path)) {
        return (undef, "external-table path refused: '$path' is below a subdirectory of "
                     . "local_data_dir, and this platform has no safe descriptor walk for "
                     . "a write there; write the file directly in local_data_dir");
    }
    my $opened = $walked ? defined $fh : sysopen($fh, $path, $flags, 0666);
    if (!$opened && $write && $!{EEXIST}) {
        # (#656) A FIFO that exists is allowed; the checks below still run.
        # (#656) A log never goes into an existing FIFO: the name is taken.
        return (undef, _ext_exists_refusal($path)) unless -p $path && !-l $path && !$opt{log};
        $flags = O_WRONLY | _ext_nonblock() | $nofollow;
        ($walked, $wfh) = $nofollow ? $self->_ext_walk_open($path, $flags) : (0);
        $fh = $wfh if $walked;
        $opened = $walked ? defined $fh : sysopen($fh, $path, $flags, 0666);
        # The name can change after the check: the OPENED file must be a FIFO.
        if ($opened && !-p $fh) { close $fh; return (undef, _ext_exists_refusal($path)) }
    }
    return (undef, _ext_no_reader($path)) if !$opened && $write && $!{ENXIO};
    if ($opened && $write && !_ext_clear_nonblock($fh)) {
        my $e = $!; close $fh; return (undef, "cannot open $path: $e");
    }
    unless ($opened) {
        # O_DIRECTORY|O_NOFOLLOW on a symlink component gives ENOTDIR.
        return (undef, "external-table path refused: '$path' is a symbolic link "
                     . "and local_data_dir forbids following links")
            if $!{ELOOP} || ($walked && $!{ENOTDIR});
        return (undef, "cannot open $path: $!");
    }
    my @st = stat($fh);
    if (!$nofollow) {
        my @post = lstat($path);
        if (!@st || !@post || -l _ || $post[0] != $st[0] || $post[1] != $st[1]
            || (@pre && ($pre[0] != $st[0] || $pre[1] != $st[1]))) {
            close $fh;
            return (undef, "external-table path refused: '$path' changed between the "
                         . "check and the open (symbolic link or swapped file)");
        }
    }
    unless (@st && (-p $fh || (-f $fh && $st[3] == 1))) {
        my $n = @st ? $st[3] : '?';
        close $fh;
        return (undef, "external-table path refused: '$path' is not a FIFO or a "
                     . "regular file with link count 1 (link count $n); "
                     . "local_data_dir forbids it");
    }
    # (#98) The kernel path of the OPENED handle must be inside the root, for a
    # write as well as a load: a parent directory swapped for a symlink after
    # _checked_ext_path shows here. Where the platform gives no handle path,
    # the name is resolved again (racy).
    {
        require Cwd;
        my $root = Cwd::realpath($cfg);
        my $real = $self->_ext_fd_real_path($fh);
        $real = Cwd::realpath($path) unless defined $real;
        (my $rtrim = defined $root ? $root : '') =~ s{/+$}{};
        # A root of "/" trims to "": then every absolute real path is inside.
        unless (defined $real && defined $root && index($real, "$rtrim/") == 0) {
            close $fh;
            return (undef, "external-table path refused: '$path': the opened file is '"
                         . ($real // '?') . "', outside the configured "
                         . "local_data_dir '$rtrim'");
        }
    }
    if ($write && -f $fh) {
        unless (truncate($fh, 0)) {
            my $e = $!;
            close $fh;
            return (undef, "cannot empty $path: $e");
        }
    }
    binmode $fh;
    return ($fh, undef);
}

# Unload and log open. A violation goes to the null device, as a containment
# refusal does; the statement fails at ReadyForQuery.
sub _open_ext_write {
    my ($self, $target, $what) = @_;
    if (defined $target) {
        my $log = $what eq 'log file';
        # (#656) Only an unload may replace a file, and only with unload_overwrite.
        my ($fh, $why) = $self->_open_ext_file($target, 1, 0,
            replace => !$log && $self->{unload_overwrite}, log => $log);
        if ($fh) {
            $self->_note_unload_created($target, $fh) if !$log && !$self->{unload_overwrite};
            return $fh;
        }
        # (#656, owner decision) The name is taken and unload_timestamp is on:
        # write NAME.YYYYMMDD-HHMMSS (local time), then .2, .3, ... Each try is
        # exclusive with no symlink follow. Overwrite wins (it never gets here).
        if (!$log && $self->{unload_timestamp} && !$self->{unload_overwrite}
            && $why =~ /exists already/) {
            require POSIX;
            my $stamp = POSIX::strftime('%Y%m%d-%H%M%S', localtime);
            for my $n (1 .. 1000) {
                my $cand = $n == 1 ? "$target.$stamp" : "$target.$stamp.$n";
                ($fh, $why) = $self->_open_ext_file($cand, 1, 0);
                if ($fh) {
                    $self->_note_unload_created($cand, $fh);
                    warn "smartwire: WARNING - the unload file '$target' exists already; "
                       . "the unload went to '$cand' (unload_timestamp, #656)\n";
                    return $fh;
                }
                last unless $why =~ /exists already/;
            }
        }
        if ($log && $why =~ /^external-table path refused/) {
            # (#656) A log file is not data: skip it, never fail the statement.
            warn "smartwire: WARNING - log file '$target' skipped: $why. "
               . "The statement result is not affected.\n";
        }
        elsif ($why =~ /^external-table path refused/) {
            $self->_ext_refuse($why);
        }
        else {
            Carp::croak("$what: $why");
        }
    }
    open my $nfh, '>>', File::Spec->devnull
        or Carp::croak("$what: cannot open null device: $!");
    binmode $nfh;
    return $nfh;
}

# #862: an unload that fails must not leave its file behind: the #656 rule
# then refuses the retry, and a partial file can read as a good result. Note
# a file only when this statement created it: an exclusive create (O_EXCL)
# of a regular file. A replace (unload_overwrite) and a FIFO are not noted,
# and log, bad and stats files never come here.
sub _note_unload_created {
    my ($self, $path, $fh) = @_;
    return unless -f $fh;          # a FIFO stays, the reader owns it
    my @st = stat(_);
    push @{ $self->{unload_created} //= [] }, { path => $path, dev => $st[0], ino => $st[1] };
}

# #862: after a failed statement, remove the unload files that it created.
# Remove a file only when the name still points at the same file (device
# and inode by lstat, so a symlink or a swapped file is never removed). The
# statement error stays the error. A failed removal gives a WARNING, and
# its text is added to the error. Returns that added text, or ''.
sub _remove_failed_unloads {
    my $list = shift or return '';
    my @bad;
    for my $f (@$list) {
        # Core Perl has no unlinkat: the lstat comes immediately before the
        # unlink. A swap between the two can still win (see README, #862).
        my @st = lstat($f->{path});
        unless (@st && -f _ && $st[0] == $f->{dev} && $st[1] == $f->{ino}) {
            push @bad, "the unload file '$f->{path}' was not removed: the name no longer "
                     . "points at the file that the driver created";
            next;
        }
        next if unlink $f->{path};
        push @bad, "the unload file '$f->{path}' was not removed: $!";
    }
    warn "smartwire: WARNING - $_ (#862)\n" for @bad;
    return join('', map { "; $_" } @bad);
}

sub _ext_unload_init {
    my $self = shift;
    $self->_read(10);
    $self->_read(16);
    my $path = $self->_read($self->_i32);
    $path =~ s/\0.*$//s;    # NUL may be counted in the length — strip it
    $path =~ s/^\s+|\s+$//g;
    # Refused: keep speaking the protocol -- ack and stream as usual -- but send
    # the bytes to the null device so nothing lands outside the allowlist and no
    # temp litter is left. The statement fails at 'Z'.
    my $fh;
    if ($self->{load_expect}) {
        # Review of PR #1110 (N1): a load from the driver's own temporary
        # file writes no client file. An unload request in that statement
        # is refused: the data goes to the null device and the statement
        # fails at 'Z', so the load rolls back.
        $self->_ext_refuse('unload refused: the server asked to write a client file during a '
            . "load from the driver's own temporary file; that statement writes no client file");
        $fh = $self->_open_ext_write(undef, 'unload');
    }
    else {
        my $target = $self->_checked_ext_path($path);
        $fh = $self->_open_ext_write($target, 'unload');
    }
    my $s = $self->{s};
    print {$s} "\0\0\0\0";  # ack: file open, start sending
    $s->flush;
    return $fh;
}

sub _ext_unload_data {
    my ($self, $fh) = @_;
    $self->_read(4);        # leading pad, per reference implementation
    while (1) {
        my $status = $self->_i32;
        if ($status == EXTAB_SOCK_DATA) {
            print {$fh} $self->_read($self->_i32);
        }
        elsif ($status == EXTAB_SOCK_DONE) { close $fh; return }
        elsif ($status == EXTAB_SOCK_ERROR) {
            my $emsg = $self->_read(unpack('n', $self->_read(2)));
            my $eobj = $self->_read(unpack('n', $self->_read(2)));
            close $fh;
            Carp::croak("external table unload failed: $emsg ($eobj)");
        }
        else { close $fh; return }    # unknown status ends the stream
    }
}

# (#115) Server-sent NUL-terminated external-table name, capped like the
# Rust, C and JDBC drivers (#95). Past the cap the message is malformed:
# close the connection, because the stream position is lost.
use constant MAX_EXT_NAME => 65536;
sub _read_ext_cname {
    my $self = shift;
    my $name = '';
    while ((my $b = $self->_byte) ne "\0") {
        $name .= $b;
        next if length($name) < MAX_EXT_NAME;
        eval { $self->disconnect };
        Carp::croak("malformed server message: external table file name longer than "
            . MAX_EXT_NAME . " bytes; the connection is closed");
    }
    return $name;
}

sub _ext_load_file {
    my $self = shift;
    $self->_read(4);        # fixed pad
    my $name = $self->_read_ext_cname;
    $self->_read(4);        # host version
    my $s = $self->{s};
    print {$s} pack('N', 1);    # client version = 1
    $s->flush;
    $self->_read(4);        # format (unused)
    my $block_size = $self->_i32;
    # (#44) The server picks the block size. 0 or a negative value never
    # reaches EOF, and a huge one drives a huge read. Same range as the C
    # driver: 1..16 MiB. The version exchange is done, so answer with
    # the EXTAB_ERROR frame (#292).
    if ($block_size < 1 || $block_size > EXT_MAX_BLOCK_SIZE) {
        return $self->_ext_load_fail($name,
            "invalid block size $block_size from the server (must be 1.." . EXT_MAX_BLOCK_SIZE . ")");
    }
    my $load_from;
    my $fh;
    if (my $x = $self->{load_expect}) {
        # CATALOG-AND-LOAD.md section 7 (review of PR #1110, N1): during a
        # load from the driver's own temporary file the server may read
        # only that file. Any other name is refused, also with no
        # local_data_dir: a server must not read other client files
        # through the load helper. The opened file must be the file that
        # the helper created (device and inode), so a swapped name fails.
        my $want = $x->{file};
        my $got  = _load_norm_path($name);
        return $self->_ext_load_fail($name, "external-table path refused: the load helper sent "
            . "its own temporary file, and the server asked for another file")
            unless defined $got && $got eq $want;
        sysopen($fh, $want, O_RDONLY | $self->_ext_nofollow_flag)
            or return $self->_ext_load_fail($name, "cannot open the load file: $!");
        my @st = stat $fh;
        unless (@st && -f _ && _same_file(\@st, $x->{dev}, $x->{ino})) {
            close $fh;
            return $self->_ext_load_fail($name, 'external-table path refused: the load file '
                . 'is not the file that the load helper wrote');
        }
        binmode $fh;
    }
    else {
    $load_from = $self->_checked_ext_path($name);
    unless (defined $load_from) {
        # A refusal is answered with EXTAB_SOCK_ERROR and a fixed message, never
        # DONE (DONE reads as an empty file) and never the detail (the resolved
        # path, the root or errno text would let a server probe the client's
        # file system). The detail stays in the local error.
        my $detail = delete $self->{ext_refused};
        return $self->_ext_load_fail($name, $detail);
    }
    (my $ofh, my $why) = $self->_open_ext_file($load_from, 0, 1);
    # A file that cannot be opened, or that breaks the local_data_dir rules (#51),
    # is answered with the EXTAB_ERROR frame, never DONE (#292).
    unless ($ofh) {
        return $self->_ext_load_fail($name, $why);
    }
    $fh = $ofh;
    }
    local $SIG{PIPE} = 'IGNORE';    # a closed peer gives EPIPE, not a dead process
    # #1066: while the file goes to the server, the server sends no answer:
    # a cancel goes out at once (9.10.1 rule 1).
    local $self->{ext_sending} = 1;
    while (1) {
        my $data = '';
        my $got  = read($fh, $data, $block_size);
        # #292: a read error in the middle of the file is a failed load. The
        # old code read undef as 0 and sent DONE, so the server stored a
        # short file and the caller saw success.
        unless (defined $got) {
            my $e = "$!";
            close $fh;
            return $self->_ext_load_fail($name, "cannot read: $e");
        }
        if ($got > 0) {
            print {$s} pack('NN', EXTAB_SOCK_DATA, $got) . $data
                or do { $self->{link_lost} = 1; Carp::croak("write: $!") };
        }
        last if $got < $block_size;    # short block = EOF
    }
    close $fh;
    print {$s} pack('N', EXTAB_SOCK_DONE) and $s->flush
        or do { $self->{link_lost} = 1; Carp::croak("write: $!") };
    # The load helper checks that the server read its whole file.
    $self->{load_expect}{served} = 1 if $self->{load_expect};
}

# (#44, #292) Answer a load request that the client cannot finish with the
# fixed 12-byte EXTAB_ERROR frame. Never sends DONE: that reads as an empty
# file. It does not croak and does not close: the server answers 'x', 'e',
# 'E' and 'Z', and the statement loop reads on to 'Z', then raises the local
# reason with the server text and keeps the connection. A guard
# (see _fill) cancels and closes when the server does not end the load.
sub _ext_load_fail {
    my ($self, $name, $msg) = @_;
    my $s = $self->{s};
    local $SIG{PIPE} = 'IGNORE';
    # A failed write is a lost link, not a load error: query() closes.
    print {$s} EXTAB_ERROR_FRAME and $s->flush
        or do { $self->{link_lost} = 1; Carp::croak("write: $!") };
    $self->{load_fail} = { msg => $msg, name => $name };
    my $now = Time::HiRes::time();
    $self->{load_guard} = { half => $now + $DRAIN_SECONDS / 2, full => $now + $DRAIN_SECONDS,
                            sent_half => 0 };
    return;
}

# #292: the error text of a failed load: the local reason, then the server text.
sub _load_fail_text {
    my ($lf, $server) = @_;
    $server = 'no server error' unless defined $server && length $server;
    return "external table load failed: $lf->{msg} (file '$lf->{name}'); server: $server";
}

# #520: the server sends the load log AFTER it has committed the rows. Its
# default directory (/tmp) is outside local_data_dir, so the old refusal
# failed a load whose rows were committed, and a retry loaded them twice.
# Now a log path outside local_data_dir goes to the same file name inside
# local_data_dir, with a warning. If that place is refused too (for example
# a symlink), the driver skips the log with a warning. A log file never
# fails the statement, and no byte goes outside local_data_dir.
# (#656, owner decision) A server-named log file opens exclusively and never
# follows a symlink. When the name exists, the log goes to the first free name
# (T.nzlog.2, T.nzlog.3, ...) and a WARNING names it: never append, never
# replace, never discard. Returns ($fh, $why).
sub _open_log_fresh {
    my ($self, $path) = @_;
    my ($fh, $why);
    for my $n (1 .. 1000) {
        my $cand = $n == 1 ? $path : "$path.$n";
        ($fh, $why) = $self->_open_ext_file($cand, 1, 0, log => 1);
        if ($fh) {
            warn "smartwire: WARNING - the log file '$path' exists already; "
               . "the log went to '$cand' (#656)\n" if $n > 1;
            return ($fh, undef);
        }
        last unless $why =~ /exists already/;
    }
    return (undef, $why);
}

sub _open_log_write {
    my ($self, $dir, $name, $suffix) = @_;
    my $cfg = $self->{local_data_dir};
    unless (defined $cfg && length $cfg) {
        my $target = $self->_checked_ext_path("$dir/$name$suffix");
        return $self->_open_ext_write(undef, 'log file') unless defined $target;
        my ($fh, $why) = $self->_open_log_fresh($target);
        return $fh if $fh;
        warn "smartwire: WARNING - log file '$target' skipped: $why. "
           . "The statement result is not affected.\n";
        open my $nfh, '>>', File::Spec->devnull
            or Carp::croak("log file: cannot open null device: $!");
        binmode $nfh;
        return $nfh;
    }
    my $keep = $self->{ext_refused};
    my $try = sub {    # a path, or undef with the reason; records nothing
        my $p = shift;
        local $self->{ext_refused};
        my $ok = $self->_checked_ext_path($p);
        return (undef, $self->{ext_refused}) unless defined $ok;
        return $self->_open_log_fresh($ok);   # #656: never replace a log
    };
    my ($fh, $why) = $try->("$dir/$name$suffix");
    return $fh if $fh;
    require File::Basename;
    my $inside = $cfg . '/' . File::Basename::basename("$name$suffix");
    ($fh, my $why2) = $try->($inside);
    if ($fh) {
        warn "smartwire: WARNING - the server asked for the log file '$dir/$name$suffix' "
           . "outside local_data_dir; the driver wrote it inside local_data_dir as '$inside'\n";
        return $fh;
    }
    warn "smartwire: WARNING - log file '$name$suffix' skipped: " . ($why2 // $why // 'refused')
       . ". The statement result is not affected.\n";
    $self->{ext_refused} = $keep;
    open my $nfh, '>>', File::Spec->devnull
        or Carp::croak("log file: cannot open null device: $!");
    binmode $nfh;
    return $nfh;
}

sub _ext_receive_log_file {
    my $self = shift;
    my $dir  = $self->_read($self->_i32);
    $dir =~ s/\0.*$//s;     # NUL counted in the length — strip
    $dir =~ s/^\s+|\s+$//g;
    my $name = $self->_read_ext_cname;
    my $type   = $self->_i32;
    my $suffix = $type == 1 ? '.nzlog' : $type == 2 ? '.nzbad'
               : $type == 3 ? '.nzstats' : '.log';
    # A refusal must NOT return early: the log stream is already in flight and
    # abandoning it mid-message desyncs the connection. Drain to the terminator
    # either way and write nothing.
    if (my $x = $self->{load_expect}) {
        # CATALOG-AND-LOAD.md section 7: during a load from the driver's own
        # file, the server writes its log files only into the work directory
        # of the load (its LOGDIR). The driver keeps the .nzlog in memory
        # (review of JDBC #1117: no file-system write, so no platform without
        # a safe directory walk loses it) and drops the other log files (the
        # .nzbad holds row data, and the work directory goes at the end). A
        # path outside the work directory is refused: the stream is read to
        # nowhere and the statement fails at 'Z'. A log never stops the read
        # before 'Z' (#513).
        my $inside = (_load_norm_path($dir) // "\0") eq $x->{dir};
        $self->_ext_refuse('external table: the server asked to write a log file outside '
            . 'the work directory of the load; the driver refuses it') unless $inside;
        my $keep = $inside && $type == 1;
        while (1) {
            my $n = $self->_i32;
            last if $n == 0;
            my $part = $self->_read($n);
            next unless $keep;
            if (length($x->{nzlog} //= '') + length $part > LOAD_LOG_MAX) {
                $x->{nzlog_cut} = 1;
                next;
            }
            $x->{nzlog} .= $part;
        }
        return;
    }
    my $fh = $self->_open_log_write($dir, $name, $suffix);
    while (1) {
        my $n = $self->_i32;
        last if $n == 0;    # zero length = end of file stream
        print {$fh} $self->_read($n);
    }
    close $fh;
}


# A path as the load guard compares it: with no Windows verbatim prefix
# (\\?\), resolved (so '..' and links are gone), then again with no prefix
# (WINDOWS CONTAINMENT rule: strip, resolve, strip). undef when the path does
# not resolve.
sub _strip_verbatim {
    my ($p) = @_;
    return $p unless defined $p;
    return "\\\\$1" if $p =~ /\A\\\\\?\\UNC\\(.*)\z/s;
    return $1 if $p =~ /\A\\\\\?\\([A-Za-z]:.*)\z/s;
    return $p;
}
sub _load_norm_path {
    my ($p) = @_;
    return undef unless defined $p && length $p;
    require Cwd;
    my $r = Cwd::realpath(_strip_verbatim($p));
    return defined $r ? _strip_verbatim($r) : undef;
}

# The load guard of Smart::Wire::Load (CATALOG-AND-LOAD.md section 7). From
# _load_expect until _load_expect_end the server may read only $file (the
# device and inode that the helper created) and write logs only into $dir.
sub _load_expect {
    my ($self, $file, $dir) = @_;
    my @st = stat $file or Carp::croak("load: cannot stat the load file: $!");
    my $f = _load_norm_path($file);
    my $d = _load_norm_path($dir);
    Carp::croak('load: the load file or its directory cannot be resolved') unless defined $f && defined $d;
    $self->{load_expect} = { file => $f, dir => $d, dev => $st[0], ino => $st[1], served => 0 };
    return;
}
# The stat result @$st is the file with $dev and $ino. An inode 0 proves
# nothing (WINDOWS SAME-FILE, review of PR #1120: a Perl on Windows that
# gives no file index), so it is never the same file. The device is always
# compared. Strawberry Perl 5.42 on Windows gives the real file index.
sub _same_file {
    my ($st, $dev, $ino) = @_;
    return 0 unless defined $ino && $ino != 0 && $st->[1] != 0;
    return $st->[0] == $dev && $st->[1] == $ino ? 1 : 0;
}

# End the guard. Returns { served, nzlog, nzlog_cut }.
sub _load_expect_end { my $self = shift; return delete($self->{load_expect}) // {} }

# ---- dbos tuple decoding -------------------------------------------------------
# DBOS is the appliance's storage/execution engine. Its tuples are
# LITTLE-endian (unlike the big-endian message envelope): fixed-size fields
# at byte offsets from record start; variable-size fields appended after
# fixed_fields_size, each prefixed with a little-endian u16 that INCLUDES
# its own two bytes, padded to even length. Null bitmap at record offset 2,
# bit k = PHYSICAL field k, LSB-first within each byte. CHAR/VARCHAR carry
# the STORED bytes regardless of session nz_encoding: the connection option
# char_varchar_encoding selects their decode (#951; LATIN9 by default).
# N-types are UTF-8. JSON types have no fixed encoding (#1063, json_encoding).

sub _dbos_parse {
    my $body = shift;
    # #59: every size below comes from the server. Check the header and the
    # declared field count against the body before the loop, because substr
    # past the end gives undef, not an error.
    Carp::croak("malformed row descriptor: " . length($body) . " bytes, need 36")
        if length($body) < 36;
    my @w    = unpack('l>*', substr($body, 0, 36));
    my %d    = (
        nulls_allowed     => $w[1],
        fixed_fields_size => $w[6],
        num_fields        => $w[8],
    );
    Carp::croak("malformed row descriptor: num_fields $d{num_fields} does not fit "
          . length($body) . " bytes")
        if $d{num_fields} < 0 || length($body) < 36 + 36 * $d{num_fields};
    my $pos = 36;
    for my $i (0 .. $d{num_fields} - 1) {
        my @f = unpack('l>9', substr($body, $pos, 36));
        $pos += 36;
        # A Netezza row holds at most 64 KiB, so a larger field size is a
        # protocol error (the size drives the CHAR padding below; #56).
        Carp::croak("malformed row descriptor: field size $f[1] out of range")
            if $f[1] < 0 || $f[1] > 65536;
        push @{ $d{type} },   $f[0];
        push @{ $d{size} },   $f[1];
        push @{ $d{offset} }, $f[3];
        push @{ $d{phys} },   $f[4];
        push @{ $d{fixed} },  $f[7];
    }
    # trailing DateStyle/EuroDates/DBcharset/EnableTime24 — skipped
    return \%d;
}

sub _dbos_field_pos {
    my ($d, $rec, $i) = @_;
    return $d->{offset}[$i] if $d->{fixed}[$i];
    my $p = $d->{fixed_fields_size};
    my $idx = $d->{offset}[$i];      # offset holds the varying INDEX here
    # #59: each step must stay inside the record and move forward, so the
    # walk is bounded by the record length, not by a server-chosen index.
    Carp::croak("malformed row: varying index $idx out of range")
        if $idx < 0 || $idx > $d->{num_fields};
    for (1 .. $idx) {
        Carp::croak("malformed row: varying field at $p past record end " . length($$rec))
            if $p < 0 || $p + 2 > length($$rec);
        my $len = unpack('v', substr($$rec, $p, 2));
        Carp::croak("malformed row: varying field length $len at $p") if $len < 2;
        $p += $len % 2 == 0 ? $len : $len + 1;    # records pad to even
    }
    return $p;
}

# $enc is the char_varchar_encoding (#951); undef means latin9. Under utf8,
# CHAR or VARCHAR bytes that are not valid UTF-8 die with the hash
# { col => index, byte => value, at => offset }; the caller names the column.
sub _dbos_decode {
    my ($d, $body, $cols, $enc, $json_enc) = @_;
    $enc //= 'latin9';
    my $rec_len = unpack('l>', substr($body, 0, 4));
    my $rec     = substr($body, 4, $rec_len);
    my @row;
    my $n = $cols < $d->{num_fields} ? $cols : $d->{num_fields};
    # PERF: read the descriptor arrays once, not with two hash lookups for
    # each field of each row.
    my ($phys, $fixed, $offset, $sizes, $types, $nulls) =
        @$d{qw(phys fixed offset size type nulls_allowed)};
    for my $i (0 .. $n - 1) {
        if ($nulls
            && (ord(substr($rec, 2 + ($phys->[$i] >> 3), 1)) >> ($phys->[$i] & 7)) & 1) {
            push @row, undef;
            next;
        }
        my $pos  = $fixed->[$i] ? $offset->[$i] : _dbos_field_pos($d, \$rec, $i);
        my $flen = $sizes->[$i];
        my $t    = $types->[$i];
        my $v;
        if    ($t == SW_INT1)  { $v = unpack('c', substr($rec, $pos, 1)) }
        elsif ($t == SW_INT2)  { $v = unpack('s<', substr($rec, $pos, 2)) }
        elsif ($t == SW_INT)   { $v = unpack('l<', substr($rec, $pos, 4)) }
        elsif ($t == SW_INT8)  { $v = unpack('q<', substr($rec, $pos, 8)) }
        elsif ($t == SW_DOUBLE) { $v = _fmt_double(unpack('d<', substr($rec, $pos, 8))) }
        elsif ($t == SW_FLOAT)  { $v = _fmt_real(unpack('f<', substr($rec, $pos, 4))) }
        elsif ($t == SW_BOOL)  { $v = ord(substr($rec, $pos, 1)) ? 'true' : 'false' }
        elsif ($t == SW_CHAR)  { $v = _char_decode($enc, substr($rec, $pos, $flen), $i) }
        elsif ($t == SW_VARCHAR || $t == SW_VARFIXEDCHAR) {
            my $len = unpack('v', substr($rec, $pos, 2)) - 2;    # includes itself
            my $raw = substr($rec, $pos + 2, $len);
            # #951: the size of a VARFIXEDCHAR is in stored bytes, so pad the
            # bytes before the decode. A UTF-8 value has fewer characters
            # than bytes; a pad after the decode would add too many spaces.
            $raw .= ' ' x ($flen - length($raw)) if $t == SW_VARFIXEDCHAR && length($raw) < $flen;
            $v = _char_decode($enc, $raw, $i);
        }
        elsif ($t == SW_JSON || $t == SW_JSONB || $t == SW_JSONPATH) {
            # #1063: no fixed encoding; UTF-8 first, else LATIN9 (9.11).
            my $len = unpack('v', substr($rec, $pos, 2)) - 2;
            $v = _json_decode($json_enc, substr($rec, $pos + 2, $len), $i);
        }
        elsif ($t == SW_NCHAR || $t == SW_NVARCHAR) {
            my $len = unpack('v', substr($rec, $pos, 2)) - 2;
            # #1001: NPS stores these types as UTF-8. utf8::decode left
            # invalid bytes in the value with no error, so they reached the
            # caller as data. The strict check dies with the column instead.
            $v = _utf8_strict(substr($rec, $pos + 2, $len), $i, 'an NCHAR or NVARCHAR');
            # #485: the dbos size of NCHAR(n) is n, the character count (not
            # bytes), so pad to $flen characters, as the server text does.
            $v .= ' ' x ($flen - length($v)) if $t == SW_NCHAR && length($v) < $flen;
        }
        elsif ($t == SW_BINARY || $t == SW_VARBINARY || $t == SW_GEOMETRY) {
            my $len = unpack('v', substr($rec, $pos, 2)) - 2;
            $v = substr($rec, $pos + 2, $len);    # raw bytes, unmodified
        }
        elsif ($t == SW_DATE) {                   # int32 days since 2000-01-01
            $v = _day_text(unpack('l<', substr($rec, $pos, 4)));
        }
        elsif ($t == SW_TIME) { $v = _fmt_time(unpack('q<', substr($rec, $pos, 8))) }
        elsif ($t == SW_TIMESTAMP) {              # int64 µs since 2000-01-01
            my $us   = unpack('q<', substr($rec, $pos, 8));
            my $days = int($us / 86_400_000_000);
            my $rem  = $us - $days * 86_400_000_000;
            if ($rem < 0) { $rem += 86_400_000_000; $days-- }
            my $day = _day_text($days);
            # PERF: no text split by a regex. A BC date has its suffix last.
            $v = $day =~ /^(\S+) BC\z/ ? "$1 " . _fmt_time($rem) . ' BC'
                                        : "$day " . _fmt_time($rem);
        }
        elsif ($t == SW_INTERVAL) {               # int64 µs + int32 months
            my $us     = unpack('q<', substr($rec, $pos, 8));
            my $months = unpack('l<', substr($rec, $pos + 8, 4));
            $v = _fmt_interval($us, $months);
        }
        elsif ($t == SW_TIMETZ) {                 # int64 µs + int32 zone secs (west+)
            my $us   = unpack('q<', substr($rec, $pos, 8));
            my $zone = unpack('l<', substr($rec, $pos + 8, 4));
            my ($zh, $zm) = (int(abs($zone) / 3600), int(abs($zone) % 3600 / 60));
            $v = _fmt_time($us) . ($zone <= 0 ? '+' : '-') . sprintf('%02d', $zh)
               . ($zm ? sprintf(':%02d', $zm) : '');
        }
        elsif ($t == SW_NUMERIC) {
            # size packs precision/scale; value is 1/2/4 little-endian 32-bit
            # words, MOST significant word first, two's complement.
            my $prec  = ($d->{size}[$i] >> 8) & 0x7F;
            my $scale = $d->{size}[$i] & 0xFF;
            my $words = $prec <= 9 ? 1 : $prec <= 18 ? 2 : 4;
            if ($words <= 2) {
                # PERF: up to 18 digits fit a 64-bit integer, so no Math::BigInt
                # object is made (it cost about 90 us a value). The top word
                # is signed; the low word is unsigned.
                $v = _fmt_decimal_str(
                    $words == 1 ? unpack('l<', substr($rec, $pos, 4))
                                : do { my ($hi, $lo) = unpack('l< V', substr($rec, $pos, 8));
                                       $hi * 4294967296 + $lo },
                    $scale);
                push @row, $v;
                next;
            }
            my $acc   = Math::BigInt->new(0);
            my $neg   = 0;
            for my $w (0 .. $words - 1) {
                my $word = unpack('V', substr($rec, $pos + $w * 4, 4));
                if ($w == 0) {
                    # sign-extend the most significant word
                    if ($word & 0x8000_0000) {
                        $neg = 1;
                        # two's complement over the full width, done at the end
                    }
                    $acc = Math::BigInt->new($word);
                }
                else {
                    $acc->blsft(32)->bior(Math::BigInt->new($word));
                }
            }
            if ($neg) {    # subtract 2^(32*words) to recover the negative value
                $acc->bsub(Math::BigInt->new(2)->bpow(32 * $words));
            }
            $v = _fmt_decimal($acc, $scale);
        }
        else {             # SW_UNKNOWN and anything unhandled: varying text
            my $len = unpack('v', substr($rec, $pos, 2)) - 2;
            $len = 0 if $len < 0;
            # #1001: the same strict check as NVARCHAR: never invalid bytes as data.
            $v = _utf8_strict(substr($rec, $pos + 2, $len), $i, 'a text');
        }
        push @row, $v;
    }
    return \@row;
}

# #951: the bytes of one CHAR or VARCHAR value (column index $i) as a Perl
# character string, in the char_varchar_encoding $enc.
sub _char_decode {
    my ($enc, $b, $i) = @_;
    return _latin9($b) if $enc eq 'latin9';
    if ($enc eq 'latin1') {
        # Each LATIN1 byte is the code point of the same value. The upgrade
        # sets the utf8 flag and does not change the characters.
        utf8::upgrade($b);
        return $b;
    }
    # utf8: only well-formed UTF-8 (RFC 3629). utf8::decode alone is not
    # enough: it accepts surrogates and code points above U+10FFFF, and it
    # leaves invalid bytes as LATIN1 characters with no error. Bytes that are
    # not valid must raise; they never become NULL, empty text or U+FFFD.
    # PERF: a value of ASCII bytes only is valid, and needs only the flag.
    # The check below walks every byte with a long regex, which cost most of
    # the time of a text column.
    unless ($b =~ /[\x80-\xFF]/) { utf8::upgrade($b); return $b }
    # Older Perl stops a quantified group after 32766 repeats, so the loop
    # matches in steps of at most 30000 characters from the last position.
    pos($b) = 0;
    1 while $b =~ /\G(?:[\x00-\x7F]+
                     | [\xC2-\xDF][\x80-\xBF]
                     | \xE0[\xA0-\xBF][\x80-\xBF]
                     | [\xE1-\xEC\xEE\xEF][\x80-\xBF]{2}
                     | \xED[\x80-\x9F][\x80-\xBF]
                     | \xF0[\x90-\xBF][\x80-\xBF]{2}
                     | [\xF1-\xF3][\x80-\xBF]{3}
                     | \xF4[\x80-\x8F][\x80-\xBF]{2}){1,30000}/gcx;
    my $at = pos($b) // 0;
    die { col => $i, byte => ord(substr($b, $at, 1)), at => $at } if $at < length $b;
    utf8::decode($b);
    utf8::upgrade($b);    # an ASCII-only value gets the utf8 flag too
    return $b;
}

# #1001: the bytes of an NCHAR, NVARCHAR, JSON or text value (column index
# $i) as a Perl character string. The session is UTF-8 (nz_encoding utf8), so
# these bytes must be well-formed UTF-8 in every char_varchar_encoding mode.
# Invalid bytes die with { col, byte, at, kind }; the caller names the column
# and raises SQLSTATE 22021 after the end of the answer.
sub _utf8_strict {
    my ($b, $i, $kind) = @_;
    my $v = eval { _char_decode('utf8', $b, $i) };
    return $v if defined $v;
    my $e = $@;
    $e->{kind} = $kind if ref $e eq 'HASH';
    die $e;
}

# #1063 (docs/session-settings.md 9.11): the bytes of one JSON, JSONB or
# JSONPATH value (column index $i) as a Perl character string. $mode is the
# json_encoding: 'auto' (undef too) decodes UTF-8, and LATIN9 when the bytes
# are not valid UTF-8, so it never raises; 'latin9' always decodes LATIN9;
# 'utf8' is strict and dies with { col, byte, at, kind, hint } (22021).
# Limit of the server: a LATIN9 value whose bytes are also valid UTF-8 (for
# example the two characters of bytes c3 a9) reads as the UTF-8 character.
sub _json_decode {
    my ($mode, $b, $i) = @_;
    $mode //= 'auto';
    return _latin9($b) if $mode eq 'latin9';
    my $v = eval { _char_decode('utf8', $b, $i) };
    return $v if defined $v;
    my $e = $@;
    die $e unless ref $e eq 'HASH';
    return _latin9($b) if $mode ne 'utf8';
    @$e{qw(kind hint)} = ('a JSON, JSONB or JSONPATH',
        'json_encoding=utf8 forces UTF-8; set json_encoding to auto or latin9');
    die $e;
}

# LATIN9 (ISO 8859-15) → Perl string. LATIN9 == LATIN1 except 8 positions.
# PERF: the map is built once, not on every call, and a value with none of
# the eight changed bytes (nearly every value) is returned as is. Before, each
# VARCHAR value built a hash and walked its characters one by one.
my %LATIN9 = (0xA4 => "\x{20AC}", 0xA6 => "\x{160}", 0xA8 => "\x{161}",
              0xB4 => "\x{17D}",  0xB8 => "\x{17E}", 0xBC => "\x{152}",
              0xBD => "\x{153}",  0xBE => "\x{178}");
sub _latin9 {
    my $b = shift;
    return $b unless $b =~ /[\xA4\xA6\xA8\xB4\xB8\xBC\xBD\xBE]/;
    $b =~ s/([\xA4\xA6\xA8\xB4\xB8\xBC\xBD\xBE])/$LATIN9{ord $1}/g;
    return $b;
}

sub _trim_float {
    my $s = 0 + shift;
    # #485: the server writes Infinity and -Infinity; Perl writes Inf.
    return $s > 0 ? 'Infinity' : '-Infinity' if $s == 9**9**9 || $s == -9**9**9;
    $s =~ s/\.0$//; "$s"
}

# #533: Perl writes a double with 15 significant digits, so 1.0000000000000002
# read as 1 and a bound 0.30000000000000004 went as 0.3. Give the shortest
# text (15 to 17 digits) that reads back as the same double.
sub _fmt_double {
    my $x = shift;
    return _trim_float($x) if $x != $x || $x == 9**9**9 || $x == -9**9**9;
    for my $p (15 .. 17) {
        my $t = sprintf('%.*g', $p, $x);
        return $t if $t == $x || $p == 17;    # %g never ends in .0
    }
}

# #485: REAL is single precision. Perl widens it to a double, so 0.1 read as
# 0.100000001490116. Give the shortest text that reads back as the same
# single-precision value (0.1), as the server and the other drivers do.
sub _fmt_real {
    my $x = shift;
    return _trim_float($x) if $x != $x || $x == 9**9**9 || $x == -9**9**9;
    my $bits = pack('f<', $x);
    for my $p (1 .. 9) {
        my $t = sprintf('%.*g', $p, $x);
        return _trim_float($t) if pack('f<', $t) eq $bits;
    }
    return _trim_float($x);
}

# #485: a year <= 0 is a BC year (year 0 is 1 BC). The server writes
# '0044-03-15 BC'; the old code wrote '-043-03-15'.
# PERF: the text of the date that lies $days days after 2000-01-01. A column of
# dates repeats a few thousand days, so the text is kept. The table holds at
# most 20,000 days, then it starts again (a bound on memory).
my %DAY_TEXT;
sub _day_text {
    my $days = shift;
    return $DAY_TEXT{$days} //= do {
        %DAY_TEXT = () if keys(%DAY_TEXT) >= 20_000;
        _fmt_ymd(_j2date($days + JD_2000));
    };
}

sub _fmt_ymd {
    my ($y, $m, $d) = @_;
    return sprintf('%04d-%02d-%02d', $y, $m, $d) if $y > 0;
    return sprintf('%04d-%02d-%02d BC', 1 - $y, $m, $d);
}

# #485: the server text of an INTERVAL. NPS keeps months and microseconds;
# days come out of the microseconds. Each part keeps its own sign, and the
# division truncates toward zero, so '-1 hour' is '-01:00:00' (the old modulo
# gave '23:00:00') and -14 months is '-1 year -2 mons'. A zero time part is
# left out unless it is the only part.
sub _fmt_interval {
    my ($us, $months) = @_;
    my $years = int($months / 12);
    my $mons  = $months - 12 * $years;
    my $days  = int($us / 86_400_000_000);
    my $rem   = $us - $days * 86_400_000_000;
    my @p;
    push @p, "$years year" . (abs($years) == 1 ? '' : 's') if $years;
    push @p, "$mons mon"   . (abs($mons) == 1 ? '' : 's')  if $mons;
    push @p, "$days day"   . (abs($days) == 1 ? '' : 's')  if $days;
    push @p, ($rem < 0 ? '-' : '') . _fmt_time(abs $rem) if $rem || !@p;
    return join(' ', @p);
}

sub _fmt_decimal {
    my ($acc, $scale) = @_;
    return _fmt_decimal_str($acc->bstr, $scale);
}

# The same text from an integer or a decimal string of the unscaled value.
sub _fmt_decimal_str {
    my ($s, $scale) = @_;
    return "$s" unless $scale;
    my $neg = $s =~ s/^-//;
    $s = ('0' x ($scale + 1 - length $s)) . $s if length($s) <= $scale;
    my $split = length($s) - $scale;
    return ($neg ? '-' : '') . substr($s, 0, $split) . '.' . substr($s, $split);
}

sub _fmt_time {
    my $us   = shift;
    my $s    = int($us / 1_000_000);
    my $frac = $us % 1_000_000;
    my $t = sprintf('%02d:%02d:%02d', int($s / 3600), int($s % 3600 / 60), $s % 60);
    if ($frac) {
        (my $f = sprintf('%06d', $frac)) =~ s/0+$//;
        $t .= ".$f";
    }
    return $t;
}

# Julian day conversions (PostgreSQL's date2j/j2date). int() truncates
# toward zero — exactly the semantics the algorithm needs.
sub _date2j {
    my ($y, $m, $d) = @_;
    my $m12 = int(($m - 14) / 12);
    # Perl's int() truncates toward zero like C, so this matches the reference
    return int(1461 * ($y + 4800 + $m12) / 4) + int(367 * ($m - 2 - 12 * $m12) / 12)
         - int(3 * int(($y + 4900 + $m12) / 100) / 4) + $d - 32075;
}

sub _j2date {
    my $jd = shift;
    my $l  = $jd + 68569;
    my $n  = int(4 * $l / 146097);
    $l -= int((146097 * $n + 3) / 4);
    my $i = int(4000 * ($l + 1) / 1461001);
    $l += 31 - int(1461 * $i / 4);
    my $j   = int(80 * $l / 2447);
    my $day = $l - int(2447 * $j / 80);
    $l = int($j / 11);
    my $month = $j + 2 - 12 * $l;
    my $year  = 100 * ($n - 49) + $i + $l;
    return ($year, $month, $day);
}


# ---- streamed result (#816) ---------------------------------------------------

package Smart::Wire::Client::Stream;

# The column list ({ name, oid } each), or undef when the statement gives no rows.
sub columns { $_[0]{cols} }
# The command tag of the statement after its end, for example 'SELECT 5'.
sub tag { $_[0]{tag} }

# The next row (an array reference; undef value = SQL NULL), or undef at the
# end. A server error or a lost link raises; a lost link closes the connection.
use constant CLOSED_MSG => "the connection was closed before the end of the stream\n";

sub next_row {
    my $st = shift;
    # Batch B2: the error of a stream that a later statement ended
    # (Smart::Wire::Client::_settle_stream) goes to its next fetch, once.
    if (defined(my $e = delete $st->{settle_err})) { die $e }
    # A disconnect ended the stream before its last row: that is never a
    # normal end of the rows.
    die CLOSED_MSG if $st->{closed_early};
    if (!$st->{done} && !$st->{c}{s}) {
        $st->{done} = 1;
        $st->{c}{stream} = undef;
        die CLOSED_MSG;
    }
    return $st->_pull(0);
}

# Read messages up to the next row (or, with $header, the row descriptor).
# At 'Z' or at a die, end the statement through _query_end, which recovers
# (#188 cancel and drain) and raises the error.
sub _pull {
    my ($st, $header) = @_;
    return undef if $st->{done};
    my $c = $st->{c};
    # PERF: a row that is already whole in the read buffer needs no socket
    # I/O and no write, so SIGPIPE cannot arise and the local of $SIG{PIPE}
    # (about 2 us for each row) is not needed. A message in the buffer is the
    # normal case: one read of 64 KB holds hundreds of rows. Any other case,
    # and any failure, goes through the full path below, with the same rules.
    if (!$header && !$c->{hold} && defined $c->{rbuf} && defined $c->{rpos}
        && length($c->{rbuf}) - $c->{rpos} >= 9) {
        my $t = substr($c->{rbuf}, $c->{rpos}, 1);
        if ($t eq 'Y' || $t eq 'D') {
            my $len = unpack('l>', substr($c->{rbuf}, $c->{rpos} + 5, 4));
            if ($len >= 0 && length($c->{rbuf}) - $c->{rpos} >= 9 + $len) {
                my ($r, $fail);
                my $okf = eval {
                    local $c->{reading} = 1;
                    $r = $c->_step;
                    1;
                };
                unless ($okf) {
                    $fail = $@;
                    local $SIG{PIPE} = 'IGNORE';
                    $st->_end($fail, undef);
                    return undef;
                }
                # 'row': take the row out at once, as the full path does.
                return pop @{ $c->{rq}{res}{rows} } if $r eq 'row';
                # '' (a dropped row after an error): go on in the full path.
            }
        }
    }
    local $SIG{PIPE} = 'IGNORE';
    my ($row, $end);
    my $ok = eval {
        local $c->{reading} = 1;
        while (1) {
            my $r = $c->_step;
            if (ref $r) { $end = $r; last }
            if ($r eq 'T') { $st->{cols} //= $c->{rq}{res}{columns}; last if $header; next }
            # Take the row out at once: no row stays in the driver's memory.
            if ($r eq 'row') { $row = pop @{ $c->{rq}{res}{rows} }; last }
        }
        1;
    };
    return $row if $ok && !$end;
    $st->_end($ok ? '' : $@, $end);
    return undef;
}

sub _end {
    my ($st, $err, $results) = @_;
    my $c = $st->{c};
    $st->{done} = 1;
    $c->{stream} = undef;
    # Batch B2: the command tag of this statement. A later statement can end
    # the stream (_settle_stream), so the tag of the connection is not its own.
    $st->{tag} = $c->{status_message};
    $c->_query_end($st->{sql}, $err, $err ? () : ($results // []));
}

# End the stream before its last row. See query_stream for the rules.
sub finish {
    my $st = shift;
    return 1 if $st->{done};
    my $c = $st->{c};
    if (!$c->{s}) { $st->{done} = 1; $c->{stream} = undef; return 1 }
    local $SIG{PIPE} = 'IGNORE';
    # No cancel while the server sends rows: read and discard the rest. In a
    # live test (2026-12-09) the NPS 7.2 lab appliance restarted at an early
    # finish that sent a cancel to a backend blocked on a full socket (the
    # caller had stopped reading). The cancel is the likely cause. Inside a
    # transaction a cancel would also abort it.
    # _deadline_wait ends the wait after drain_timeout seconds with no data
    # (the connection option, default 60 s; owner decision on #816).
    local $c->{wait_idle}    = $c->{drain_timeout};
    local $c->{deadline_hit} = 0;
    local $c->{early_end}    = 1;    # _recover_drain: no cancel (owner rule)
    local $c->{discard_rows} = 1;    # #951: no decode, so no error, for dropped rows
    local $c->{last_data}    = Time::HiRes::time();    # _fill_until: idle deadline
    my $end;
    my $ok = eval {
        local $c->{reading} = 1;
        while (1) {
            my $r = $c->_step;
            if (ref $r) { $end = $r; last }
            @{ $c->{rq}{res}{rows} } = () if $r eq 'row';
        }
        1;
    };
    my $err = $ok ? '' : $@;
    if (!$ok && $c->{deadline_hit}) {
        # The server sent nothing for the whole grace time. Owner rule
        # (#816): an early end never sends a cancel, also here. A cancel
        # goes only with an explicit cancel call or the query timeout. Close:
        # the connection position is not known any more, and the caller gets
        # an error, never a normal end.
        warn "smartwire: WARNING - the server sent nothing for $c->{drain_timeout} s during the "
           . "drain after an early end of a streamed result; closing the connection\n";
        $c->_close_quietly;
        $err = "early end of a streamed result: the server sent nothing for $c->{drain_timeout} s "
             . "(drain_timeout), so the connection is closed. The server may still run the "
             . "statement, and it rolls back an open transaction.\n";
    }
    $st->_end($err, $end);
    return 1;
}

sub DESTROY {
    my $st = shift;
    return if $st->{done};
    local ($@, $!, $?);
    # The stream went out of scope before its end: drain, never just close.
    eval { $st->finish; 1 } or warn "smartwire: WARNING - early end of a streamed result failed: $@";
}

# #817: the error of a server answer. NPS sends only text, so the SQLSTATE
# comes from a "(SQLSTATE xxxxx)" that the driver wrote, else from the rules
# of Smart::Wire::ErrorRules, else it is undef. As a string the object is
# the unchanged text, so "eval { ... }; warn $@" and regex checks still work.
package Smart::Wire::Client::Error;
use overload '""' => sub { $_[0]{message} }, 'bool' => sub { 1 }, fallback => 1;
sub new {
    my ($class, $text) = @_;
    my ($state) = $text =~ /\(SQLSTATE ([0-9A-Z]{5})\)/;
    $state //= Smart::Wire::ErrorRules::sqlstate_for($text);
    return bless { message => $text, sqlstate => $state }, $class;
}
sub sqlstate { $_[0]{sqlstate} }
sub message  { $_[0]{message} }

# #1066: sets a socket non-blocking for the life of the object. DESTROY
# restores the mode that was in force, also when a die unwinds the scope.
package Smart::Wire::Client::NonBlocking;
sub new {
    my ($class, $s) = @_;
    my $was = $s->blocking;
    $s->blocking(0);
    return bless { s => $s, was => $was }, $class;
}
sub DESTROY {
    my $g = shift;
    local ($@, $!);
    eval { $g->{s}->blocking($g->{was}) if $g->{s} && defined fileno $g->{s} };
}

package Smart::Wire::Client;

1;

__END__

=head1 NAME

Smart::Wire::Client - pure-Perl driver for IBM Netezza (NPS), no ODBC

=head1 SYNOPSIS

    my $c = Smart::Wire::Client->connect(
        host => 'nps-host', database => 'DEVELOPMENT',
        user => 'admin', password => 'secret');

    my $res = $c->query('SELECT id, name FROM customers');
    for my $row (@{ $res->{rows} }) {
        printf "%s %s\n", $row->[0] // 'NULL', $row->[1] // 'NULL';
    }

    # injection-safe '?' parameters
    my $r2 = $c->query_params(
        'SELECT * FROM customers WHERE name = ?', "O'Brien");

    my $n = $c->do('UPDATE customers SET active = false WHERE id = 42');

=head1 DESCRIPTION

Implements the NPS wire protocol over a plain socket using only core Perl
modules (IO::Socket::SSL for optional TLS). Verified live against NPS 7.2
and NPS 11.2. See DBD::SmartWire for the DBI interface.

=head1 AUTHOR

Smart Associates Limited, E<lt>smartwire-support@smart.associatesE<gt>

=cut

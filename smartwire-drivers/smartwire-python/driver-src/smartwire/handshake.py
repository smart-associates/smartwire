# Modified by Smart Associates (2026) from IBM/nzpy — see README-SMART.md
# for the list of changes. Original work Copyright (c) 2020 IBM; licensed
# under the Apache License 2.0 (see LICENSE).

import base64
import logging
import ssl
from getpass import getuser
from hashlib import md5
from hashlib import sha256
from os import environ, getpid, path
from platform import system
import socket
from socket import gethostname
from sys import argv
from warnings import warn

from smartwire import core
from smartwire import kerberos as _kerberos

#  CP Version
CP_VERSION_1 = 1
CP_VERSION_2 = 2
CP_VERSION_3 = 3
CP_VERSION_4 = 4
CP_VERSION_5 = 5
CP_VERSION_6 = 6

#  Handshake version
HSV2_INVALID_OPCODE = 0
HSV2_CLIENT_BEGIN = 1
HSV2_DB = 2
HSV2_USER = 3
HSV2_OPTIONS = 4
HSV2_TTY = 5
HSV2_REMOTE_PID = 6
HSV2_PRIOR_PID = 7
HSV2_CLIENT_TYPE = 8
HSV2_PROTOCOL = 9
HSV2_HOSTCASE = 10
HSV2_SSL_NEGOTIATE = 11
HSV2_SSL_CONNECT = 12
HSV2_APPNAME = 13
HSV2_CLIENT_OS = 14
HSV2_CLIENT_HOST_NAME = 15
HSV2_CLIENT_OS_USER = 16
HSV2_64BIT_VARLENA_ENABLED = 17
HSV2_CLIENT_DONE = 1000

#  PG PROTOCOL
PG_PROTOCOL_3 = 3
PG_PROTOCOL_4 = 4
PG_PROTOCOL_5 = 5

#  Authentication types
AUTH_REQ_OK = 0
AUTH_REQ_KRB4 = 1
AUTH_REQ_KRB5 = 2
AUTH_REQ_PASSWORD = 3
AUTH_REQ_CRYPT = 4
AUTH_REQ_MD5 = 5
AUTH_REQ_SHA256 = 6
#  PostgreSQL-style GSS-API exchange -- see smartwire/kerberos.py. Not the path
#  smartwire takes today (it is offered AUTH_REQ_KRB5, code 2, for the ODBC
#  and PYTHON client types that it can announce) but implemented so a
#  differently
#  configured appliance that offers it still authenticates.
AUTH_REQ_GSS = 7
AUTH_REQ_GSS_CONTINUE = 8

#  Client type
NPS_CLIENT = 0
IPS_CLIENT = 1

#  Client type ODBC / OLE-DB
NPSCLIENT_TYPE_ODBC = 2
#  Client type python
NPSCLIENT_TYPE_PYTHON = 13


def _announced_client_type(env=None):
    """The CLIENT_TYPE this driver announces (smartwire issue #10).

    Stock nzpy announces PYTHON (13). NPS 7.x predates that type: it lists
    the session as "unknown", and ``nzsession abort`` and DROP SESSION refuse
    it with 'invalid client type', so nobody can end a hung session. The
    list of client types is compiled into the NPS backend, so only the client
    can change. ODBC (2) is the universal client type of this driver
    programme (see PROTOCOL.md): a first-class client on NPS 7 and NPS 11.

    NZPY_CLIENT_TYPE=python (or 13) restores the stock announcement. This
    is the switch that the NZC build of this change introduced; the driver
    keeps that one name. The value is read one time, when this module is
    imported. Code can also set handshake.ANNOUNCED_CLIENT_TYPE before it
    connects.
    """
    env = environ if env is None else env
    value = env.get("NZPY_CLIENT_TYPE", "").strip().lower()
    if value in ("python", "13"):
        return NPSCLIENT_TYPE_PYTHON
    if value not in ("", "odbc", "2"):
        #  A wrong value must not look like a working switch.
        warn("smartwire: NZPY_CLIENT_TYPE=%r is not known (use 'python' "
             "or 'odbc'); the driver announces ODBC" % value, RuntimeWarning)
    return NPSCLIENT_TYPE_ODBC


ANNOUNCED_CLIENT_TYPE = _announced_client_type()


def parse_bool_option(name, value):
    """A boolean connect option: a bool, or the strings true/false, 1/0,
    yes/no, on/off (a URL query gives strings). Anything else raises."""
    if value is None:
        return False  # not set
    if isinstance(value, bool):
        return value
    if isinstance(value, int) and value in (0, 1):
        return bool(value)
    if isinstance(value, str):
        v = value.strip().lower()
        if v in ("true", "1", "yes", "on"):
            return True
        if v in ("false", "0", "no", "off", ""):
            return False
    raise core.ProgrammingError(
        "%s must be true or false (got %r)" % (name, value))


CLEARTEXT_REFUSAL = (
    "require_forward_secrecy needs a TLS session, but the server declined "
    "TLS (or the security level allows cleartext); the connection was "
    "closed before authentication.")


# #202: the client cipher list. Forward-secret suites first, then the
# static-RSA AES suites that NPS 7.2 needs. No 3DES, RC4, MD5 or
# unauthenticated suites, and (as the stock CPython list) no SHA-1 MAC,
# DSS or AES-CCM suites. ssl={'ciphers': '...'} replaces this list, for
# example ciphers='PROFILE=SYSTEM' for the system crypto policy (RHEL,
# FIPS) where OpenSSL supports it.
TLS_CIPHERS = ("ECDHE+AESGCM:ECDHE+CHACHA20:DHE+AESGCM:ECDHE+AES:DHE+AES:"
               "AES256-GCM-SHA384:AES128-GCM-SHA256:AES256-SHA256:"
               "AES128-SHA256:!aNULL:!eNULL:!MD5:!3DES:!RC4:!SHA1:!aDSS:"
               "!AESCCM")

_NO_CIPHER = ("NO_SHARED_CIPHER", "NO_CIPHERS_AVAILABLE",
              "NO_SUITABLE_SIGNATURE_ALGORITHM")
# #179: a real protocol-version refusal. The server (alert) or the client
# (ServerHello below the TLS 1.2 minimum) refused the version.
_OLD_PROTOCOL = ("UNSUPPORTED_PROTOCOL", "TLSV1_ALERT_PROTOCOL_VERSION",
                 "NO_PROTOCOLS_AVAILABLE", "VERSION_TOO_LOW")
# #205 review: OpenSSL reports WRONG_VERSION_NUMBER when the first bytes
# after 'S' are not a TLS record at all (a plaintext error frame, a proxy,
# the wrong port). enable_tls_v12 does not fix that.
_NOT_TLS = ("WRONG_VERSION_NUMBER", "PACKET_LENGTH_TOO_LONG",
            "HTTP_REQUEST", "RECORD_LAYER_FAILURE", "UNKNOWN_PROTOCOL",
            "RECORD_LENGTH_MISMATCH", "WRONG_SSL_VERSION")
# The same signals as text, for an OpenSSL error without a reason code.
_NOT_TLS_TEXT = ("wrong version number", "record layer failure",
                 "packet length too long", "unknown protocol",
                 "http request", "wrong ssl version")


# #179 (owner decision): every driver refuses TLS 1.0 and TLS 1.1. Python
# 3.9 sets no minimum of its own (only a system crypto policy does), so the
# driver sets it. An NPS 7.x rack with only "ssl = true" offers TLS 1.0.
TLS_MIN_VERSION = ssl.TLSVersion.TLSv1_2
TLS_VERSION_HINT = (
    "no shared TLS protocol version with the server (the driver needs TLS "
    "1.2 or later): set enable_tls_v12 = true in postgresql.conf (NPS 7.x) "
    "and restart; the file is in $NZ_DATA_DIR")


def tls_floor(ssl_context):
    """#179: raise the context minimum to TLS 1.2; never lower it."""
    current = ssl_context.minimum_version
    if (current == ssl.TLSVersion.MINIMUM_SUPPORTED
            or int(current) < int(TLS_MIN_VERSION)):
        ssl_context.minimum_version = TLS_MIN_VERSION


def tls_failure_cause(err, peer_bytes=b""):
    """#202: the cause of a failed TLS handshake, in words. peer_bytes are
    server bytes that OpenSSL did not read, for a non-TLS answer."""
    reason = (getattr(err, "reason", None) or "").upper()
    if (isinstance(err, ssl.SSLCertVerificationError)
            or "CERTIFICATE_VERIFY_FAILED" in reason):
        return "the server certificate failed verification"
    if reason in _NO_CIPHER:
        return "no shared cipher with the server"
    if reason == "SSLV3_ALERT_HANDSHAKE_FAILURE":
        # The server's alert does not say which parameter failed.
        return ("no shared cipher or other handshake parameter with the "
                "server")
    if reason in _OLD_PROTOCOL:
        return TLS_VERSION_HINT
    # The OpenSSL of the Ubuntu CI runner gives no reason code for a
    # non-TLS answer, only the text "[SSL] record layer failure".
    text_l = str(err).lower()
    if reason in _NOT_TLS or (not reason and any(
            t in text_l for t in _NOT_TLS_TEXT)):
        text = ("the server answered with non-TLS bytes (wrong port, a "
                "proxy, or a plaintext error message)")
        if peer_bytes:
            # OpenSSL has read the start (at least the 5-byte record
            # header); these are the bytes it did not read.
            text += "; the unread server bytes: %r" % peer_bytes
        return text
    if reason == "VERSION_TOO_HIGH":
        return "no shared TLS protocol version with the server"
    return "TLS error " + (reason or type(err).__name__)


def _dup_or_none(sock):
    """A second descriptor for sock, or None (a test double has none)."""
    try:
        return sock.dup()
    except (AttributeError, OSError, ValueError):
        return None


def _unread_bytes(peek, limit=80):
    """Server bytes that OpenSSL did not read, for an error message only.
    A short wait: the server sent them before the handshake failed."""
    if peek is None:
        return b""
    try:
        peek.settimeout(0.2)
        return peek.recv(limit, socket.MSG_PEEK)
    except (OSError, ValueError) as e:
        logging.getLogger(__name__).debug("no server bytes to show: %s", e)
        return b""


def forward_secret(protocol, cipher):
    """#134: True when the TLS session has forward secrecy. TLS 1.3 always
    has it. Below TLS 1.3 only an ephemeral Diffie-Hellman key exchange
    has it: OpenSSL names ECDHE-*, DHE-* and the old EDH-*. Another name
    (for example AES256-SHA256, which NPS 7.2 negotiates) is static RSA
    key transport."""
    if protocol == "TLSv1.3":
        return True
    return (cipher or "").upper().startswith(("ECDHE-", "DHE-", "EDH-"))


class Handshake():
    # #134: off unless the caller asks (also for a Handshake made without
    # __init__, as some tests do).
    _require_forward_secrecy = False

    def __init__(self, _usock, _sock, ssl, log, host=None, kerberos=False,
                 require_forward_secrecy=False):
        #  The server's own reason for a refused connection, for the caller.
        self.server_error = ""
        self._hsVersion = None
        self._protocol1 = None
        self._protocol2 = None
        self._usock = _usock
        self._sock = _sock
        # host doubles as the SPN's host component (netezza/<host>@<REALM>)
        # for a Kerberos connection; kerberos records whether the caller
        # explicitly opted in (see conn_authenticate).
        self._krb_host = host
        self._krb_requested = kerberos
        self._require_forward_secrecy = require_forward_secrecy
        self.ssl_params = ssl
        self.log = log

        #  guardium related information
        self.guardium_clientOS = system()
        # getpass.getuser() raises KeyError when the process UID has no
        # passwd entry (OpenShift/k8s arbitrary-UID containers — IBM/nzpy
        # issue #67), which would kill the whole handshake over a
        # telemetry-only value. Fall back to env, then a constant.
        try:
            self.guardium_clientOSUser = getuser()
        except Exception:
            self.guardium_clientOSUser = (environ.get('USER')
                                          or environ.get('LOGNAME')
                                          or 'unknown')
        self.guardium_clientHostName = gethostname()
        self.guardium_applName = path.basename(argv[0])

    def _ssl_verify_mode(self):
        """#74: the requested TLS verification mode: none, ca or full.

        ``ssl={'ssl_verify': 'full', 'ca_certs': ...}`` checks the chain and
        the dialled host name; ``'ca'`` checks the chain only; ``ca_certs``
        alone means ``'ca'`` (as before); nothing means ``'none'``. This
        mirrors smartwire_async._build_ssl_context."""
        params = self.ssl_params if isinstance(self.ssl_params, dict) else {}
        mode = str(params.get('ssl_verify') or 'none').strip().lower()
        if mode == 'none' and params.get('ca_certs'):
            mode = 'ca'
        if mode not in ('none', 'ca', 'full'):
            raise core.InterfaceError(
                "ssl_verify must be none, ca or full (got %r)"
                % params.get('ssl_verify'))
        return mode

    def startup(self, database, securityLevel, user, password, pgOptions):
        #  Negotiate the handshake version (connection protocol)
        if not self.conn_handshake_negotiate(self._sock.write, self._sock.read,
                                             self._sock.flush, self._hsVersion,
                                             self._protocol2):
            self.log.info("Handshake negotiation unsuccessful")
            return False

        self.log.debug("Sending handshake information to server")
        if not self.conn_send_handshake_info(self._sock.write, self._sock.read,
                                             self._sock.flush, database,
                                             securityLevel, self._hsVersion,
                                             self._protocol1, self._protocol2,
                                             user, pgOptions):
            self.log.warning("Error in conn_send_handshake_info")
            return False

        if not self.conn_authenticate(self._sock.write, self._sock.read,
                                      self._sock.flush, password):
            self.log.warning("Error in conn_authenticate")
            return False

        if not self.conn_connection_complete(self._sock.read):
            self.log.warning("Error in conn_connection_complete")
            return False

        return self._sock

    def conn_handshake_negotiate(self, _write, _read, _flush,
                                 _hsVersion, _protocol2):
        version = CP_VERSION_6
        self.log.debug("Latest-handshake version (conn-protocol) "
                       "= %s", version)

        while(1):
            if version == CP_VERSION_6:
                version = CP_VERSION_6

            if version == CP_VERSION_5:
                version = CP_VERSION_5

            if version == CP_VERSION_4:
                version = CP_VERSION_4

            if version == CP_VERSION_3:
                version = CP_VERSION_3

            if version == CP_VERSION_2:
                version = CP_VERSION_2

            self.log.debug("sending version: %s", version)
            val = bytearray(core.h_pack(HSV2_CLIENT_BEGIN) +
                            core.h_pack(version))
            _write(core.i_pack(len(val) + 4))
            _write(val)
            _flush()

            self.log.info("sent handshake negotiation block successfully")

            beresp = _read(1)

            self.log.debug("Got response: %s", beresp)

            if beresp == b'N':
                self._hsVersion = version
                self._protocol2 = 0
                return True
            elif beresp == b'M':
                version = _read(1)
                if version == b'2':
                    version = CP_VERSION_2
                if version == b'3':
                    version = CP_VERSION_3
                if version == b'4':
                    version = CP_VERSION_4
                if version == b'5':
                    version = CP_VERSION_5
            elif beresp == b"E":
                self.log.warning("Bad attribute value error")
                return False
            else:
                self.log.warning("Bad protocol error")
                return False

    def conn_send_handshake_info(self, _write, _read, _flush, _database,
                                 securityLevel, _hsVersion,
                                 _protocol1, _protocol2,
                                 user, pgOptions):
        #  We need database information at the backend in order to
        #  select security restrictions. So always send the database first
        if not self.conn_send_database(_write, _read, _flush, _database):
            return False

        #  If the backend supports security features and if the driver
        #  requires secured session, negotiate security requirements now
        if not self.conn_secure_session(securityLevel):
            return False

        if not self.conn_set_next_dataprotocol(self._protocol1,
                                               self._protocol2):
            return False

        if self._hsVersion == CP_VERSION_6 or \
                self._hsVersion == CP_VERSION_4:
            return self.conn_send_handshake_version4(self._sock.write,
                                                     self._sock.read,
                                                     self._sock.flush,
                                                     self._protocol1,
                                                     self._protocol2,
                                                     self._hsVersion,
                                                     user, pgOptions)
        elif self._hsVersion == CP_VERSION_5 or self._hsVersion == \
                CP_VERSION_3 or self._hsVersion == CP_VERSION_2:
            return self.conn_send_handshake_version2(self._sock.write,
                                                     self._sock.read,
                                                     self._sock.flush,
                                                     self._protocol1,
                                                     self._protocol2,
                                                     self._hsVersion,
                                                     user, pgOptions)

        return True

    def conn_send_database(self, _write, _read, _flush, _database):
        db = None
        if _database is not None:
            if isinstance(_database, str):
                db = _database.encode('utf8')
            self.log.info("Database name: %s", str(db, 'utf8'))

            val = bytearray(core.h_pack(HSV2_DB))
            val.extend(db + core.NULL_BYTE)
            _write(core.i_pack(len(val) + 4))
            _write(val)
            _flush()

        beresp = _read(1)
        self.log.info("Backend response: %s", str(beresp, 'utf8'))
        if beresp == b'N':
            return True
        elif beresp == core.ERROR_RESPONSE:
            self.log.warning("ERROR_AUTHOR_BAD")
            return False
        else:
            self.log.warning("Unknown response")
            return False

    def conn_set_next_dataprotocol(self, _protocol1, _protocol2):
        if self._protocol2 == 0:
            self._protocol2 = PG_PROTOCOL_5
        elif _protocol2 == 5:
            self._protocol2 = PG_PROTOCOL_4
        elif _protocol2 == 4:
            self._protocol2 = PG_PROTOCOL_3
        else:
            return False

        self._protocol1 = PG_PROTOCOL_3
        self.log.debug("Connection protocol set to : %s %s",
                       self._protocol1, self._protocol2)
        return True

    def close_hard(self):
        """Close the TCP session now (#134 review). A makefile() object keeps
        the descriptor open after socket.close(), so the session stayed open
        until garbage collection. shutdown() ends it at once."""
        try:
            self._usock.shutdown(socket.SHUT_RDWR)
        except (OSError, ValueError):
            pass
        for obj in (self._sock, self._usock):
            try:
                obj.close()
            except Exception:  # closing only; the caller raises the cause
                pass

    def _check_forward_secrecy(self):
        """#134: run after the TLS handshake and before any login byte. A
        session without forward secrecy can be decrypted later by anyone
        who gets the server's RSA key. Warn once for this connection, or
        refuse when require_forward_secrecy is set."""
        protocol = self._usock.version()
        cipher = (self._usock.cipher() or (None,))[0]
        if forward_secret(protocol, cipher):
            return
        if self._require_forward_secrecy:
            self.close_hard()
            raise core.InterfaceError(
                "TLS session has no forward secrecy (protocol %s, cipher %s);"
                " require_forward_secrecy refuses it, so the connection was "
                "closed before authentication." % (protocol, cipher))
        self.log.warning(
            "TLS session without forward secrecy (%s %s): a recorded session "
            "can be decrypted later with the server's RSA key; set "
            "require_forward_secrecy to refuse such sessions",
            protocol, cipher)

    def conn_secure_session(self, securityLevel):
        information = HSV2_SSL_NEGOTIATE
        currSecLevel = securityLevel
        ssl_context = None
        secured = False
        while information != 0:
            if information == HSV2_SSL_NEGOTIATE:
                # SecurityLevel meaning
                # ---------------------------------------
                #      0    Preferred Unsecured session
                #      1    Only Unsecured session
                #      2    Preferred Secured session
                #      3    Only Secured session
                #
                self.log.debug("Security Level requested = %s", currSecLevel)
                opcode = information

            if information == HSV2_SSL_CONNECT:
                opcode = information

            val = bytearray(core.h_pack(opcode) + core.i_pack(currSecLevel))
            self._sock.write(core.i_pack(len(val) + 4))
            self._sock.write(val)
            self._sock.flush()

            if information == HSV2_SSL_CONNECT:
                # #205 review: a second descriptor for the TCP session, so
                # that a failed handshake can show the server's non-TLS
                # bytes. wrap_socket closes its own descriptor on failure.
                peek = _dup_or_none(self._usock)
                try:
                    # #74: in full mode bind the verified chain to the host
                    # the caller dialled; before, no name was ever checked.
                    if verify_mode == 'full':
                        self._usock = ssl_context.wrap_socket(
                            self._usock, server_hostname=self._krb_host)
                    else:
                        self._usock = ssl_context.wrap_socket(self._usock)
                    self._sock = core._ExactFile(
                        self._usock.makefile(mode="rwb"))
                    secured = True
                    self.log.info("Secured Connect Success")
                except ssl.SSLError as tls_err:
                    # #202: name the cause. Before, this read only "Error in
                    # handshake". The handshake has started, so there is no
                    # fallback to cleartext at any securityLevel.
                    peer_bytes = _unread_bytes(peek)
                    self.close_hard()
                    raise core.InterfaceError(
                        "TLS handshake failed: %s (%s); the connection was "
                        "closed before authentication"
                        % (tls_failure_cause(tls_err, peer_bytes), tls_err)
                    ) from tls_err
                finally:
                    if peek is not None:
                        peek.close()
                self._check_forward_secrecy()

            if information != 0:
                beresp = self._sock.read(1)
                self.log.debug("Got response =%s", beresp)
                if beresp == b'S':
                    #  The backend sends 'S' only in 3 cases
                    #  Client requests strict SSL and backend
                    #  supports it. Client requests preferred
                    #  SSL and backend supports it. Client
                    #  requests preferred non-SSL, but
                    #  backend supports only secured sessions.

                    if not isinstance(self.ssl_params, dict):
                        self.ssl_params = {}
                    try:
                        import ssl

                        ca_certs = self.ssl_params.get('ca_certs')
                        verify_mode = self._ssl_verify_mode()
                        ssl_context = ssl.create_default_context(
                            cafile=ca_certs)
                        # #202: stock CPython 3.10+ sets a default cipher
                        # list with no static-RSA key exchange, and NPS 7.2
                        # offers only static RSA (AES256-SHA256): no TLS to
                        # 7.2 at all. The list is set below, outside this
                        # try, so a bad list can never fall back to
                        # cleartext.
                        # check_hostname must be set before verify_mode.
                        ssl_context.check_hostname = (verify_mode == 'full')
                        if verify_mode == 'none':
                            ssl_context.verify_mode = ssl.CERT_NONE
                        else:
                            ssl_context.verify_mode = ssl.CERT_REQUIRED

                        information = HSV2_SSL_CONNECT

                    except ImportError:
                        raise core.InterfaceError("SSL required but ssl "
                                             "module not available in this "
                                             "python installation")

                    except (FileNotFoundError, PermissionError,
                            IsADirectoryError) as file_err:
                        # #446: a ca_certs file that cannot be read raised a
                        # raw FileNotFoundError. It is a client setting
                        # error; never fall back to cleartext for it.
                        self.close_hard()
                        raise core.InterfaceError(
                            "TLS setup failed: the ca_certs file %r cannot "
                            "be read (%s); the connection was closed before "
                            "authentication" % (ca_certs, file_err)
                        ) from file_err
                    except ssl.SSLError as ssl_err:
                        # A broken TLS *configuration* (e.g. an unreadable or
                        # malformed ca_certs pin file) must never silently
                        # downgrade to a cleartext session when the caller
                        # asked for verification or for "only secured":
                        # that converted a typo in a filename into an
                        # unencrypted connection. Only the
                        # prefer-secured-no-verification case may fall back.
                        if verify_mode != 'none' or currSecLevel >= 3:
                            raise core.InterfaceError(
                                "TLS setup failed (%s) and the connection is "
                                "configured for verification/securityLevel 3; "
                                "refusing to continue in cleartext" % ssl_err)
                        if self._require_forward_secrecy:
                            # #134: no cleartext fallback with the option.
                            self.close_hard()
                            raise core.InterfaceError(
                                "TLS setup failed (%s); require_forward_"
                                "secrecy refuses a cleartext fallback, so the "
                                "connection was closed before authentication."
                                % ssl_err)
                        if currSecLevel == 2:
                            self.log.debug("Problem establishing "
                                           "secured session")
                            self.log.debug("Attempting unsecured session")
                            currSecLevel = 1
                            information = HSV2_SSL_NEGOTIATE
                            continue
                        self.log.warning("Problem establishing "
                                         "secured session")
                        return False

                    # #202: the driver's own cipher list, so that it does
                    # not depend on how Python was built. Forward-secret
                    # suites first; the static-RSA AES suites are for NPS
                    # 7.2 (#134 warns about them, require_forward_secrecy
                    # refuses them). TLS 1.3 suites and the security level are
                    # not changed; #179 sets the protocol floor below.
                    ciphers = self.ssl_params.get('ciphers') or TLS_CIPHERS
                    try:
                        ssl_context.set_ciphers(ciphers)
                    except ssl.SSLError as cipher_err:
                        self.close_hard()
                        raise core.InterfaceError(
                            "the TLS cipher list is invalid (ssl ciphers=%r: "
                            "%s); the connection was closed before "
                            "authentication" % (ciphers, cipher_err))
                    # #179: the protocol floor, after the cipher list, so a
                    # ciphers override can never lower it.
                    tls_floor(ssl_context)

                if beresp == b'N':
                    # The answer byte arrives in CLEARTEXT, before any TLS
                    # exists, so an on-path attacker can flip 'S' to 'N' and
                    # strip the encryption the caller demanded. Level 3 means
                    # "only secured session": accepting 'N' under it silently
                    # voided that guarantee. Fail closed. After the TLS
                    # upgrade, 'N' is the server's last answer and arrives
                    # inside TLS: that is not a refusal (#12; before this,
                    # level 3 could never connect, live test 2026-11-03).
                    if securityLevel >= 3 and not secured:
                        raise core.InterfaceError(
                            "server (or an on-path attacker) refused TLS "
                            "('N') but securityLevel=3 requires a secured "
                            "session; refusing to continue in cleartext")
                    # A ca_certs pin is a request for a verified TLS
                    # session (#39). Before this check, an on-path 'N'
                    # at securityLevel 0-2 voided the pin, and a later
                    # AUTH_REQ_PASSWORD got the password in cleartext.
                    ssl_params = self.ssl_params if isinstance(
                        self.ssl_params, dict) else {}
                    if self._ssl_verify_mode() != 'none' and not secured:
                        raise core.InterfaceError(
                            "server (or an on-path attacker) refused TLS "
                            "('N') but ca_certs/ssl_verify requests a "
                            "verified TLS session; refusing to continue in "
                            "cleartext")
                    # #868 review: ssl=True or an ssl dict is a request
                    # for TLS. Before, at level 2 (also level 0, which #868
                    # raises to 2) an 'N' from the server or an on-path
                    # attacker gave a cleartext session with no log.
                    if self.ssl_params is not None \
                            and self.ssl_params is not False and not secured:
                        self.close_hard()
                        raise core.InterfaceError(
                            "server (or an on-path attacker) refused TLS "
                            "('N') but ssl=%r requests a TLS session; "
                            "refusing to continue in cleartext. Remove the "
                            "ssl option to allow a cleartext session"
                            % (self.ssl_params,))
                    # #134 amendment: the option demands TLS. Cleartext is
                    # worse than a TLS session without forward secrecy.
                    if self._require_forward_secrecy and not secured:
                        self.close_hard()
                        raise core.InterfaceError(CLEARTEXT_REFUSAL)
                    if information == HSV2_SSL_NEGOTIATE:
                        self.log.debug("Attempting unsecured session")
                    information = 0
                    return True

                if beresp == b'E':
                    #  If 'E' is received, because the SSL
                    #  session establishment failed, and we are
                    #  requesting preferred secured session,
                    #  we will have to attempt a non secured session.
                    #  If this also fails, we have to error out.
                    #  To achieve this, we now negotiate for
                    #  essential non-secured session
                    self.log.warning("Error: connection failed")
                    return False

    def conn_send_handshake_version2(self, _write, _read, _flush, _protocol1,
                                     _protocol2, _hsVersion, user, pgOptions):
        if isinstance(user, str):
            user = user.encode('utf8')

        information = HSV2_USER
        val = bytearray(core.h_pack(information))
        val.extend(user + core.NULL_BYTE)
        information = HSV2_PROTOCOL

        while information != 0:
            _write(core.i_pack(len(val) + 4))
            _write(val)
            _flush()
            beresp = _read(1)
            self.log.info("Backend response: %s", str(beresp, 'utf8'))
            if beresp == b'N':
                if information == HSV2_PROTOCOL:
                    val = bytearray(core.h_pack(information) +
                                    core.h_pack(_protocol1) +
                                    core.h_pack(_protocol2))
                    information = HSV2_REMOTE_PID
                    continue

                if information == HSV2_REMOTE_PID:
                    val = bytearray(core.h_pack(information) +
                                    core.i_pack(getpid()))
                    information = HSV2_OPTIONS
                    continue

                if information == HSV2_OPTIONS:
                    if pgOptions is not None:
                        val = bytearray(core.h_pack(information))
                        val.extend(pgOptions.encode('utf8') +
                                   core.NULL_BYTE)
                    information = HSV2_CLIENT_TYPE
                    continue

                if information == HSV2_CLIENT_TYPE:
                    val = bytearray(core.h_pack(information) +
                                    core.h_pack(ANNOUNCED_CLIENT_TYPE))
                    if _hsVersion == CP_VERSION_5 or _hsVersion \
                            == CP_VERSION_6:
                        information = HSV2_64BIT_VARLENA_ENABLED
                    else:
                        information = HSV2_CLIENT_DONE
                    continue

                if information == HSV2_64BIT_VARLENA_ENABLED:
                    val = bytearray(core.h_pack(information) +
                                    core.h_pack(IPS_CLIENT))
                    information = HSV2_CLIENT_DONE
                    continue

                if information == HSV2_CLIENT_DONE:
                    val = bytearray(core.h_pack(information))
                    information = 0
                    _write(core.i_pack(len(val) + 4))
                    _write(val)
                    _flush()
                    return True

            elif beresp == core.ERROR_RESPONSE:
                self.log.warning("ERROR_CONN_FAIL")
                return False

    def conn_send_handshake_version4(self, _write, _read, _flush,
                                     _protocol1, _protocol2,
                                     _hsVersion, user, pgOptions):
        if isinstance(user, str):
            user = user.encode('utf8')

        information = HSV2_USER
        val = bytearray(core.h_pack(information))
        val.extend(user + core.NULL_BYTE)
        information = HSV2_APPNAME

        while information != 0:
            _write(core.i_pack(len(val) + 4))
            _write(val)
            _flush()
            beresp = _read(1)
            self.log.info("Backend response: %s", str(beresp, 'utf8'))
            if beresp == b'N':
                if information == HSV2_APPNAME:
                    #  App name
                    val = bytearray(core.h_pack(information))
                    val.extend(self.guardium_applName.encode('utf8') +
                               core.NULL_BYTE)
                    self.log.debug("Appname :%s", self.guardium_applName)
                    information = HSV2_CLIENT_OS
                    continue

                if information == HSV2_CLIENT_OS:
                    #  OS name
                    val = bytearray(core.h_pack(information))
                    val.extend(self.guardium_clientOS.encode('utf8') +
                               core.NULL_BYTE)
                    self.log.debug("Client OS :%s", self.guardium_clientOS)
                    information = HSV2_CLIENT_HOST_NAME
                    continue

                if information == HSV2_CLIENT_HOST_NAME:
                    #  Client Host name
                    val = bytearray(core.h_pack(information))
                    val.extend(self.guardium_clientHostName.encode('utf8') +
                               core.NULL_BYTE)
                    self.log.debug("Client hostname :%s",
                                   self.guardium_clientHostName)
                    information = HSV2_CLIENT_OS_USER
                    continue

                if information == HSV2_CLIENT_OS_USER:
                    #  client OS User name
                    val = bytearray(core.h_pack(information))
                    val.extend(self.guardium_clientOSUser.encode('utf8') +
                               core.NULL_BYTE)
                    self.log.debug("Client OS user :%s",
                                   self.guardium_clientOSUser)
                    information = HSV2_PROTOCOL
                    continue

                if information == HSV2_PROTOCOL:
                    val = bytearray(core.h_pack(information) +
                                    core.h_pack(_protocol1) +
                                    core.h_pack(_protocol2))
                    information = HSV2_REMOTE_PID
                    continue

                if information == HSV2_REMOTE_PID:
                    val = bytearray(core.h_pack(information) +
                                    core.i_pack(getpid()))
                    information = HSV2_OPTIONS
                    continue

                if information == HSV2_OPTIONS:
                    if pgOptions is not None:
                        val = bytearray(core.h_pack(information))
                        val.extend(pgOptions.encode('utf8') + core.NULL_BYTE)
                    information = HSV2_CLIENT_TYPE
                    continue

                if information == HSV2_CLIENT_TYPE:
                    val = bytearray(core.h_pack(information) +
                                    core.h_pack(ANNOUNCED_CLIENT_TYPE))
                    if _hsVersion == CP_VERSION_5 or \
                            _hsVersion == CP_VERSION_6:
                        information = HSV2_64BIT_VARLENA_ENABLED
                    else:
                        information = HSV2_CLIENT_DONE
                    continue

                if information == HSV2_64BIT_VARLENA_ENABLED:
                    val = bytearray(core.h_pack(information) +
                                    core.h_pack(IPS_CLIENT))
                    information = HSV2_CLIENT_DONE
                    continue

                if information == HSV2_CLIENT_DONE:
                    val = bytearray(core.h_pack(information))
                    information = 0
                    _write(core.i_pack(len(val) + 4))
                    _write(val)
                    _flush()
                    return True

            elif beresp == core.ERROR_RESPONSE:
                self.log.warning("ERROR_CONN_FAIL")
                return False

    def conn_authenticate(self, _write, _read, _flush, password):
        if isinstance(password, str):
            password = password.encode('utf8')

        beresp = _read(1)
        self.log.debug("Got response: %s", beresp)

        if beresp == core.ERROR_RESPONSE:
            # #446: keep the server's reason (for example "No user name
            # specified."). Before, the caller saw only "Error in
            # handshake".
            error = self._read_handshake_error(_read)
            self.server_error = error.strip().strip("\x00").strip()
            self.log.warning("Authentication error: %s", self.server_error)
            return False
        if beresp != core.AUTHENTICATION_REQUEST:
            self.log.warning("Authentication error")
            return False

        self.log.debug("auth got 'R' - request for password")
        areq = core.i_unpack(_read(4))[0]
        self.log.debug("areq =%s", areq)

        if areq == AUTH_REQ_OK:
            if self._krb_requested:
                # (#42) kerberos=True asks the server to prove its identity.
                # A bare AUTH_OK with no Kerberos exchange proves nothing:
                # any rogue server or on-path peer can send it.
                raise core.InterfaceError(
                    "kerberos=True was requested but the server sent "
                    "AUTH_OK with no Kerberos exchange; the server is not "
                    "authenticated, refusing to continue")
            self.log.info("success")
            return True

        # A Kerberos-mapped user is offered code 2 or 7 depending on the
        # CLIENT_TYPE smartwire announced -- see kerberos.py's module docstring.
        # Refuse to go further if the caller did not pass kerberos=True:
        # silently attempting a GSSAPI exchange for a caller who passed a
        # password would hide the fact that the password was never used.
        if areq in (AUTH_REQ_KRB5, AUTH_REQ_GSS):
            if not self._krb_requested:
                # #786: NPS sends the same code for a user name that does
                # not exist, so the text must not send a caller with a
                # mistyped name to Kerberos only.
                raise core.InterfaceError(
                    "the server asks for Kerberos login for this user "
                    "(authentication code %d). NPS sends this code also "
                    "when the user name does not exist: check the user "
                    "name, or connect with kerberos=True to use Kerberos"
                    % areq)
            if areq == AUTH_REQ_KRB5:
                self.log.info("performing legacy krb5_sendauth exchange")
                _kerberos.sendauth_exchange(_write, _read, _flush, self._krb_host)
            else:
                self.log.info("performing GSS-API token exchange")

                def _read_i32():
                    return core.i_unpack(_read(4))[0]

                def _send_framed(token):
                    _write(core.i_pack(len(token) + 4))
                    _write(token)

                _kerberos.gss_exchange(_write, _read, _flush, self._krb_host,
                                       _read_i32, _send_framed)
            # Either exchange consumes its own 'R'+AUTH_REQ_OK on success;
            # conn_connection_complete reads the standard post-auth stream
            # from here exactly as it does for password auth.
            return True

        if self._krb_requested:
            # Asked for Kerberos, offered a password code: there is no
            # ticket-based path here at all, so say so plainly instead of
            # silently falling back to a password that may not even have
            # been supplied.
            raise core.InterfaceError(
                "kerberos=True was requested but the server offered "
                "password auth code %d -- this user is not Kerberos-mapped "
                "on this appliance" % areq)

        if areq == AUTH_REQ_PASSWORD:
            self.log.info("Plain password requested")
            _write(core.i_pack(len(password + core.NULL_BYTE) + 4))
            _write(password + core.NULL_BYTE)
            _flush()

        if areq == AUTH_REQ_MD5:
            self.log.info("Password type is MD5")
            salt = _read(2)
            if password is None:
                raise core.InterfaceError(
                    "server requesting MD5 password authentication, "
                    "but no password was provided")
            md5encoded = md5(salt+password)
            md5pwd = base64.standard_b64encode(md5encoded.digest())
            pwd = md5pwd.rstrip(b"=")

            # Int32 - Message length including self.
            # String - The password.  Password may be encrypted.
            _write(core.i_pack(len(pwd + core.NULL_BYTE) + 4))
            _write(pwd + core.NULL_BYTE)
            _flush()

        if areq == AUTH_REQ_SHA256:
            self.log.info("Password type is SSH")
            salt = _read(2)
            if password is None:
                raise core.InterfaceError("server requesting MD5 password "
                                     "authentication, but no password "
                                     "was provided")
            sha256encoded = sha256(salt+password)
            sha256pwd = base64.standard_b64encode(sha256encoded.digest())
            pwd = sha256pwd.rstrip(b"=")

            # Int32 - Message length including
            # String - The password.  Password may be encrypted.
            _write(core.i_pack(len(pwd + core.NULL_BYTE) + 4))
            _write(pwd + core.NULL_BYTE)
            _flush()

        return True

    @staticmethod
    def _read_handshake_error(_read):
        """The text of a handshake ERROR_RESPONSE ('E').

        NPS 11.2 (seen on 11.2.1.14) sends a rejected login as a BARE
        NUL-terminated string after the 'E' -- no 4-byte pad, no length. The
        old code always skipped 4 bytes and read the next 4 as a length, so
        "Password authentication failed ..." became pad "Pass" + length "word"
        (0x776F7264 = 2003792484) and the caller saw "server closed the
        connection (wanted 2003792484 bytes, got 43)": a wrong password looked
        like a dead server, and pools that tell the two apart switched
        themselves off. The header form is still honoured when the byte after
        'E' is not text. Decided on ONE byte and read byte-wise after that:
        reading a fixed 8 would block on a live socket for a message shorter
        than that, until the server hung up and the text was lost."""
        first = _read(1)
        if first and first != core.NULL_BYTE and (32 <= first[0] < 127):
            buf = bytearray(first)
            while len(buf) < 65536:
                try:
                    b = _read(1)
                except Exception:
                    break
                if not b or b == core.NULL_BYTE:
                    break
                buf += b
            return str(bytes(buf), 'utf8', 'replace')
        _read(3)  # rest of the pad
        length = core.i_unpack(_read(4))[0]
        return str(_read(length), 'utf8', 'replace')

    backend_key_data = None

    def conn_connection_complete(self, _read):
        while (1):
            response = _read(1)
            self.log.info("backend response: %s", str(response, 'utf8'))

            if response == core.ERROR_RESPONSE:
                error = self._read_handshake_error(_read)
                self.log.warning("Error occured, server response:%s", error)
                self.server_error = error.strip().strip("\x00").strip()
                return False

            if response != core.AUTHENTICATION_REQUEST:
                _read(4)
                #  do not use just ignore
                length = core.i_unpack(_read(4))[0]

            if response == core.AUTHENTICATION_REQUEST:
                areq = core.i_unpack(_read(4))[0]
                self.log.info("backend response: %s", areq)

            if response == core.NOTICE_RESPONSE:
                notices = str(_read(length), 'utf8')
                self.log.debug("Response received from "
                               "backend: %s", notices)

            if response == core.BACKEND_KEY_DATA:
                # Kept for the CancelRequest of query_timeout and
                # Connection.cancel() (#102, docs/session-settings.md s.7).
                pid = core.i_unpack(_read(4))[0]
                self.log.debug("Backend response PID: %s", pid)
                key = core.i_unpack(_read(4))[0]
                self.backend_key_data = (pid, key)

            if response == core.READY_FOR_QUERY:
                self.log.info("Authentication Successful")
                return True

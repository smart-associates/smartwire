# Added by Smart Associates (2026) — Kerberos authentication for smartwire.
# See README-SMART.md for the full change log.
#
# The appliance offers one of two Kerberos exchanges, chosen by the
# CLIENT_TYPE the driver announced during the handshake — NOT by anything
# the client asks for. smartwire announces ODBC (2) by default (PYTHON (13)
# with NZPY_CLIENT_TYPE=python). A live sweep against NPS 7.2 puts both
# on the AUTH_REQ_KRB5 (code 2) path (only
# client types 3 and 11 are offered the GSS path, code 7). Both are
# implemented here — code 7 so a differently-configured appliance that
# offers it still works instead of failing on "unsupported auth code 7".
#
# This is a straight idiomatic port of the same exchange already
# live-verified in Smart Associates' C reference driver
# (smartwire-drivers/smartwire-c/src/smartwire.c) — read that file's
# "---- Kerberos ----" section for the wire-level narrative; the comments
# below assume it and focus on what differs in Python.
#
# GSSAPI is a RUNTIME capability only. We call the system
# libgssapi_krb5.so.2 (or Heimdal's libgssapi.so.3) through ctypes rather
# than depending on the 'gssapi' PyPI package, which needs krb5-devel and
# a C compiler at *install* time — unacceptable for a driver that is
# vendored into other products and shipped to customers. Importing smartwire,
# or this module, on a host with no Kerberos runtime at all still works;
# only an actual Kerberos connection attempt fails, with a clear message
# telling the operator what to install or to use a password instead.

import ctypes
import sys

# ---- GSSAPI v2 C ABI (RFC 2744) --------------------------------------------
# Layouts are ABI-stable across MIT krb5 and Heimdal and have not changed
# in either in decades; this is the same restatement smartwire.c uses, so
# both drivers are provably talking to the library the same way.

OM_uint32 = ctypes.c_uint32


class _GssBuffer(ctypes.Structure):
    _fields_ = [("length", ctypes.c_size_t), ("value", ctypes.c_void_p)]


class _GssOidDesc(ctypes.Structure):
    _fields_ = [("length", OM_uint32), ("elements", ctypes.c_void_p)]


GSS_C_MUTUAL_FLAG = 2          # ap-options mutual-required, matching the capture
GSS_S_CONTINUE_NEEDED = 1      # supplementary bit 0 of the major status
GSS_ERROR_MASK = 0xFFFF0000    # routine + calling error fields
GSS_C_GSS_CODE = 1
GSS_C_MECH_CODE = 2

# DER-encoded OID bodies, spelled out so no GSSAPI *data* symbol (the
# least portable part of the ABI) has to be resolved via ctypes.
_OID_KRB5 = bytes([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02])
_OID_HOSTBASED_SERVICE = bytes(
    [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x01, 0x04])


class KerberosUnavailable(Exception):
    """No usable GSSAPI runtime (MIT krb5 or Heimdal) is installed."""


class KerberosError(Exception):
    """A GSSAPI call, or the server-side sendauth/GSS exchange, failed."""


_lib = None   # resolved once per process: dlopen/dlsym cost is real,
              # and a connection pool would otherwise pay it every connect


_LINUX_NAMES = ("libgssapi_krb5.so.2", "libgssapi_krb5.so", "libgssapi.so.3")
# macOS (#99): dyld searches the current directory for a bare leaf name, so a
# library planted where the client starts would load. Only absolute paths of
# the system framework and of the Homebrew krb5 prefixes are tried there.
_DARWIN_PATHS = (
    "/System/Library/Frameworks/GSS.framework/GSS",
    "/opt/homebrew/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
    "/usr/local/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
)


def _candidates(platform=None):
    """The GSSAPI libraries to try, in order. On macOS every entry is an
    absolute path; a bare name is never given to dlopen there."""
    platform = sys.platform if platform is None else platform
    if platform == "darwin":
        return _DARWIN_PATHS
    return _LINUX_NAMES


def _load():
    global _lib
    if _lib is not None:
        return _lib
    tried = []
    # Versioned soname first: what every distro actually ships, and it
    # survives a host with the runtime but not the -devel symlink.
    for name in _candidates():
        try:
            lib = ctypes.CDLL(name)
        except OSError as e:
            tried.append("%s (%s)" % (name, e))
            continue
        for fn in ("gss_import_name", "gss_init_sec_context",
                   "gss_delete_sec_context", "gss_release_name",
                   "gss_release_buffer", "gss_display_status"):
            if not hasattr(lib, fn):
                raise KerberosUnavailable(
                    "loaded %s but it is missing the standard gss_* entry "
                    "points — check that it is really the MIT/Heimdal "
                    "GSSAPI runtime" % name)
            getattr(lib, fn).restype = OM_uint32
        _lib = lib
        return lib
    raise KerberosUnavailable(
        "Kerberos authentication requires the system GSSAPI runtime, which "
        "could not be loaded (tried: %s). Install it (RHEL/CentOS: "
        "krb5-libs; Debian/Ubuntu: libgssapi-krb5-2), or connect with a "
        "password instead." % "; ".join(tried))


def _status_text(lib, code, status_type):
    """Collect one GSSAPI status chain into a string — the mech-specific
    chain carries the actual krb5 text an operator can act on."""
    minor = OM_uint32(0)
    message_context = OM_uint32(0)
    parts = []
    while True:
        buf = _GssBuffer()
        maj = lib.gss_display_status(
            ctypes.byref(minor), OM_uint32(code), status_type, None,
            ctypes.byref(message_context), ctypes.byref(buf))
        if maj & GSS_ERROR_MASK:
            break
        if buf.value and buf.length:
            parts.append(ctypes.string_at(buf.value, buf.length).decode(
                "utf-8", "replace"))
        lib.gss_release_buffer(ctypes.byref(minor), ctypes.byref(buf))
        if not message_context.value:
            break
    return "; ".join(parts)


def _fail(lib, what, major, minor):
    """Turn a GSSAPI failure into the message an operator needs. The
    single most common cause is "no ticket / expired ticket", and the raw
    GSSAPI text for it tells a DBA nothing actionable — call out kinit
    explicitly. Everything else is reported verbatim (both status
    chains), never swallowed."""
    gtext = _status_text(lib, major, GSS_C_GSS_CODE)
    mtext = _status_text(lib, minor, GSS_C_MECH_CODE)
    hay = mtext + " " + gtext
    if "credentials cache" in hay or "No credentials" in hay or \
            "not found in cache" in hay or "credentials available" in hay:
        raise KerberosError(
            "no Kerberos ticket — run kinit and retry (%s: %s)" % (what, mtext))
    if "expired" in hay:
        raise KerberosError(
            "Kerberos ticket expired — run kinit and retry (%s: %s)" % (what, mtext))
    if "Server not found" in hay:
        raise KerberosError(
            "Kerberos: SPN netezza/<host> is not in the KDC — host must be "
            "the appliance FQDN exactly as it appears in the appliance's "
            "own keytab (%s: %s)" % (what, mtext))
    if "Clock skew" in hay:
        raise KerberosError(
            "Kerberos: clock skew between this host and the KDC is too "
            "great (%s: %s)" % (what, mtext))
    raise KerberosError("Kerberos %s failed: %s / %s" % (what, gtext, mtext))


def _require_mutual(complete, ret_flags, what):
    """The server is authenticated only when the context is complete and
    GSS_C_MUTUAL_FLAG is in the returned flags (#42)."""
    if not complete or not (ret_flags & GSS_C_MUTUAL_FLAG):
        raise KerberosError(
            "Kerberos: %s did not complete mutual authentication (context "
            "complete=%s, flags=0x%x); the server is not authenticated"
            % (what, bool(complete), ret_flags))


class _Context(object):
    """One GSS security context, from SPN import to release. The service
    component is the literal "netezza" — the same constant sent in
    plaintext as the sendauth service name, and the sole entry in the
    appliance's keytab."""

    def __init__(self, host):
        self.lib = _load()
        self.ctx = ctypes.c_void_p(0)
        self.target = ctypes.c_void_p(0)
        spn = ("netezza@%s" % host).encode("utf-8")
        # ctypes owns this buffer for the life of the import call; GSSAPI
        # copies out of it, so it does not need to outlive gss_import_name.
        namebuf = ctypes.create_string_buffer(spn, len(spn))
        inbuf = _GssBuffer(len(spn), ctypes.cast(namebuf, ctypes.c_void_p))
        oid = _GssOidDesc(len(_OID_HOSTBASED_SERVICE),
                          ctypes.cast(ctypes.create_string_buffer(
                              _OID_HOSTBASED_SERVICE,
                              len(_OID_HOSTBASED_SERVICE)), ctypes.c_void_p))
        minor = OM_uint32(0)
        major = self.lib.gss_import_name(
            ctypes.byref(minor), ctypes.byref(inbuf), ctypes.byref(oid),
            ctypes.byref(self.target))
        if major & GSS_ERROR_MASK:
            _fail(self.lib, "SPN import", major, minor.value)

    def step(self, token_in):
        """One init_sec_context leg. Returns (token_out_bytes_or_None,
        complete_bool)."""
        oid = _GssOidDesc(len(_OID_KRB5),
                          ctypes.cast(ctypes.create_string_buffer(
                              _OID_KRB5, len(_OID_KRB5)), ctypes.c_void_p))
        inbuf = None
        inbuf_holder = None
        if token_in:
            inbuf_holder = ctypes.create_string_buffer(token_in, len(token_in))
            inbuf = _GssBuffer(len(token_in),
                               ctypes.cast(inbuf_holder, ctypes.c_void_p))
        outbuf = _GssBuffer(0, None)
        minor = OM_uint32(0)
        flags = OM_uint32(0)
        major = self.lib.gss_init_sec_context(
            ctypes.byref(minor), None, ctypes.byref(self.ctx), self.target,
            ctypes.byref(oid), OM_uint32(GSS_C_MUTUAL_FLAG), OM_uint32(0),
            None, ctypes.byref(inbuf) if inbuf is not None else None,
            None, ctypes.byref(outbuf), ctypes.byref(flags), None)
        if major & GSS_ERROR_MASK:
            if outbuf.value:
                ig = OM_uint32(0)
                self.lib.gss_release_buffer(ctypes.byref(ig), ctypes.byref(outbuf))
            _fail(self.lib, "context initialisation", major, minor.value)
        out = None
        if outbuf.length:
            out = ctypes.string_at(outbuf.value, outbuf.length)
        if outbuf.value:
            ig = OM_uint32(0)
            self.lib.gss_release_buffer(ctypes.byref(ig), ctypes.byref(outbuf))
        # Kept for the mutual-authentication check (#42).
        self.ret_flags = flags.value
        return out, not (major & GSS_S_CONTINUE_NEEDED)

    def close(self):
        ig = OM_uint32(0)
        if self.ctx:
            self.lib.gss_delete_sec_context(ctypes.byref(ig), ctypes.byref(self.ctx), None)
        if self.target:
            self.lib.gss_release_name(ctypes.byref(ig), ctypes.byref(self.target))


# ---- ASN.1 / GSS-token surgery for the legacy sendauth path ----------------
# gss_init_sec_context() can only emit a GSS-API InitialContextToken:
#     0x60 <BER len> 06 <oid len> <mech OID> <2-byte token id> <AP-REQ>
# krb5_sendauth() wants the *bare* AP-REQ with no envelope at all. Parse
# the BER lengths properly (definite short AND long form) rather than
# skipping a fixed offset — a hardcoded "byte 18 onward" happens to be
# right for the 9-byte krb5 OID with a 2-byte long-form length, and is
# silently wrong the moment either changes. The AP-REQ tag check at the
# end is the tripwire that proves the parse landed where we think it did.

def _asn1_len(buf, pos):
    """Read one BER definite length starting at pos. Returns (length, new_pos)."""
    first = buf[pos]
    pos += 1
    if not (first & 0x80):
        return first, pos
    count = first & 0x7F
    if count == 0 or count > 4 or pos + count > len(buf):
        raise KerberosError("Kerberos: bad GSS token length")
    length = 0
    for _ in range(count):
        length = (length << 8) | buf[pos]
        pos += 1
    return length, pos


def _strip_gss(token):
    """Return the bare AP-REQ bytes inside a GSS InitialContextToken."""
    if len(token) < 2 or token[0] != 0x60:
        raise KerberosError(
            "Kerberos: GSS token starts with 0x%02x, expected 0x60 "
            "(InitialContextToken)" % (token[0] if token else 0))
    pos = 1
    _, pos = _asn1_len(token, pos)
    if pos >= len(token) or token[pos] != 0x06:
        raise KerberosError("Kerberos: GSS token has no mech OID")
    pos += 1
    oidlen, pos = _asn1_len(token, pos)
    if pos + oidlen + 2 > len(token):
        raise KerberosError("Kerberos: truncated GSS token")
    pos += oidlen + 2   # mech OID, then the 2-byte token id
    if token[pos] != 0x6e:
        raise KerberosError(
            "Kerberos: stripped token starts with 0x%02x, not the AP-REQ "
            "tag 0x6e — the GSS wrapper parse is wrong" % token[pos])
    return token[pos:]


def _wrap_gss(ap_rep):
    """Re-wrap the server's bare AP-REP as a GSS token so init_sec_context()
    (which only understands its own format) can complete mutual auth."""
    tokid = bytes([0x02, 0x00])   # AP-REP, RFC 1964
    inner = bytes([0x06, len(_OID_KRB5)]) + _OID_KRB5 + tokid + ap_rep
    n = len(inner)
    if n < 0x80:
        lenb = bytes([n])
    elif n <= 0xFF:
        lenb = bytes([0x81, n])
    else:
        lenb = bytes([0x82, (n >> 8) & 0xFF, n & 0xFF])
    return bytes([0x60]) + lenb + inner


# ---- wire helpers -----------------------------------------------------------
# ★ THE TWO LENGTH CONVENTIONS. In the sendauth exchange each int32 length
# counts ONLY the bytes that follow it. Every other smartwire message on this
# socket (core.i_pack-framed writes) uses a length that INCLUDES its own
# four bytes. Reusing the ordinary framed-write helper here would corrupt
# all three sendauth lengths and hang the server waiting for bytes that
# never come — hence these two small dedicated helpers.

def _write_lp(write, payload):
    write(len(payload).to_bytes(4, "big"))
    write(payload)


def _read_lp(read):
    n = int.from_bytes(read(4), "big", signed=True)
    if n < 0 or n > (1 << 20):
        raise KerberosError(
            "Kerberos: implausible field length %d from server" % n)
    return read(n) if n else b""


def sendauth_exchange(write, read, flush, host):
    """AUTH_REQ_KRB5 (code 2) — the legacy krb5_sendauth exchange smartwire
    actually takes (it announces ODBC by default, or PYTHON by request; the
    live matrix puts both on this path, same as the C driver's ODBC
    announcement).
    Raises KerberosError/KerberosUnavailable on any failure; never leaves
    a half-written token on the wire on the FIRST write (everything
    Kerberos-side that can fail happens before any byte goes out)."""
    ctx = _Context(host)
    try:
        token, _complete = ctx.step(None)
        ap_req = _strip_gss(token)

        # Two separate length-prefixed fields, not one blob, and both
        # carry their trailing NUL inside the counted length (19 and 8) —
        # exactly what MIT's krb5_sendauth() puts on the wire.
        _write_lp(write, b"KRB5_SENDAUTH_V1.0\x00")
        _write_lp(write, b"netezza\x00")
        flush()

        # ★ ONE ACK BYTE, easy to miss. The server answers the two
        # strings with a single byte (0 = accepted) before it will look
        # at the AP-REQ. Skipping it leaves every later read one byte out
        # of phase — a nonsense AP-REP length, then a permanent hang.
        ack = read(1)[0]
        if ack != 0:
            raise KerberosError(
                "Kerberos: server rejected the sendauth handshake (ack "
                "byte 0x%02x) — the appliance may not have Kerberos "
                "enabled for this database/user" % ack)

        _write_lp(write, ap_req)
        flush()

        status = int.from_bytes(read(4), "big", signed=True)
        if status != 0:
            raise KerberosError(
                "Kerberos: appliance rejected the AP-REQ (status %d) — the "
                "ticket is for the wrong service principal, or the "
                "appliance's keytab does not match the KDC" % status)

        ap_rep = _read_lp(read)
        if not ap_rep or ap_rep[0] != 0x6f:
            raise KerberosError(
                "Kerberos: expected a bare AP-REP (tag 0x6f), got %d bytes "
                "starting 0x%02x" % (len(ap_rep), ap_rep[0] if ap_rep else 0))

        # Complete mutual auth against the AP-REP. A failure is FATAL (#42):
        # a rogue acceptor never validates the AP-REQ and can send any blob
        # tagged 0x6f, so only a verified AP-REP authenticates the server.
        _token, complete = ctx.step(_wrap_gss(ap_rep))
        _require_mutual(complete, ctx.ret_flags, "the sendauth AP-REP")
        return True
    finally:
        ctx.close()


AUTH_REQ_GSS_CONTINUE = 8


def gss_exchange(write, read, flush, host, read_i32, send_framed):
    """AUTH_REQ_GSS (code 7) — PostgreSQL-style GSS-API token exchange.
    Not the path smartwire takes today, but implemented so a differently
    configured appliance that offers it still authenticates instead of
    failing on "unsupported auth code 7". Tokens travel in NORMAL message
    framing (send_framed handles the length-includes-itself convention);
    server reply tokens come back as [int32 len][token], length
    EXCLUDING itself, after an 'R' + AUTH_REQ_GSS_CONTINUE header."""
    ctx = _Context(host)
    try:
        token, _complete = ctx.step(None)
        send_framed(token)
        flush()
        while True:
            tag = read(1)
            if tag != b"R":
                raise KerberosError(
                    "GSS auth: expected 'R' continuation, got %r" % tag)
            code = read_i32()
            if code == 0:
                # AUTH_OK counts only after a complete, mutually
                # authenticated context (#42).
                _require_mutual(_complete, getattr(ctx, "ret_flags", 0),
                                "the GSS exchange")
                return True
            if code != AUTH_REQ_GSS_CONTINUE:
                raise KerberosError(
                    "GSS auth: unexpected auth code %d (expected 8 or 0)" % code)
            token_in = _read_lp(read)
            token_out, _complete = ctx.step(token_in)
            if token_out:
                send_framed(token_out)
                flush()
    finally:
        ctx.close()

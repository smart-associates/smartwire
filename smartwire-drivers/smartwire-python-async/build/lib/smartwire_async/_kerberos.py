# smartwire_async — Kerberos authentication support.
#
# The appliance offers one of two Kerberos exchanges, chosen by the
# CLIENT_TYPE the driver announced during the handshake — NOT by anything
# the client asks for. smartwire_async announces CLIENT_TYPE_ODBC (2), the
# same as Smart Associates' C reference driver, which a live sweep
# against NPS 7.2 puts on the AUTH_REQ_KRB5 (code 2) path (only client
# types 3 and 11 are offered the GSS path, code 7).
#
# This module holds only the GSSAPI plumbing (context setup, one
# init_sec_context leg, ASN.1 token surgery) — it does no socket I/O
# itself, so it stays usable from both connect()'s async code and any
# future sync helper. The actual wire exchange (which bytes go out in
# which order, the framing conventions, the one-ack-byte gotcha) lives in
# Connection._kerberos_sendauth / _kerberos_gss in __init__.py, next to
# the rest of the handshake it is part of — see that section's comments
# for the byte-level narrative, ported from and cross-checked against
# smartwire-drivers/smartwire-c/src/smartwire.c's krb_auth_sendauth.
#
# GSSAPI is a RUNTIME capability only: called through ctypes against the
# system libgssapi_krb5.so.2 (Heimdal libgssapi.so.3 fallback), never the
# 'gssapi' PyPI package (which needs krb5-devel and a compiler to
# install — an unacceptable new hard dependency for a driver whose whole
# point is "pure standard library, installs anywhere"). Importing
# smartwire_async, or this module, on a host with no Kerberos runtime at all
# still works; only an actual kerberos=True connect attempt fails, with
# an actionable message.

import ctypes
import sys

OM_uint32 = ctypes.c_uint32


class _GssBuffer(ctypes.Structure):
    _fields_ = [("length", ctypes.c_size_t), ("value", ctypes.c_void_p)]


class _GssOidDesc(ctypes.Structure):
    _fields_ = [("length", OM_uint32), ("elements", ctypes.c_void_p)]


GSS_C_MUTUAL_FLAG = 2
GSS_S_CONTINUE_NEEDED = 1
GSS_ERROR_MASK = 0xFFFF0000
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


_lib = None   # resolved once per process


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
    """The single most common failure is "no ticket / expired ticket", and
    the raw GSSAPI text for it tells an operator nothing actionable — call
    out kinit explicitly. Everything else is reported verbatim (both
    status chains), never swallowed."""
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


class Context:
    """One GSS security context, from SPN import to release. The service
    component is the literal "netezza" — the same constant sent in
    plaintext as the sendauth service name, and the sole entry in the
    appliance's keytab."""

    def __init__(self, host: str):
        self.lib = _load()
        self.ctx = ctypes.c_void_p(0)
        self.target = ctypes.c_void_p(0)
        spn = ("netezza@%s" % host).encode("utf-8")
        namebuf = ctypes.create_string_buffer(spn, len(spn))
        inbuf = _GssBuffer(len(spn), ctypes.cast(namebuf, ctypes.c_void_p))
        oidbuf = ctypes.create_string_buffer(
            _OID_HOSTBASED_SERVICE, len(_OID_HOSTBASED_SERVICE))
        oid = _GssOidDesc(len(_OID_HOSTBASED_SERVICE),
                          ctypes.cast(oidbuf, ctypes.c_void_p))
        minor = OM_uint32(0)
        major = self.lib.gss_import_name(
            ctypes.byref(minor), ctypes.byref(inbuf), ctypes.byref(oid),
            ctypes.byref(self.target))
        if major & GSS_ERROR_MASK:
            _fail(self.lib, "SPN import", major, minor.value)

    def step(self, token_in: bytes):
        """One init_sec_context leg. Returns (token_out_or_None, complete_bool)."""
        oidbuf = ctypes.create_string_buffer(_OID_KRB5, len(_OID_KRB5))
        oid = _GssOidDesc(len(_OID_KRB5), ctypes.cast(oidbuf, ctypes.c_void_p))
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


def require_mutual(complete, ret_flags, what: str) -> None:
    """The server is authenticated only when the context is complete and
    GSS_C_MUTUAL_FLAG is in the returned flags (#42)."""
    if not complete or not (ret_flags & GSS_C_MUTUAL_FLAG):
        raise KerberosError(
            f"Kerberos: {what} did not complete mutual authentication "
            f"(context complete={bool(complete)}, flags=0x{ret_flags:x}); "
            "the server is not authenticated")


# ---- ASN.1 / GSS-token surgery for the legacy sendauth path ----------------
# See smartwire.c's matching section for the full narrative: gss_init_sec_
# context() can only emit a GSS-API InitialContextToken
# (0x60 <BER len> 06 <oid len> <mech OID> <2-byte token id> <AP-REQ>), but
# krb5_sendauth() wants the *bare* AP-REQ with no envelope. Parse the BER
# lengths properly (definite short AND long form) instead of skipping a
# fixed offset — the AP-REQ tag check at the end is the tripwire that
# proves the parse landed where it should.

def _asn1_len(buf: bytes, pos: int):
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


def strip_gss(token: bytes) -> bytes:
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
    pos += oidlen + 2
    if token[pos] != 0x6e:
        raise KerberosError(
            "Kerberos: stripped token starts with 0x%02x, not the AP-REQ "
            "tag 0x6e — the GSS wrapper parse is wrong" % token[pos])
    return token[pos:]


def wrap_gss(ap_rep: bytes) -> bytes:
    """Re-wrap the server's bare AP-REP as a GSS token so init_sec_context()
    can complete mutual auth with it."""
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

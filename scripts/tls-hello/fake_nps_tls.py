#!/usr/bin/env python3
"""Fake NPS endpoint that records the TLS ClientHello of a driver (Issue #134).

The script answers the NPS connection handshake the way an appliance does
when it offers TLS. Then it reads the TLS ClientHello of the driver, writes
one JSON line per connection, and closes the socket. The driver then fails
with a TLS error. That failure is expected: the ClientHello is complete
before the server must answer.

The NPS handshake, as the drivers send it (see smartwire-python
driver-src/smartwire/handshake.py):

1. The client sends ``int32 length, int16 CLIENT_BEGIN (1), int16 version``.
   The server answers ``N``.
2. The client sends ``int32 length, int16 DB (2), name NUL``.
   The server answers ``N``.
3. The client sends ``int32 length, int16 SSL_NEGOTIATE (11), int32 level``.
   The server answers ``S`` (TLS is available).
4. The client sends ``int32 length, int16 SSL_CONNECT (12), int32 level``
   and then starts TLS on the same socket.

Every other opcode gets ``N``.

Usage::

    python3 fake_nps_tls.py --port 15480 --out hello.jsonl [--once]

The script prints ``LISTENING <port>`` when it accepts connections.
"""
import argparse
import json
import os
import socket
import struct
import sys
import threading

# Limits, so a bad or hostile client cannot exhaust memory, threads or disk.
MAX_FRAME = 64 * 1024            # one NPS handshake frame
MAX_HELLO = 64 * 1024            # one ClientHello, over all its records
DEFAULT_MAX_THREADS = 16         # connections handled at the same time
DEFAULT_MAX_OUT_BYTES = 10 * 1024 * 1024   # size cap of the --out file

CLIENT_BEGIN = 1
DB = 2
SSL_NEGOTIATE = 11
SSL_CONNECT = 12

OPCODE_NAMES = {
    1: "CLIENT_BEGIN", 2: "DB", 3: "USER", 4: "OPTIONS", 5: "TTY",
    6: "REMOTE_PID", 7: "PRIOR_PID", 8: "CLIENT_TYPE", 9: "PROTOCOL",
    10: "HOSTCASE", 11: "SSL_NEGOTIATE", 12: "SSL_CONNECT", 13: "APPNAME",
    14: "CLIENT_OS", 15: "CLIENT_HOST_NAME", 16: "CLIENT_OS_USER",
    17: "64BIT_VARLENA_ENABLED", 1000: "CLIENT_DONE",
}

VERSION_NAMES = {
    0x0300: "SSLv3", 0x0301: "TLSv1.0", 0x0302: "TLSv1.1",
    0x0303: "TLSv1.2", 0x0304: "TLSv1.3",
}

# IANA TLS Supported Groups registry, the values that clients send today.
GROUP_NAMES = {
    0x0017: "secp256r1", 0x0018: "secp384r1", 0x0019: "secp521r1",
    0x001d: "x25519", 0x001e: "x448",
    0x001a: "brainpoolP256r1", 0x001b: "brainpoolP384r1",
    0x001c: "brainpoolP512r1",
    0x001f: "brainpoolP256r1tls13", 0x0020: "brainpoolP384r1tls13",
    0x0021: "brainpoolP512r1tls13",
    0x0100: "ffdhe2048", 0x0101: "ffdhe3072", 0x0102: "ffdhe4096",
    0x0103: "ffdhe6144", 0x0104: "ffdhe8192",
    0x0200: "MLKEM512", 0x0201: "MLKEM768", 0x0202: "MLKEM1024",
    0x11eb: "SecP256r1MLKEM768", 0x11ec: "X25519MLKEM768",
    0x11ed: "SecP384r1MLKEM1024",
    0x6399: "X25519Kyber768Draft00",
}
X25519MLKEM768 = 0x11ec

# Key exchange types that give forward secrecy. "any" is TLS 1.3: every
# TLS 1.3 suite uses an ephemeral (EC)DHE or hybrid key exchange.
FORWARD_SECRET_KX = {"any", "DH", "ECDH", "DHEPSK", "ECDHEPSK"}

# id, OpenSSL name, key exchange. Generated with
# openssl ciphers -V 'ALL:COMPLEMENTOFALL:@SECLEVEL=0' (OpenSSL 3.5).
_CIPHER_TABLE = """
0001 NULL-MD5 RSA
0002 NULL-SHA RSA
002c PSK-NULL-SHA PSK
002d DHE-PSK-NULL-SHA DHEPSK
002e RSA-PSK-NULL-SHA RSAPSK
002f AES128-SHA RSA
0032 DHE-DSS-AES128-SHA DH
0033 DHE-RSA-AES128-SHA DH
0034 ADH-AES128-SHA DH
0035 AES256-SHA RSA
0038 DHE-DSS-AES256-SHA DH
0039 DHE-RSA-AES256-SHA DH
003a ADH-AES256-SHA DH
003b NULL-SHA256 RSA
003c AES128-SHA256 RSA
003d AES256-SHA256 RSA
0040 DHE-DSS-AES128-SHA256 DH
0041 CAMELLIA128-SHA RSA
0044 DHE-DSS-CAMELLIA128-SHA DH
0045 DHE-RSA-CAMELLIA128-SHA DH
0046 ADH-CAMELLIA128-SHA DH
0067 DHE-RSA-AES128-SHA256 DH
006a DHE-DSS-AES256-SHA256 DH
006b DHE-RSA-AES256-SHA256 DH
006c ADH-AES128-SHA256 DH
006d ADH-AES256-SHA256 DH
0084 CAMELLIA256-SHA RSA
0087 DHE-DSS-CAMELLIA256-SHA DH
0088 DHE-RSA-CAMELLIA256-SHA DH
0089 ADH-CAMELLIA256-SHA DH
008c PSK-AES128-CBC-SHA PSK
008d PSK-AES256-CBC-SHA PSK
0090 DHE-PSK-AES128-CBC-SHA DHEPSK
0091 DHE-PSK-AES256-CBC-SHA DHEPSK
0094 RSA-PSK-AES128-CBC-SHA RSAPSK
0095 RSA-PSK-AES256-CBC-SHA RSAPSK
009c AES128-GCM-SHA256 RSA
009d AES256-GCM-SHA384 RSA
009e DHE-RSA-AES128-GCM-SHA256 DH
009f DHE-RSA-AES256-GCM-SHA384 DH
00a2 DHE-DSS-AES128-GCM-SHA256 DH
00a3 DHE-DSS-AES256-GCM-SHA384 DH
00a6 ADH-AES128-GCM-SHA256 DH
00a7 ADH-AES256-GCM-SHA384 DH
00a8 PSK-AES128-GCM-SHA256 PSK
00a9 PSK-AES256-GCM-SHA384 PSK
00aa DHE-PSK-AES128-GCM-SHA256 DHEPSK
00ab DHE-PSK-AES256-GCM-SHA384 DHEPSK
00ac RSA-PSK-AES128-GCM-SHA256 RSAPSK
00ad RSA-PSK-AES256-GCM-SHA384 RSAPSK
00ae PSK-AES128-CBC-SHA256 PSK
00af PSK-AES256-CBC-SHA384 PSK
00b0 PSK-NULL-SHA256 PSK
00b1 PSK-NULL-SHA384 PSK
00b2 DHE-PSK-AES128-CBC-SHA256 DHEPSK
00b3 DHE-PSK-AES256-CBC-SHA384 DHEPSK
00b4 DHE-PSK-NULL-SHA256 DHEPSK
00b5 DHE-PSK-NULL-SHA384 DHEPSK
00b6 RSA-PSK-AES128-CBC-SHA256 RSAPSK
00b7 RSA-PSK-AES256-CBC-SHA384 RSAPSK
00b8 RSA-PSK-NULL-SHA256 RSAPSK
00b9 RSA-PSK-NULL-SHA384 RSAPSK
00ba CAMELLIA128-SHA256 RSA
00bd DHE-DSS-CAMELLIA128-SHA256 DH
00be DHE-RSA-CAMELLIA128-SHA256 DH
00bf ADH-CAMELLIA128-SHA256 DH
00c0 CAMELLIA256-SHA256 RSA
00c3 DHE-DSS-CAMELLIA256-SHA256 DH
00c4 DHE-RSA-CAMELLIA256-SHA256 DH
00c5 ADH-CAMELLIA256-SHA256 DH
1301 TLS_AES_128_GCM_SHA256 any
1302 TLS_AES_256_GCM_SHA384 any
1303 TLS_CHACHA20_POLY1305_SHA256 any
1304 TLS_AES_128_CCM_SHA256 any
c006 ECDHE-ECDSA-NULL-SHA ECDH
c009 ECDHE-ECDSA-AES128-SHA ECDH
c00a ECDHE-ECDSA-AES256-SHA ECDH
c010 ECDHE-RSA-NULL-SHA ECDH
c013 ECDHE-RSA-AES128-SHA ECDH
c014 ECDHE-RSA-AES256-SHA ECDH
c015 AECDH-NULL-SHA ECDH
c018 AECDH-AES128-SHA ECDH
c019 AECDH-AES256-SHA ECDH
c01d SRP-AES-128-CBC-SHA SRP
c01e SRP-RSA-AES-128-CBC-SHA SRP
c01f SRP-DSS-AES-128-CBC-SHA SRP
c020 SRP-AES-256-CBC-SHA SRP
c021 SRP-RSA-AES-256-CBC-SHA SRP
c022 SRP-DSS-AES-256-CBC-SHA SRP
c023 ECDHE-ECDSA-AES128-SHA256 ECDH
c024 ECDHE-ECDSA-AES256-SHA384 ECDH
c027 ECDHE-RSA-AES128-SHA256 ECDH
c028 ECDHE-RSA-AES256-SHA384 ECDH
c02b ECDHE-ECDSA-AES128-GCM-SHA256 ECDH
c02c ECDHE-ECDSA-AES256-GCM-SHA384 ECDH
c02f ECDHE-RSA-AES128-GCM-SHA256 ECDH
c030 ECDHE-RSA-AES256-GCM-SHA384 ECDH
c035 ECDHE-PSK-AES128-CBC-SHA ECDHEPSK
c036 ECDHE-PSK-AES256-CBC-SHA ECDHEPSK
c037 ECDHE-PSK-AES128-CBC-SHA256 ECDHEPSK
c038 ECDHE-PSK-AES256-CBC-SHA384 ECDHEPSK
c039 ECDHE-PSK-NULL-SHA ECDHEPSK
c03a ECDHE-PSK-NULL-SHA256 ECDHEPSK
c03b ECDHE-PSK-NULL-SHA384 ECDHEPSK
c050 ARIA128-GCM-SHA256 RSA
c051 ARIA256-GCM-SHA384 RSA
c052 DHE-RSA-ARIA128-GCM-SHA256 DH
c053 DHE-RSA-ARIA256-GCM-SHA384 DH
c056 DHE-DSS-ARIA128-GCM-SHA256 DH
c057 DHE-DSS-ARIA256-GCM-SHA384 DH
c05c ECDHE-ECDSA-ARIA128-GCM-SHA256 ECDH
c05d ECDHE-ECDSA-ARIA256-GCM-SHA384 ECDH
c060 ECDHE-ARIA128-GCM-SHA256 ECDH
c061 ECDHE-ARIA256-GCM-SHA384 ECDH
c06a PSK-ARIA128-GCM-SHA256 PSK
c06b PSK-ARIA256-GCM-SHA384 PSK
c06c DHE-PSK-ARIA128-GCM-SHA256 DHEPSK
c06d DHE-PSK-ARIA256-GCM-SHA384 DHEPSK
c06e RSA-PSK-ARIA128-GCM-SHA256 RSAPSK
c06f RSA-PSK-ARIA256-GCM-SHA384 RSAPSK
c072 ECDHE-ECDSA-CAMELLIA128-SHA256 ECDH
c073 ECDHE-ECDSA-CAMELLIA256-SHA384 ECDH
c076 ECDHE-RSA-CAMELLIA128-SHA256 ECDH
c077 ECDHE-RSA-CAMELLIA256-SHA384 ECDH
c094 PSK-CAMELLIA128-SHA256 PSK
c095 PSK-CAMELLIA256-SHA384 PSK
c096 DHE-PSK-CAMELLIA128-SHA256 DHEPSK
c097 DHE-PSK-CAMELLIA256-SHA384 DHEPSK
c098 RSA-PSK-CAMELLIA128-SHA256 RSAPSK
c099 RSA-PSK-CAMELLIA256-SHA384 RSAPSK
c09a ECDHE-PSK-CAMELLIA128-SHA256 ECDHEPSK
c09b ECDHE-PSK-CAMELLIA256-SHA384 ECDHEPSK
c09c AES128-CCM RSA
c09d AES256-CCM RSA
c09e DHE-RSA-AES128-CCM DH
c09f DHE-RSA-AES256-CCM DH
c0a0 AES128-CCM8 RSA
c0a1 AES256-CCM8 RSA
c0a2 DHE-RSA-AES128-CCM8 DH
c0a3 DHE-RSA-AES256-CCM8 DH
c0a4 PSK-AES128-CCM PSK
c0a5 PSK-AES256-CCM PSK
c0a6 DHE-PSK-AES128-CCM DHEPSK
c0a7 DHE-PSK-AES256-CCM DHEPSK
c0a8 PSK-AES128-CCM8 PSK
c0a9 PSK-AES256-CCM8 PSK
c0aa DHE-PSK-AES128-CCM8 DHEPSK
c0ab DHE-PSK-AES256-CCM8 DHEPSK
c0ac ECDHE-ECDSA-AES128-CCM ECDH
c0ad ECDHE-ECDSA-AES256-CCM ECDH
c0ae ECDHE-ECDSA-AES128-CCM8 ECDH
c0af ECDHE-ECDSA-AES256-CCM8 ECDH
cca8 ECDHE-RSA-CHACHA20-POLY1305 ECDH
cca9 ECDHE-ECDSA-CHACHA20-POLY1305 ECDH
ccaa DHE-RSA-CHACHA20-POLY1305 DH
ccab PSK-CHACHA20-POLY1305 PSK
ccac ECDHE-PSK-CHACHA20-POLY1305 ECDHEPSK
ccad DHE-PSK-CHACHA20-POLY1305 DHEPSK
ccae RSA-PSK-CHACHA20-POLY1305 RSAPSK
"""
CIPHER_SUITES = {}
for _line in _CIPHER_TABLE.split("\n"):
    if _line.strip():
        _id, _name, _kx = _line.split()
        CIPHER_SUITES[int(_id, 16)] = (_name, _kx)


def _u16_list(data):
    return [struct.unpack(">H", data[i:i + 2])[0]
            for i in range(0, len(data) - 1, 2)]


def parse_client_hello(handshake):
    """Parse one TLS handshake message of type ClientHello.

    ``handshake`` starts at the handshake header (type 1, 3-byte length).
    The result is a dict with the offered versions, groups, key shares and
    cipher suites. A malformed message raises ValueError.
    """
    if len(handshake) < 4 or handshake[0] != 1:
        raise ValueError("not a ClientHello (handshake type %r)"
                         % (handshake[:1],))
    body_len = int.from_bytes(handshake[1:4], "big")
    body = handshake[4:4 + body_len]
    if len(body) != body_len:
        raise ValueError("ClientHello truncated")
    pos = 0
    legacy_version = struct.unpack(">H", body[pos:pos + 2])[0]
    pos += 2 + 32                         # version, random
    sid_len = body[pos]
    pos += 1 + sid_len
    cs_len = struct.unpack(">H", body[pos:pos + 2])[0]
    pos += 2
    suites = _u16_list(body[pos:pos + cs_len])
    pos += cs_len
    comp_len = body[pos]
    pos += 1 + comp_len
    extensions = {}
    if pos + 2 <= len(body):
        ext_total = struct.unpack(">H", body[pos:pos + 2])[0]
        pos += 2
        end = pos + ext_total
        while pos + 4 <= end:
            etype, elen = struct.unpack(">HH", body[pos:pos + 4])
            extensions[etype] = body[pos + 4:pos + 4 + elen]
            pos += 4 + elen

    versions = []
    if 0x002b in extensions:              # supported_versions
        data = extensions[0x002b]
        versions = _u16_list(data[1:1 + data[0]])
    groups = []
    if 0x000a in extensions:              # supported_groups
        data = extensions[0x000a]
        groups = _u16_list(data[2:2 + struct.unpack(">H", data[:2])[0]])
    key_shares = []
    if 0x0033 in extensions:              # key_share
        data = extensions[0x0033]
        kpos = 2
        while kpos + 4 <= len(data):
            group, klen = struct.unpack(">HH", data[kpos:kpos + 4])
            key_shares.append(group)
            kpos += 4 + klen

    real_versions = [v for v in versions if v in VERSION_NAMES]
    if real_versions:
        offered = sorted(real_versions)
    else:
        # A client without supported_versions offers TLS 1.2 or lower; the
        # ClientHello shows only the maximum.
        offered = [legacy_version]

    def suite_info(sid):
        name, kx = CIPHER_SUITES.get(sid, ("0x%04x" % sid, "unknown"))
        return name, kx

    suite_names = []
    non_fs = []
    fs_tls12 = []
    for sid in suites:
        if (sid & 0x0f0f) == 0x0a0a or sid in (0x00ff, 0x5600):
            continue                       # GREASE, SCSV signalling values
        name, kx = suite_info(sid)
        suite_names.append(name)
        if kx == "any":
            continue
        if kx in FORWARD_SECRET_KX:
            fs_tls12.append(name)
        else:
            non_fs.append(name)

    return {
        "legacy_version": VERSION_NAMES.get(legacy_version,
                                            "0x%04x" % legacy_version),
        "supported_versions": [VERSION_NAMES.get(v, "0x%04x" % v)
                               for v in versions],
        "max_version": VERSION_NAMES.get(offered[-1], "0x%04x" % offered[-1]),
        "min_version_offered": (VERSION_NAMES.get(offered[0])
                                if real_versions else "not visible"),
        "tls13_offered": 0x0304 in versions,
        "below_tls12_offered": any(v < 0x0303 for v in real_versions),
        "groups": [GROUP_NAMES.get(g, "0x%04x" % g) for g in groups
                   if (g & 0x0f0f) != 0x0a0a],
        "key_shares": [GROUP_NAMES.get(g, "0x%04x" % g) for g in key_shares
                       if (g & 0x0f0f) != 0x0a0a],
        "x25519mlkem768_offered": X25519MLKEM768 in groups,
        "x25519mlkem768_key_share": X25519MLKEM768 in key_shares,
        "cipher_suites": suite_names,
        "tls12_forward_secret_suites": len(fs_tls12),
        "tls12_non_forward_secret_suites": non_fs,
        "sni": "yes" if 0x0000 in extensions else "no",
    }


def _recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("client closed after %d of %d bytes"
                                  % (len(buf), n))
        buf += chunk
    return buf


def read_client_hello(sock):
    """Read TLS records until one complete handshake message is present."""
    handshake = b""
    while True:
        header = _recv_exact(sock, 5)
        if header[0] != 0x16:
            raise ValueError("first TLS record is type 0x%02x, not handshake"
                             % header[0])
        length = struct.unpack(">H", header[3:5])[0]
        handshake += _recv_exact(sock, length)
        if len(handshake) > MAX_HELLO:
            raise ValueError("ClientHello larger than %d bytes" % MAX_HELLO)
        if len(handshake) >= 4:
            need = 4 + int.from_bytes(handshake[1:4], "big")
            if len(handshake) >= need:
                return handshake[:need]


def serve_one(conn, label):
    """Run the NPS handshake on ``conn`` and return the result dict."""
    ops = []
    level = None
    conn.settimeout(15)
    try:
        while True:
            length = struct.unpack(">i", _recv_exact(conn, 4))[0]
            if not 6 <= length <= MAX_FRAME:
                raise ValueError("NPS frame length %d out of range" % length)
            payload = _recv_exact(conn, length - 4)
            opcode = struct.unpack(">h", payload[:2])[0]
            ops.append(OPCODE_NAMES.get(opcode, str(opcode)))
            if opcode == SSL_NEGOTIATE and len(payload) >= 6:
                level = struct.unpack(">i", payload[2:6])[0]
            if opcode == SSL_NEGOTIATE:
                conn.sendall(b"S")
            elif opcode == SSL_CONNECT:
                hello = read_client_hello(conn)
                result = parse_client_hello(hello)
                break
            else:
                conn.sendall(b"N")
        result = dict({"label": label, "nps_ops": ops,
                       "security_level": level}, **result)
    except Exception as exc:  # report every failure; never a silent pass
        result = {"label": label, "nps_ops": ops, "security_level": level,
                  "error": "%s: %s" % (type(exc).__name__, exc)}
    finally:
        try:
            conn.close()
        except OSError:
            pass
    return result


def append_capped(path, line, max_bytes):
    """Append ``line`` to ``path`` unless the file would pass ``max_bytes``.

    Returns True when the line was written, False when the cap refused it.
    """
    data = (line + "\n").encode()
    try:
        size = os.path.getsize(path)
    except FileNotFoundError:
        size = 0
    if size + len(data) > max_bytes:
        return False
    with open(path, "ab") as fh:
        fh.write(data)
    return True


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=15480)
    ap.add_argument("--out", help="append one JSON line per connection")
    ap.add_argument("--label", default="", help="label for the JSON lines")
    ap.add_argument("--once", action="store_true",
                    help="stop after the first connection")
    ap.add_argument("--max-threads", type=int, default=DEFAULT_MAX_THREADS,
                    help="connections handled at the same time; more are "
                         "refused (default %(default)s)")
    ap.add_argument("--max-out-bytes", type=int,
                    default=DEFAULT_MAX_OUT_BYTES,
                    help="size cap of the --out file (default %(default)s)")
    args = ap.parse_args(argv)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((args.host, args.port))
    srv.listen(8)
    print("LISTENING %d" % srv.getsockname()[1], flush=True)
    lock = threading.Lock()
    slots = threading.BoundedSemaphore(args.max_threads)

    def handle(conn):
        try:
            result = serve_one(conn, args.label)
        finally:
            slots.release()
        line = json.dumps(result, sort_keys=True)
        with lock:
            print(line, flush=True)
            if args.out and not append_capped(args.out, line,
                                              args.max_out_bytes):
                print("WARNING: %s reached --max-out-bytes %d; result not "
                      "written" % (args.out, args.max_out_bytes),
                      file=sys.stderr, flush=True)

    while True:
        conn, _ = srv.accept()
        if not slots.acquire(blocking=False):
            print("WARNING: %d connections already open; connection refused"
                  % args.max_threads, file=sys.stderr, flush=True)
            conn.close()
            continue
        if args.once:
            handle(conn)
            return 0
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    sys.exit(main())

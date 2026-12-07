#!/usr/bin/env python3
"""Loopback fake NPS appliance that completes a real TLS handshake (#134).

It serves ONE connection. It answers the NPS pre-TLS handshake (CLIENT_BEGIN
'N', DB 'N', SSL_NEGOTIATE 'S', SSL_CONNECT), then runs a Python ssl server
that offers TLS 1.2 only, with only the OpenSSL cipher given in --cipher (for
example AES256-SHA256 for RSA key exchange, or ECDHE-RSA-AES256-GCM-SHA384).
--tls 1.0 or --tls 1.1 offers only that version instead, at OpenSSL security
level 0 (#179: a rack without enable_tls_v12). --tls plain answers the
ClientHello with plaintext 'E' bytes, as a proxy or the wrong port does.
After the handshake it counts the application bytes the client sends (until
the first 4 bytes, EOF or 5 s).

Output on stdout, one line each:
  PORT <n>                      when it listens
  RESULT <cipher> <bytes>       after the connection, or
  RESULT ERROR <text>           if the TLS handshake failed, or
  RESULT DECLINED <level>       if the client asked for level 0 or 1: like an
                                appliance that allows both, the fake answers
                                'S' only at level 2 or 3

The certificate is a throwaway self-signed RSA 2048 key made with the openssl
command line tool in a temporary directory. Nothing is written elsewhere.
"""
import argparse
import os
import socket
import ssl
import struct
import subprocess
import sys
import tempfile


def read_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("client closed")
        buf += chunk
    return buf


def read_frame(sock):
    (n,) = struct.unpack(">I", read_exact(sock, 4))
    if not 6 <= n <= 4096:
        raise ValueError(f"bad frame length {n}")
    body = read_exact(sock, n - 4)
    return struct.unpack(">H", body[:2])[0], body


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cipher", required=True)
    ap.add_argument("--tls", default="1.2", choices=["1.0", "1.1", "1.2", "plain"])
    args = ap.parse_args()
    version = {"1.0": ssl.TLSVersion.TLSv1, "1.1": ssl.TLSVersion.TLSv1_1,
               "1.2": ssl.TLSVersion.TLSv1_2, "plain": ssl.TLSVersion.TLSv1_2}[args.tls]
    seclevel = "1" if args.tls == "1.2" else "0"

    with tempfile.TemporaryDirectory() as tmp:
        cert, key = os.path.join(tmp, "c.pem"), os.path.join(tmp, "k.pem")
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key,
             "-out", cert, "-subj", "/CN=fake-nps", "-days", "1",
             "-addext", "keyUsage=critical,digitalSignature,keyEncipherment"],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = version
        ctx.maximum_version = version
        ctx.set_ciphers(f"{args.cipher}:@SECLEVEL={seclevel}")
        ctx.load_cert_chain(cert, key)

        ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        ls.bind(("127.0.0.1", 0))
        ls.listen(1)
        ls.settimeout(30)
        print(f"PORT {ls.getsockname()[1]}", flush=True)
        conn, _ = ls.accept()
        conn.settimeout(10)
        try:
            for answer in (b"N", b"N"):
                read_frame(conn)
                conn.sendall(answer)
            _, body = read_frame(conn)  # SSL_NEGOTIATE
            (level,) = struct.unpack(">I", body[2:6])
            if level < 2:
                conn.sendall(b"N")
                print(f"RESULT DECLINED {level}", flush=True)
                conn.close()
                return 0
            conn.sendall(b"S")
            read_frame(conn)  # SSL_CONNECT
            if args.tls == "plain":
                conn.sendall(b"EFATAL:  not a TLS server\0" * 4)
                print("RESULT ERROR plain answer sent", flush=True)
                conn.close()
                return 0
            tls = ctx.wrap_socket(conn, server_side=True)
        except (OSError, EOFError, ValueError, ssl.SSLError) as e:
            print(f"RESULT ERROR {type(e).__name__}: {e}", flush=True)
            return 0
        name = tls.cipher()[0]
        got = b""
        tls.settimeout(5)
        try:
            while len(got) < 4:
                chunk = tls.recv(4096)
                if not chunk:
                    break
                got += chunk
        except (OSError, ssl.SSLError):
            pass
        print(f"RESULT {name} {len(got)}", flush=True)
        try:
            tls.close()
        except OSError:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())

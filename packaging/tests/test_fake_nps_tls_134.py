"""Self-test of the fake NPS TLS endpoint (scripts/tls-hello, Issue #134).

The endpoint records what a driver offers in its TLS ClientHello. A wrong
parser would give a wrong per-driver table in the customer note, so these
tests drive the real endpoint with a real TLS client over loopback and check
the parsed result against what the client was configured to offer.
"""
import importlib.util
import os
import socket
import ssl
import struct
import threading

import pytest

_REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
_SPEC = importlib.util.spec_from_file_location(
    "fake_nps_tls", os.path.join(_REPO, "scripts", "tls-hello", "fake_nps_tls.py"))
fake = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(fake)


def _frame(payload):
    return struct.pack(">i", len(payload) + 4) + payload


def _capture(ctx, level=3):
    """Run the NPS handshake against the fake endpoint, then start TLS."""
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)
    out = {}

    def accept():
        conn, _ = srv.accept()
        out["result"] = fake.serve_one(conn, "test")

    thread = threading.Thread(target=accept)
    thread.start()
    cli = socket.create_connection(srv.getsockname(), timeout=10)
    cli.sendall(_frame(struct.pack(">hh", fake.CLIENT_BEGIN, 6)))
    assert cli.recv(1) == b"N"
    cli.sendall(_frame(struct.pack(">h", fake.DB) + b"TESTDB\0"))
    assert cli.recv(1) == b"N"
    cli.sendall(_frame(struct.pack(">hi", fake.SSL_NEGOTIATE, level)))
    assert cli.recv(1) == b"S"
    cli.sendall(_frame(struct.pack(">hi", fake.SSL_CONNECT, level)))
    with pytest.raises((ssl.SSLError, OSError)):
        ctx.wrap_socket(cli)          # the fake closes after the ClientHello
    thread.join(10)
    srv.close()
    return out["result"]


def _ctx():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def test_tls13_client_is_reported_as_offering_tls13():
    ctx = _ctx()
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    r = _capture(ctx)
    assert "error" not in r, r
    assert r["nps_ops"] == ["CLIENT_BEGIN", "DB", "SSL_NEGOTIATE", "SSL_CONNECT"]
    assert r["security_level"] == 3
    assert r["tls13_offered"] is True
    assert r["max_version"] == "TLSv1.3"
    assert r["min_version_offered"] == "TLSv1.2"
    assert r["below_tls12_offered"] is False
    assert r["key_shares"], "a TLS 1.3 ClientHello carries a key share"
    assert "TLS_AES_256_GCM_SHA384" in r["cipher_suites"]


def test_tls12_pinned_client_is_reported_as_not_offering_tls13():
    """The detector must fire: a client pinned to TLS 1.2 is caught."""
    ctx = _ctx()
    ctx.maximum_version = ssl.TLSVersion.TLSv1_2
    r = _capture(ctx, level=2)
    assert "error" not in r, r
    assert r["security_level"] == 2
    assert r["tls13_offered"] is False
    assert r["max_version"] == "TLSv1.2"
    assert r["x25519mlkem768_offered"] is False


def test_static_rsa_suites_are_reported_as_not_forward_secret():
    ctx = _ctx()
    ctx.maximum_version = ssl.TLSVersion.TLSv1_2
    ctx.set_ciphers("AES256-SHA256:ECDHE-RSA-AES256-GCM-SHA384")
    r = _capture(ctx)
    assert r["tls12_non_forward_secret_suites"] == ["AES256-SHA256"]
    assert r["tls12_forward_secret_suites"] == 1


def test_parser_rejects_a_record_that_is_not_a_client_hello():
    with pytest.raises(ValueError):
        fake.parse_client_hello(b"\x02\x00\x00\x00")


def test_out_file_cap_refuses_a_line_that_would_pass_the_cap(tmp_path):
    out = str(tmp_path / "hello.jsonl")
    assert fake.append_capped(out, "x" * 10, 30) is True     # 11 bytes
    assert fake.append_capped(out, "y" * 10, 30) is True     # 22 bytes
    assert fake.append_capped(out, "z" * 10, 30) is False    # would be 33
    with open(out) as fh:
        assert fh.read() == "x" * 10 + "\n" + "y" * 10 + "\n"


def test_oversized_nps_frame_is_an_error_not_a_huge_read():
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)
    out = {}

    def accept():
        conn, _ = srv.accept()
        out["result"] = fake.serve_one(conn, "test")

    thread = threading.Thread(target=accept)
    thread.start()
    cli = socket.create_connection(srv.getsockname(), timeout=10)
    cli.sendall(struct.pack(">i", fake.MAX_FRAME + 1))
    thread.join(10)
    cli.close()
    srv.close()
    assert "out of range" in out["result"]["error"]

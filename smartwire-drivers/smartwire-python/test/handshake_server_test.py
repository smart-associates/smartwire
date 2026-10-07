"""Offline: a local fake server that completes, or refuses, the handshake.

These tests drive the REAL smartwire.connect() over a local TCP socket. No
appliance is necessary. Run: python3 test/handshake_server_test.py
"""
import logging
import os
import signal
import socket
import struct
import sys
import threading

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

CLIENT_DONE = 1000
CLIENT_TYPE = 8


def _fake_server(after_handshake):
    """Answer 'N' to each handshake frame, accept the login, send
    `after_handshake`, then close cleanly. Return (listener, thread, seen)."""
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    seen = {"opcodes": [], "client_type": None, "tail": b"", "phase": "start"}

    def recv_exact(peer, n):
        buf = b""
        while len(buf) < n:
            chunk = peer.recv(n - len(buf))
            if not chunk:
                raise EOFError("client closed")
            buf += chunk
        return buf

    def serve():
        peer, _ = listener.accept()
        peer.settimeout(5)
        try:
            while True:
                (length,) = struct.unpack("!i", recv_exact(peer, 4))
                payload = recv_exact(peer, length - 4)
                (opcode,) = struct.unpack("!h", payload[:2])
                seen["opcodes"].append(opcode)
                if opcode == CLIENT_TYPE:
                    (seen["client_type"],) = struct.unpack("!h", payload[2:4])
                if opcode == CLIENT_DONE:      # the client expects no answer
                    break
                peer.sendall(b"N")
            peer.sendall(b"R" + struct.pack("!i", 0))     # login accepted
            peer.sendall(after_handshake)
            seen["phase"] = "handshake-answered"
            peer.shutdown(socket.SHUT_WR)                 # clean end of file
            peer.settimeout(0.5)       # the client does not close its end
            try:
                while True:
                    chunk = peer.recv(65536)
                    if not chunk:
                        break
                    seen["tail"] += chunk
            except OSError:
                pass
        except Exception as exc:
            seen["phase"] = "server error: %r" % (exc,)
        finally:
            peer.close()

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    return listener, thread, seen


def _connect(listener):
    return smartwire.connect(user="u", host="127.0.0.1",
                             port=listener.getsockname()[1], database="d",
                             password="p", timeout=10)


def test_closed_after_a_complete_handshake():
    """Issue #9 itself: the handshake completes, then the server goes away.
    The first read after the handshake must raise. Stock nzpy spins here."""
    listener, thread, seen = _fake_server(b"Z" + b"\x00" * 8)
    try:
        _connect(listener)
    except core.ConnectionClosedError as exc:
        thread.join(5)
        assert seen["phase"] == "handshake-answered", seen
        assert seen["tail"], "the driver sent nothing after the handshake"
        print("ok   closed after the handshake: %s" % exc)
    else:
        raise AssertionError("no ConnectionClosedError")
    finally:
        listener.close()


def test_real_connect_announces_odbc():
    listener, thread, seen = _fake_server(b"Z" + b"\x00" * 8)
    try:
        _connect(listener)
    except core.ConnectionClosedError:
        pass
    finally:
        thread.join(5)
        listener.close()
    assert seen["client_type"] == 2, seen
    print("ok   a real connect() sends client type 2")


def test_refused_login_reason_reaches_the_caller():
    msg = b"Password authentication failed for user 'U'\x00"
    listener, thread, seen = _fake_server(
        b"E" + b"\x00" * 4 + struct.pack("!i", len(msg)) + msg)
    try:
        _connect(listener)
    except core.ProgrammingError as exc:
        assert str(exc) == ("Error in handshake: Password authentication "
                            "failed for user 'U'"), str(exc)
        print("ok   refused login: %s" % exc)
    else:
        raise AssertionError("no ProgrammingError")
    finally:
        thread.join(5)
        listener.close()


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        # A spin is a hang. The alarm ends the process with exit code 142
        # (128 + SIGALRM): on the unchanged driver that is issue #9.
        if hasattr(signal, "alarm"):
            signal.alarm(20)
        try:
            t()
        finally:
            if hasattr(signal, "alarm"):
                signal.alarm(0)
    print("handshake_server_test: %d passed" % len(tests))

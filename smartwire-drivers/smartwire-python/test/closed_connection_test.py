"""Offline: a closed connection must raise at once, never spin (issue #9).

Runs the REAL response loops of the driver on a local socket pair. No
appliance is necessary. Run: python3 test/closed_connection_test.py
"""
import logging
import os
import socket
import sys
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
# The developer's own setting must not change what this test observes.
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core, handshake  # noqa: E402

# #889: the missing path is inside a fresh temporary directory, so no other
# process on a shared host can have created it.
import atexit as _atexit, tempfile as _tempfile  # noqa: E402
MISSING_DIR = _tempfile.mkdtemp(prefix="sw29_")
_atexit.register(os.rmdir, MISSING_DIR)
MISSING = os.path.join(MISSING_DIR, "x.dat")

READ_LIMIT = 200


class Spin(Exception):
    pass


def _file_on_closed_peer(prefix=b""):
    """The driver's own socket file, whose peer sent `prefix` and closed."""
    ours, theirs = socket.socketpair()
    if prefix:
        theirs.sendall(prefix)
    theirs.close()
    f = core._ExactFile(ours.makefile(mode="rwb"))
    reads = {"n": 0}
    exact_read = f.read

    def counted(n=-1):
        reads["n"] += 1
        if reads["n"] > READ_LIMIT:
            raise Spin("%d reads: the loop spins" % reads["n"])
        return exact_read(n)

    return counted, reads


def _connection(read):
    conn = object.__new__(core.Connection)
    conn._read = read
    # Connection.__del__ calls close(), which uses these.
    conn._usock = mock.MagicMock()
    conn._sock = mock.MagicMock()
    conn._write = conn._flush = lambda *a: None
    conn.log = logging.getLogger("closed-connection-test")
    conn.error = None
    return conn


def _expect_closed(label, fn, reads, max_reads):
    try:
        fn()
    except core.ConnectionClosedError as exc:
        assert reads["n"] <= max_reads, (label, reads["n"])
        assert isinstance(exc, core.InterfaceError), label
        print("ok   %-46s %d read(s): %s" % (label, reads["n"], exc))
        return
    except Spin as exc:
        raise AssertionError("%s: %s" % (label, exc))
    raise AssertionError("%s: no ConnectionClosedError" % label)


def test_result_loop_on_closed_socket():
    read, reads = _file_on_closed_peer()
    conn = _connection(read)
    _expect_closed("connNextResultSet, closed socket",
                   lambda: conn.connNextResultSet(mock.MagicMock()), reads, 1)


def test_result_loop_on_partial_frame():
    # 'C' + 4 bytes + only 2 of the 4 length bytes, then close.
    read, reads = _file_on_closed_peer(b"C" + b"\x00" * 4 + b"\x00\x00")
    conn = _connection(read)
    _expect_closed("connNextResultSet, partial frame",
                   lambda: conn.connNextResultSet(mock.MagicMock()), reads, 3)


def test_handle_messages_on_closed_socket():
    read, reads = _file_on_closed_peer()
    conn = _connection(read)
    _expect_closed("handle_messages, closed socket",
                   lambda: conn.handle_messages(mock.MagicMock()), reads, 1)


def test_handshake_completion_on_closed_socket():
    read, reads = _file_on_closed_peer()
    hs = object.__new__(handshake.Handshake)
    hs.log = logging.getLogger("closed-connection-test")
    _expect_closed("conn_connection_complete, closed socket",
                   lambda: hs.conn_connection_complete(read), reads, 1)


def test_complete_response_still_returns():
    # 'Z' (READY_FOR_QUERY) + 4 bytes: a normal end of a result set.
    ours, theirs = socket.socketpair()
    theirs.sendall(b"Z" + b"\x00" * 4)
    f = core._ExactFile(ours.makefile(mode="rwb"))
    conn = _connection(f.read)
    assert conn.connNextResultSet(mock.MagicMock()) is True
    theirs.close()
    print("ok   complete response returns True")


def test_zero_length_read_is_not_an_error():
    ours, theirs = socket.socketpair()
    f = core._ExactFile(ours.makefile(mode="rwb"))
    assert f.read(0) == b""
    theirs.close()
    ours.close()
    print("ok   read(0) returns b'' on an open connection")


def test_write_and_flush_pass_through():
    ours, theirs = socket.socketpair()
    f = core._ExactFile(ours.makefile(mode="rwb"))
    f.write(b"ping")
    f.flush()
    assert theirs.recv(4) == b"ping"
    f.close()
    theirs.close()
    ours.close()
    print("ok   write, flush and close reach the socket file")


def test_wrapper_without_a_raw_file_does_not_recurse():
    import copy
    ours, theirs = socket.socketpair()
    f = core._ExactFile(ours.makefile(mode="rwb"))
    try:
        copy.copy(f)          # copy reads attributes before _raw is set
    except RecursionError:
        raise AssertionError("_ExactFile.__getattr__ recurses on _raw")
    except Exception:
        pass                  # any other outcome is acceptable
    theirs.close()
    ours.close()
    print("ok   _ExactFile does not recurse when _raw is not set")


def test_connect_to_a_server_that_closes_at_once():
    """Wiring: the real Connection must put its socket file in _ExactFile.
    Without it the driver reports a plain 'Error in handshake'."""
    import threading
    import smartwire

    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    port = listener.getsockname()[1]

    def accept_and_close():
        # Read the first frame, then send a clean end of file. A close with
        # unread data sends a reset instead, which is a different error.
        peer, _ = listener.accept()
        peer.recv(65536)
        peer.shutdown(socket.SHUT_WR)
        peer.settimeout(0.5)
        try:
            while peer.recv(65536):
                pass
        except OSError:
            pass
        peer.close()

    t = threading.Thread(target=accept_and_close, daemon=True)
    t.start()
    try:
        smartwire.connect(user="u", host="127.0.0.1", port=port,
                          database="d", password="p", timeout=10)
    except core.ConnectionClosedError as exc:
        print("ok   connect() to a closing server: %s" % exc)
    else:
        raise AssertionError("connect() did not raise ConnectionClosedError")
    finally:
        t.join(5)
        listener.close()


def test_every_socket_file_is_wrapped():
    """The handshake builds a second socket file after the TLS upgrade. An
    unwrapped one brings the spin back for every TLS connection."""
    src_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                           "..", "driver-src", "smartwire")
    texts = dict((name, open(os.path.join(src_dir, name)).read())
                 for name in ("core.py", "handshake.py"))
    # #1025: the one makefile() call is the raw stream of _socket_file,
    # and _socket_file wraps the buffered file in _ExactFile.
    core_text = texts["core.py"]
    assert texts["handshake.py"].count(".makefile(") == 0
    assert core_text.count(".makefile(") == 2
    raw = core_text[core_text.index("class _WatchedRaw"):]
    assert ".makefile(" in raw[:raw.index("def _socket_file")]
    body = raw[raw.index("def _socket_file"):]
    body = body[:body.index("\n\n\n")]
    assert "_ExactFile(io.BufferedRWPair(" in body, body
    # The second makefile() is the test-double fallback, also wrapped.
    assert "return _ExactFile(sock.makefile(" in body, body
    sites = sum(t.count("_socket_file(self._usock)") for t in texts.values())
    # The connect, the TLS upgrade, and the new reader after a socket
    # timeout at a message boundary (#188).
    assert sites == 3, sites
    print("ok   all 3 socket file sites are wrapped in _ExactFile")


def test_timeout_zero_is_refused_before_any_socket():
    """timeout=0 makes the socket non-blocking, which the buffered socket
    file cannot read from (#12). The driver refuses it at once."""
    import smartwire

    for bad in (0, 0.0, -1, float("nan")):
        with mock.patch.object(core.socket, "socket",
                               side_effect=AssertionError("socket made")):
            try:
                smartwire.connect(user="u", host="127.0.0.1", port=1,
                                  database="d", password="p", timeout=bad)
            except core.ProgrammingError as exc:
                assert "timeout" in str(exc), exc
            else:
                raise AssertionError("timeout=%r was accepted" % (bad,))
    print("ok   timeout=0 or less is refused before a socket is made")


class _AfterHandshake(Exception):
    pass


def test_connection_keeps_the_socket_of_the_tls_upgrade():
    """After a TLS upgrade the handshake holds a new socket and socket file.
    The connection must keep both, or close() leaves the TLS ones open (#12)."""
    import smartwire

    tls_sock = mock.MagicMock(name="tls socket")
    tls_file = mock.MagicMock(name="tls file")

    class Upgraded:
        def __init__(self, _usock, _sock, *args, **kwargs):
            self._usock = _usock

        def startup(self, *args):
            self._usock = tls_sock
            return tls_file

    def stop(conn):
        raise _AfterHandshake(conn)

    plain = mock.MagicMock(name="plain socket")
    with mock.patch.object(core.socket, "socket", return_value=plain), \
            mock.patch.object(core.handshake, "Handshake", Upgraded), \
            mock.patch.object(core.Connection, "cursor", stop):
        try:
            smartwire.connect(user="u", host="127.0.0.1", port=5480,
                              database="d", password="p", timeout=10)
        except _AfterHandshake as stopped:
            conn = stopped.args[0]
        else:
            raise AssertionError("the handshake did not run")
    assert conn._usock is tls_sock, conn._usock
    # #1181: a failure after the login closes the session in __init__.
    # That close must close the TLS socket and file, not the plain ones.
    assert conn._sock is None, conn._sock
    tls_file.close.assert_called_once_with()
    tls_sock.close.assert_called_once_with()
    print("ok   the connection keeps and closes the TLS socket and file")



def test_failed_load_sends_the_error_frame():
    """#29, #292: a load from a client file that does not open must answer
    the server with the 12-byte ERROR frame and return, so that the caller
    reads the server's answer. ERROR alone made the server wait for ever
    (#29). A longer frame (message + object) made NPS read byte 13 as a new
    command and end the session (#292). The local reason stays local."""
    missing = MISSING
    stream = bytearray(b"\0\0\0\0" + missing.encode() + b"\0" +
                       core.i_pack(1) + core.i_pack(1) + core.i_pack(65536))

    def read(n):
        out = bytes(stream[:n])
        del stream[:n]
        return out

    written = bytearray()
    conn = core.Connection.__new__(core.Connection)
    conn._usock = None
    conn._read, conn._write = read, written.extend
    conn._flush = lambda: None
    conn._client_encoding = "utf8"
    conn._extab_load_error = None
    conn.log = logging.getLogger("closed-connection-test")
    conn.xferTable()                       # must not raise
    conn._stop_load_guard()
    assert isinstance(conn._extab_load_error, FileNotFoundError)
    head = core.i_pack(1)                  # client version
    assert written.startswith(head), written
    frame = bytes(written[len(head):])
    assert frame == bytes.fromhex("000000020002455200024f52"), frame
    print("ok   a failed load answers the 12-byte ERROR frame and returns")

if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        t()
    print("closed_connection_test: %d passed" % len(tests))

"""Offline: connect() refuses an invalid securityLevel before any I/O (#231).

Before the fix, securityLevel=-1 went to the server as it was, and both
NPS 7.2 and 11.2 ran the session in CLEARTEXT. True meant level 1
(cleartext only). 4 gave "Error in handshake" with no reason, and '2'
gave struct.error. A security option must fail closed: only the integers
0, 1, 2 and 3 are valid. A bool and a string are refused.

A listening socket stands in for the server: the test asserts that no
connection reached it. Run: python3 test/security_level_231_test.py
"""
import os
import socket
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402


def _listener():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.bind(("127.0.0.1", 0))
    srv.listen(5)
    srv.settimeout(0.3)
    return srv


def _no_connection(srv):
    try:
        conn, _ = srv.accept()
    except socket.timeout:
        return True
    conn.close()
    return False


def test_invalid_levels_refused_before_io():
    for bad in (-1, 4, 99, True, False, "2", "0", 2.0, None, b"1"):
        srv = _listener()
        try:
            try:
                smartwire.connect(user="u", password="p", host="127.0.0.1",
                                  port=srv.getsockname()[1], database="d",
                                  securityLevel=bad, timeout=2)
            except smartwire.ProgrammingError as exc:
                text = str(exc)
                assert "securityLevel" in text, text
                assert "0, 1, 2 or 3" in text, text
                assert repr(bad) in text, text
            except Exception as exc:
                raise AssertionError("securityLevel=%r: %s: %s, not a "
                                     "ProgrammingError before any I/O"
                                     % (bad, type(exc).__name__, exc))
            else:
                raise AssertionError("securityLevel=%r connected" % (bad,))
            assert _no_connection(srv), \
                "securityLevel=%r: the driver opened a socket" % (bad,)
        finally:
            srv.close()
    print("ok   -1, 4, 99, True, False, '2', '0', 2.0, None, b'1': "
          "ProgrammingError, no socket opened")


def test_valid_levels_reach_the_server():
    """Guard: 0 to 3 pass the check and the driver dials the server."""
    for good in (0, 1, 2, 3):
        srv = _listener()
        try:
            try:
                smartwire.connect(user="u", password="p", host="127.0.0.1",
                                  port=srv.getsockname()[1], database="d",
                                  securityLevel=good, timeout=1)
            except smartwire.ProgrammingError as exc:
                assert "securityLevel" not in str(exc), \
                    "valid level %d refused: %s" % (good, exc)
            except Exception:
                pass  # the fake does not answer the handshake
            assert not _no_connection(srv), \
                "securityLevel=%d: no connection reached the server" % good
        finally:
            srv.close()
    print("ok   securityLevel 0, 1, 2, 3 pass the check")


def _refused_before_io(bad):
    srv = _listener()
    try:
        try:
            smartwire.connect(user="u", password="p", host="127.0.0.1",
                              port=srv.getsockname()[1], database="d",
                              securityLevel=bad, timeout=2)
        except smartwire.ProgrammingError as exc:
            assert "securityLevel" in str(exc), exc
        else:
            raise AssertionError("securityLevel=%r connected" % (bad,))
        assert _no_connection(srv), "%r: a socket was opened" % (bad,)
    finally:
        srv.close()


def test_integer_types():
    """Review SHOULD3: a level is valid only as numbers.Integral and not
    bool. numpy.int64 is valid; numpy.bool_ (which has __index__) and an
    object with only __index__ are refused."""
    class OnlyIndex:
        def __index__(self):
            return 2

        def __repr__(self):
            return "OnlyIndex()"
    _refused_before_io(OnlyIndex())
    try:
        import numpy
    except ImportError:
        print("ok   an object with only __index__ is refused (numpy is "
              "not installed: numpy cases skipped)")
        return
    import warnings
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", DeprecationWarning)
        for bad in (numpy.True_, numpy.False_):
            _refused_before_io(bad)
    c = object.__new__(smartwire.Connection)
    try:
        smartwire.Connection.__init__(
            c, "u", "127.0.0.1", None, 1, "d", "p", None, numpy.int64(2),
            0.01, None, 1000, "ISO", 0, True, "latin9")
    except smartwire.ProgrammingError as exc:
        assert "securityLevel" not in str(exc), exc
    except Exception:
        pass  # port 1 refuses the connection: the check passed
    print("ok   numpy.int64 passes; numpy.bool_ and __index__-only objects "
          "are refused")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:  # report every test, then fail
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d securityLevel tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d securityLevel tests passed" % len(tests))

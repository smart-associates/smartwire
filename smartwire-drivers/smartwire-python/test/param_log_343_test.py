"""Offline: the DEBUG log never shows bound parameter values (issue #343).

Runs the real Connection._execute_wire up to the send, with logLevel DEBUG.
No appliance is necessary.
Run: python3 test/param_log_343_test.py
"""
import io
import logging
import os
import sys
import types

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402

SECRET = "Tok3n-s3cret-343"


class _Stop(Exception):
    pass


def run(query, vals):
    log = logging.getLogger("param-log-343-%d" % id(vals))
    log.setLevel(logging.DEBUG)
    buf = io.StringIO()
    log.addHandler(logging.StreamHandler(buf))
    sent = bytearray()
    conn = object.__new__(core.Connection)
    conn.log = log
    conn.commandNumber = 1
    conn.status = None
    conn._write = sent.extend
    conn._flush = lambda: None
    conn._stop_load_guard = lambda: False

    def stop(cursor):
        raise _Stop()
    conn.connNextResultSet = stop
    cursor = types.SimpleNamespace(notices=[])
    try:
        core.Connection._execute_wire(conn, cursor, query, vals)
    except _Stop:
        pass
    return buf.getvalue(), bytes(sent)


def test_values_not_logged():
    for vals in ((SECRET, 7), (SECRET.encode(),)):
        q = ("INSERT INTO t VALUES (?, ?)" if isinstance(vals, tuple) and len(vals) == 2
             else "INSERT INTO t VALUES (?)")
        text, sent = run(q, vals)
        needle = (SECRET.encode().hex() if isinstance(vals[0], bytes)
                  else SECRET)
        assert needle.encode() in sent, "the value was not sent: %r" % sent
        assert needle not in text, "value in the DEBUG log: %r" % text
        assert "bound values not logged" in text, text
        assert "len=%d" % len(SECRET) in text, text
    d = core._describe_params({"p": SECRET})
    assert SECRET not in d and "len=%d" % len(SECRET) in d, d
    print("ok   str and bytes values: sent, not logged; types logged")


def test_no_params_logs_sql():
    text, _ = run("SELECT 1", None)
    assert "SELECT 1" in text, text
    print("ok   SQL without parameters is still logged")


if __name__ == "__main__":
    test_values_not_logged()
    test_no_params_logs_sql()
    print("all ok")

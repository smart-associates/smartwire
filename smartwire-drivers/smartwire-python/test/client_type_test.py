"""Offline: the driver announces ODBC on the wire (issue #10).

No appliance is necessary. Run: python3 test/client_type_test.py
"""
import logging
import os
import subprocess
import sys
import types
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "driver-src")
sys.path.insert(0, SRC)
# The developer's own setting must not change what this test observes.
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core, handshake  # noqa: E402


def _frames(fn_name, hs_version):
    """Run one real handshake-info function against a peer that answers 'N'
    to every frame. Return the frames that the driver wrote."""
    hs = object.__new__(handshake.Handshake)
    hs.log = logging.getLogger("client-type-test")
    hs.guardium_clientOS = "test-os"
    hs.guardium_clientOSUser = "tester"
    hs.guardium_clientHostName = "test-host"
    hs.guardium_applName = "test-app"
    written = []
    ok = getattr(hs, fn_name)(
        lambda b: written.append(bytes(b)), lambda n: b"N", lambda: None,
        3, 0, hs_version, "tester", None)
    assert ok is True, (fn_name, ok)
    # The driver writes each frame as a length, then a payload.
    return written[1::2]


def _announced(frames):
    want = core.h_pack(handshake.HSV2_CLIENT_TYPE)
    hits = [f for f in frames if f[:2] == want]
    assert len(hits) == 1, hits
    return core.h_unpack(hits[0][2:4])[0]


def test_default_is_odbc():
    assert handshake.NPSCLIENT_TYPE_ODBC == 2
    assert handshake._announced_client_type({}) == 2
    print("ok   default announcement is ODBC (2)")


def test_switch_values():
    f = handshake._announced_client_type
    cases = [({"NZPY_CLIENT_TYPE": "python"}, 13),
             ({"NZPY_CLIENT_TYPE": " Python "}, 13),
             ({"NZPY_CLIENT_TYPE": "13"}, 13),
             ({"NZPY_CLIENT_TYPE": "odbc"}, 2),
             ({"NZPY_CLIENT_TYPE": "2"}, 2),
             ({"NZPY_CLIENT_TYPE": ""}, 2)]
    with warnings.catch_warnings():
        warnings.simplefilter("error")      # a known value must not warn
        for env, expected in cases:
            assert f(env) == expected, (env, f(env))
    print("ok   %d switch cases" % len(cases))


def test_unknown_switch_value_warns_and_announces_odbc():
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        assert handshake._announced_client_type(
            {"NZPY_CLIENT_TYPE": "pyhton"}) == 2
    assert len(caught) == 1 and "pyhton" in str(caught[0].message), caught
    print("ok   an unknown switch value warns, and the driver announces ODBC")


def test_switch_is_read_from_the_process_environment():
    for value, expected in (("python", "13"), ("", "2")):
        env = dict(os.environ, NZPY_CLIENT_TYPE=value)
        out = subprocess.run(
            [sys.executable, "-c",
             "import sys; sys.path.insert(0, %r); "
             "from smartwire import handshake as h; "
             "print(h.ANNOUNCED_CLIENT_TYPE)" % SRC],
            capture_output=True, text=True, env=env)
        assert out.returncode == 0, out.stderr
        assert out.stdout.strip() == expected, (value, out.stdout)
    print("ok   environment switch reaches ANNOUNCED_CLIENT_TYPE")


def test_the_wire_carries_the_announced_type():
    for fn in ("conn_send_handshake_version2", "conn_send_handshake_version4"):
        for version in (handshake.CP_VERSION_2, handshake.CP_VERSION_6):
            got = _announced(_frames(fn, version))
            assert got == handshake.ANNOUNCED_CLIENT_TYPE == 2, (fn, got)
    print("ok   both handshake functions send type 2 on the wire")


def test_the_wire_follows_the_switch():
    old = handshake.ANNOUNCED_CLIENT_TYPE
    handshake.ANNOUNCED_CLIENT_TYPE = handshake.NPSCLIENT_TYPE_PYTHON
    try:
        for fn in ("conn_send_handshake_version2",
                   "conn_send_handshake_version4"):
            assert _announced(_frames(fn, handshake.CP_VERSION_6)) == 13
    finally:
        handshake.ANNOUNCED_CLIENT_TYPE = old
    print("ok   the wire follows ANNOUNCED_CLIENT_TYPE")


def _cursor(major):
    probes = {"n": 0}
    c = core.Cursor.__new__(core.Cursor)

    def probe():
        probes["n"] += 1
        return major

    c._c = types.SimpleNamespace(log=logging.getLogger("client-type-test"))
    c._nps_major_version = probe
    return c, probes


SQL = ("CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE 'python' "
       "DELIMITER '|') AS SELECT 1")


def test_remotesource_is_odbc_for_an_odbc_session():
    for major in (7, 11, None):
        c, probes = _cursor(major)
        out = c._adapt_remotesource(SQL)
        assert "REMOTESOURCE 'odbc'" in out, (major, out)
        assert probes["n"] == 0, "no version probe for an ODBC session"
    print("ok   REMOTESOURCE becomes 'odbc' on every generation, no probe")


def test_unquoted_remotesource_is_rewritten_for_an_odbc_session():
    # NPS accepts the value with no quotes. Both generations refuse PYTHON
    # and JDBC from an ODBC session, so this form needs the rewrite too.
    c, _ = _cursor(11)
    cases = [("USING (REMOTESOURCE PYTHON DELIMITER '|')",
              "USING (REMOTESOURCE odbc DELIMITER '|')"),
             ("using (remotesource  jdbc)", "using (remotesource  odbc)"),
             ("USING (REMOTESOURCE 'JDBC')", "USING (REMOTESOURCE 'odbc')"),
             # Not the option: a longer word, and a string that names it.
             ("USING (REMOTESOURCE PYTHONIC)", "USING (REMOTESOURCE PYTHONIC)"),
             ("SELECT 'python' AS REMOTESOURCE_NAME",
              "SELECT 'python' AS REMOTESOURCE_NAME")]
    for sql, expected in cases:
        assert core._REMOTESOURCE_RE.search(sql) is not None or sql == expected
        assert c._adapt_remotesource(sql) == expected, (
            sql, c._adapt_remotesource(sql))
    print("ok   %d quoted and unquoted REMOTESOURCE cases" % len(cases))


def test_remotesource_keeps_the_old_rule_for_a_python_session():
    old = handshake.ANNOUNCED_CLIENT_TYPE
    handshake.ANNOUNCED_CLIENT_TYPE = handshake.NPSCLIENT_TYPE_PYTHON
    try:
        c, _ = _cursor(11)
        assert "REMOTESOURCE 'python'" in c._adapt_remotesource(
            SQL.replace("'python'", "'odbc'"))
        c, _ = _cursor(7)
        assert "REMOTESOURCE 'odbc'" in c._adapt_remotesource(SQL)
        c, _ = _cursor(None)
        assert c._adapt_remotesource(SQL) == SQL
        # The value with no quotes follows the same rule (live matrix of
        # 2026-10-07: NPS 11 refuses ODBC from a python session).
        c, _ = _cursor(11)
        assert c._adapt_remotesource(
            "USING (REMOTESOURCE ODBC)") == "USING (REMOTESOURCE python)"
        c, _ = _cursor(7)
        assert c._adapt_remotesource(
            "USING (REMOTESOURCE JDBC)") == "USING (REMOTESOURCE odbc)"
    finally:
        handshake.ANNOUNCED_CLIENT_TYPE = old
    print("ok   a python session keeps the per-generation rule")


def test_refused_handshake_carries_the_server_reason():
    msg = b"authentication failed for user 'X'\x00"
    stream = [b"E", b"\x00" * 4, core.i_pack(len(msg)), msg]
    hs = object.__new__(handshake.Handshake)
    hs.log = logging.getLogger("client-type-test")
    hs.server_error = ""
    assert hs.conn_connection_complete(lambda n: stream.pop(0)) is False
    assert hs.server_error == "authentication failed for user 'X'"
    print("ok   server_error holds the reason from the server")


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        t()
    print("client_type_test: %d passed" % len(tests))

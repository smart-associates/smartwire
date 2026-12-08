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
             ("USING (REMOTESOURCE\n  python)", "USING (REMOTESOURCE\n  odbc)"),
             ("USING (REMOTESOURCE python, DELIMITER '|')",
              "USING (REMOTESOURCE odbc, DELIMITER '|')")]
    # Text that is NOT the option must stay as it is.
    for same in ("USING (REMOTESOURCE PYTHONIC)",
                 "SELECT 'python' AS REMOTESOURCE_NAME",
                 "SELECT a.remotesource odbc, b FROM t",
                 "SELECT my_remotesource jdbc FROM t",
                 "FROM remotesource odbc.tbl",
                 "SELECT remotesourcepython FROM t",
                 "USING (REMOTESOURCE python$x)",
                 "USING (REMOTESOURCE odbc_table)",
                 "USING (REMOTESOURCE='python')"):
        cases.append((same, same))
    for sql, expected in cases:
        assert c._adapt_remotesource(sql) == expected, (
            sql, c._adapt_remotesource(sql))
    print("ok   %d quoted and unquoted REMOTESOURCE cases" % len(cases))


class _StubConnection(object):
    """Records the SQL that Cursor.execute hands to the connection."""

    def __init__(self):
        self.log = logging.getLogger("client-type-test")
        self.in_transaction = True
        self.autocommit = False
        self._announced_client_type = handshake.NPSCLIENT_TYPE_ODBC
        self._sock = object()
        self.sent = []

    def execute(self, cursor, operation, args, stream_rows=0):
        self.sent.append(operation)


def _execute(sql):
    cur = core.Cursor(_StubConnection())      # the real constructor
    cur.execute(sql)
    assert len(cur._c.sent) == 1, cur._c.sent
    return cur._c.sent[0]


def test_execute_rewrites_only_an_external_table_statement():
    # Through the real Cursor.execute, which holds the gate.
    assert _execute(
        "CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE JDBC) AS SELECT 1"
    ) == "CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE odbc) AS SELECT 1"
    assert "REMOTESOURCE 'odbc'" in _execute(
        "INSERT INTO t SELECT * FROM EXTERNAL '/tmp/x' USING "
        "(REMOTESOURCE 'python')")
    # No EXTERNAL keyword: a value, a comment or an alias is not rewritten.
    for same in ("INSERT INTO log VALUES ('use REMOTESOURCE JDBC here')",
                 "SELECT * FROM t WHERE col = 'REMOTESOURCE python'",
                 "COMMENT ON TABLE t IS 'unload with remotesource python'",
                 "SELECT remotesource python FROM t",
                 "SELECT 1 -- remotesource python"):
        assert _execute(same) == same, (same, _execute(same))
    print("ok   Cursor.execute rewrites external table statements only")


def test_autoadapt_off_sends_the_statement_unchanged():
    sql = "CREATE EXTERNAL TABLE '/tmp/x' USING (REMOTESOURCE 'python') AS SELECT 1"
    core.REMOTESOURCE_AUTOADAPT = False
    try:
        assert _execute(sql) == sql
    finally:
        core.REMOTESOURCE_AUTOADAPT = True
    print("ok   REMOTESOURCE_AUTOADAPT = False sends the SQL unchanged")


def test_rewrite_uses_the_type_that_the_connection_announced():
    # The module value changes after the connect: the open ODBC connection
    # must keep the ODBC rule.
    cur = core.Cursor.__new__(core.Cursor)
    cur._c = _StubConnection()
    cur._nps_major_version = lambda: 11
    old = handshake.ANNOUNCED_CLIENT_TYPE
    handshake.ANNOUNCED_CLIENT_TYPE = handshake.NPSCLIENT_TYPE_PYTHON
    try:
        assert cur._adapt_remotesource(
            "USING (REMOTESOURCE 'python')") == "USING (REMOTESOURCE 'odbc')"
    finally:
        handshake.ANNOUNCED_CLIENT_TYPE = old
    print("ok   the rewrite follows the type that the connection announced")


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


def test_unknown_switch_value_is_an_error_when_warnings_are_errors():
    env = dict(os.environ, NZPY_CLIENT_TYPE="pyhton")
    out = subprocess.run(
        [sys.executable, "-W", "error", "-c",
         "import sys; sys.path.insert(0, %r); import smartwire" % SRC],
        capture_output=True, text=True, env=env)
    assert out.returncode != 0 and "NZPY_CLIENT_TYPE" in out.stderr, out
    print("ok   with warnings as errors, a wrong switch value stops the import")


def _bare_handshake():
    hs = object.__new__(handshake.Handshake)
    hs.log = logging.getLogger("client-type-test")
    hs.server_error = ""
    return hs


def _byte_reader(data):
    """A reader with socket-file semantics: _read(n) returns the next n
    bytes, and fewer only at end of stream. Reading past the end raises, so
    a parser that reads more than the server sent fails the test."""
    buf = bytearray(data)

    def _read(n):
        if not buf:
            raise AssertionError("read %d bytes past the end of the stream" % n)
        out = bytes(buf[:n])
        del buf[:n]
        return out
    return _read


def test_server_reason_that_is_not_utf8_is_still_reported():
    msg = b"bad \xff byte\x00"
    hs = _bare_handshake()
    read = _byte_reader(b"E" + b"\x00" * 4 + core.i_pack(len(msg)) + msg)
    assert hs.conn_connection_complete(read) is False
    assert hs.server_error.startswith("bad ") and "byte" in hs.server_error
    print("ok   a reason that is not UTF-8 is still reported")


def test_refused_handshake_carries_the_server_reason():
    msg = b"authentication failed for user 'X'\x00"
    hs = _bare_handshake()
    read = _byte_reader(b"E" + b"\x00" * 4 + core.i_pack(len(msg)) + msg)
    assert hs.conn_connection_complete(read) is False
    assert hs.server_error == "authentication failed for user 'X'"
    print("ok   server_error holds the reason from the server")


def test_bare_string_refusal_from_nps_11_2_is_read_as_text():
    """NPS 11.2.1.14: 'E' + NUL-terminated text, no pad and no length."""
    msg = b"Password authentication failed for user 'X'\x00"
    hs = _bare_handshake()
    read = _byte_reader(b"E" + msg)
    assert hs.conn_connection_complete(read) is False
    assert hs.server_error == "Password authentication failed for user 'X'", \
        hs.server_error
    print("ok   a bare-string refusal (NPS 11.2) is read as text")


class _AnswerFile:
    """A socket file that answers each read from a fixed byte string."""

    def __init__(self, answers):
        self.answers = bytearray(answers)

    def write(self, data):
        pass

    def flush(self):
        pass

    def read(self, n):
        out = bytes(self.answers[:n])
        del self.answers[:n]
        return out


def _secure_handshake(answers):
    hs = _bare_handshake()
    hs.ssl_params = None
    hs._usock = types.SimpleNamespace()
    hs._sock = _AnswerFile(answers)
    return hs


def test_level_3_refuses_a_cleartext_answer():
    # 'N' to the negotiation arrives before any TLS: under level 3 that is a
    # downgrade, and the guard must refuse it.
    hs = _secure_handshake(b"N")
    try:
        hs.conn_secure_session(3)
    except core.InterfaceError as e:
        assert "refusing to continue in cleartext" in str(e), e
    else:
        raise AssertionError("level 3 accepted 'N' before TLS")
    assert isinstance(hs._usock, types.SimpleNamespace), "no TLS was made"
    print("ok   level 3 refuses 'N' before TLS")


def test_level_3_accepts_the_answer_after_tls():
    # 'S', then the client upgrades, then 'N' arrives inside TLS (#12; NPS
    # 7.2 and 11.2 answer this way). Before the fix this raised.
    import ssl
    tls_file = _AnswerFile(b"N")
    # #134: the driver reads the protocol and cipher after the handshake.
    tls_sock = types.SimpleNamespace(
        makefile=lambda mode: tls_file, version=lambda: "TLSv1.3",
        cipher=lambda: ("TLS_AES_256_GCM_SHA384", "TLSv1.3", 256))
    ctx = types.SimpleNamespace(check_hostname=True, verify_mode=None,
                                wrap_socket=lambda sock: tls_sock,
                                set_ciphers=lambda ciphers: None,  # #202
                                minimum_version=ssl.TLSVersion.TLSv1)
    hs = _secure_handshake(b"S")
    real = ssl.create_default_context
    ssl.create_default_context = lambda cafile=None: ctx
    try:
        assert hs.conn_secure_session(3) is True
    finally:
        ssl.create_default_context = real
    assert hs._usock is tls_sock
    assert hs._sock._raw is tls_file
    assert ctx.minimum_version == ssl.TLSVersion.TLSv1_2  # #179 floor
    print("ok   level 3 accepts 'N' after the TLS upgrade")


class _Probe:
    """A connection for Cursor._nps_major_version: each execute() raises
    the next error in the list, or returns when the list is empty."""

    def __init__(self, errors, version="Release 7.2.1.11-P2 [Build 7]"):
        self.errors = list(errors)
        self.version = version
        self.calls = 0
        self.log = logging.getLogger("client-type-test")

    def cursor(self):
        return types.SimpleNamespace(fetchone=lambda: (self.version,))

    def execute(self, cursor, sql, args, stream_rows=0):
        self.calls += 1
        if self.errors:
            raise self.errors.pop(0)


def test_a_failed_version_probe_is_not_cached():
    cur = core.Cursor.__new__(core.Cursor)
    cur._c = _Probe([core.InterfaceError("connection lost")])
    assert cur._nps_major_version() == 0
    assert cur._nps_major_version() == 7, "the second call probes again"
    assert cur._nps_major_version() == 7
    assert cur._c.calls == 2, "a good answer is cached"
    print("ok   a failed version probe is not cached; a good one is")


def _prepare(announced, major):
    conn = core.Connection.__new__(core.Connection)
    conn._announced_client_type = announced
    conn._usock = None
    sent = []
    conn.execute = lambda cursor, sql, args: sent.append(sql)
    probes = {"n": 0}

    def probe():
        probes["n"] += 1
        return major
    cur = types.SimpleNamespace(_nps_major_version=probe)
    conn.Prepare(cur, "select a from t where b = ?", (1,))
    return any(s.endswith(" ANALYZE") for s in sent), probes["n"]


def test_analyze_follows_the_announced_client_type():
    # Live, 2026-11-03: NPS 7.2.1.11 and 11.2.1.10 accept "<select> ANALYZE"
    # from an ODBC session; NPS 7.2 refuses it from a PYTHON session.
    odbc = handshake.NPSCLIENT_TYPE_ODBC
    python = handshake.NPSCLIENT_TYPE_PYTHON
    for major in (7, 11, 0):
        assert _prepare(odbc, major) == (True, 0), major
    assert _prepare(python, 7) == (False, 1)
    assert _prepare(python, 11) == (True, 1)
    assert _prepare(python, 0) == (True, 1)
    print("ok   ANALYZE: always for ODBC, by NPS version for PYTHON")


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for t in tests:
        t()
    print("client_type_test: %d passed" % len(tests))

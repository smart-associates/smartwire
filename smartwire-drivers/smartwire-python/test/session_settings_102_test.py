"""Offline: session settings and query_timeout (#102).

The contract is docs/session-settings.md; section 8 lists what this file
tests. The connect tests drive the REAL smartwire.connect() against a local
fake server. No appliance is necessary.
Run: python3 test/session_settings_102_test.py
"""
import gc
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import time
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
for _k in list(os.environ):
    if _k.startswith("SMARTWIRE_SESSION_"):
        del os.environ[_k]
import smartwire  # noqa: E402
from smartwire import core, session  # noqa: E402

SOURCE_CATALOG = os.path.join(HERE, "..", "..", "session-settings.json")
TMP = tempfile.mkdtemp(prefix="sw102-")
NO_FILES = {"SMARTWIRE_SESSION_MACHINE_FILE": "",
            "SMARTWIRE_SESSION_USER_FILE": ""}


def _expect(exc_type, fn, *texts):
    try:
        fn()
    except exc_type as exc:
        for t in texts:
            assert t in str(exc), (t, str(exc))
        return exc
    raise AssertionError("no %s raised" % exc_type.__name__)


def _file(name, text, mode=0o600):
    path = os.path.join(TMP, name)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, mode)
    return path


def _resolve(session_arg=None, env=None, host="h", port=5480, db="DB"):
    e = dict(NO_FILES)
    e.update(env or {})
    return {r[0]["name"]: (r[1], r[2], r[3])
            for r in session.resolve(host, port, db, session_arg, e)}


# ------------------------------------------------------------ catalog copy

def test_catalog_copy_equals_source():
    with open(SOURCE_CATALOG, "rb") as a, open(session.CATALOG_FILE, "rb") as b:
        assert a.read() == b.read(), \
            "driver-src/smartwire/session-settings.json differs from " \
            "smartwire-drivers/session-settings.json: copy it again"


def test_catalog_is_package_data():
    setup_py = open(os.path.join(HERE, "..", "driver-src", "setup.py")).read()
    assert '"session-settings.json"' in setup_py


# ------------------------------------------------------------ names

def test_normalise_and_aliases():
    assert session.normalise("  Time-Zone ") == "time_zone"
    assert session.normalise("client.application name") == \
        "client_application_name"
    r = _resolve({"TimeZone": "UTC", "Application-Name": "x"})
    assert r["time_zone"][1] == "'UTC'"
    assert r["client_application_name"][1] == "'x'"


def test_unknown_and_inactive():
    _expect(session.SettingError, lambda: _resolve({"no_such": 1}),
            "unknown session setting 'no_such' (from connect(session=...))")
    _expect(session.SettingError, lambda: _resolve({"datestyle": "ISO"}),
            "session setting 'datestyle' is not enabled: The drivers parse",
            "(from connect(session=...))")
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_ENABLE_HASHAGG": "on"}),
            "not enabled: Not recognized", "(from environment")


def test_given_twice_in_one_source():
    _expect(session.SettingError,
            lambda: _resolve({"time_zone": "UTC", "timezone": "UTC"}),
            "given twice")


# ------------------------------------------------------------ types

def _lit(name, value):
    return _resolve({name: value})[name][1]


def test_bool():
    for v in ("true", "ON", "1", "Yes", True, 1):
        assert _lit("serializable", v) == "TRUE", v
    for v in ("false", "Off", "0", "no", False, 0):
        assert _lit("serializable", v) == "FALSE", v
    for v in ("maybe", "", "2", "t"):
        _expect(session.SettingError, lambda: _lit("serializable", v),
                "serializable")


def test_int_limits():
    assert _lit("inlist_threshold", "2") == "2"
    assert _lit("inlist_threshold", 2147483647) == "2147483647"
    assert _lit("max_query_restarts", " 0 ") == "0"
    for v in ("1", "2147483648", "1.5", "0x10", "", "5; DROP", True):
        _expect(session.SettingError, lambda: _lit("inlist_threshold", v),
                "inlist_threshold")
    _expect(session.SettingError, lambda: _lit("max_query_restarts", -1),
            "less than the minimum 0")


def test_number():
    # s.9.3: integral below 1e15 gives the integer digits.
    assert _lit("factrel_size_threshold", "1000") == "1000"
    assert _lit("factrel_size_threshold", "1e8") == "100000000"
    assert _lit("factrel_size_threshold", "1000.5") == "1.0005e3"
    # s.9.9.5: scientific form from the shortest round-trip digits.
    assert _lit("factrel_size_threshold", "1e15") == "1e15"
    assert _lit("factrel_size_threshold", 2.5e20) == "2.5e20"
    assert _lit("factrel_size_threshold", "1.5e20") == "1.5e20"
    assert _lit("factrel_size_threshold", "999999999999999") == "999999999999999"
    assert _lit("factrel_size_threshold", "1234567.891") == "1.234567891e6"
    row = dict(_shipped("factrel_size_threshold"), min=None)
    for v, want in (("1e-7", "1e-7"), ("2.5e-10", "2.5e-10"),
                    ("-1.5e20", "-1.5e20"), ("0.1", "1e-1"), ("-3", "-3"),
                    ("1e300", "1e300")):
        assert session.to_literal(row, v, "t")[1] == want, (v, want)
    for v in ("999.9", "nan", "inf", "1e999", "1,000", "abc", ""):
        _expect(session.SettingError,
                lambda: _lit("factrel_size_threshold", v),
                "factrel_size_threshold")


def test_enum():
    assert _lit("priority", "low") == "LOW"
    assert _lit("priority", "Critical") == "CRITICAL"
    for v in ("LOWEST", "", "LOW;", 1):
        _expect(session.SettingError, lambda: _lit("priority", v),
                "is not one of LOW, NORMAL, HIGH, CRITICAL")


def test_string():
    assert _lit("client_user_id", "") == "''"
    assert _lit("client_user_id", "a b\\c") == "'a b\\c'"
    assert _lit("client_user_id", "x" * 512) == "'" + "x" * 512 + "'"
    _expect(session.SettingError, lambda: _lit("client_user_id", "x" * 513),
            "513 characters is more than the maximum 512")
    for v in ("café", "a\nb", "a\x00b", "tab\t"):
        _expect(session.SettingError, lambda: _lit("client_user_id", v),
                "printable ASCII")
    _expect(session.SettingError, lambda: _lit("client_user_id", 5),
            "a string is needed")


def test_timezone():
    assert _lit("time_zone", "Europe/Warsaw") == "'Europe/Warsaw'"
    assert _lit("time_zone", "UTC") == "'UTC'"
    for v in ("+05:30", "-01", "UTC+2", "GMT+1", "5"):
        _expect(session.SettingError, lambda: _lit("time_zone", v),
                "is an offset")
    # s.9.3: case-insensitive, the canonical spelling is sent.
    assert _lit("time_zone", "europe/WARSAW") == "'Europe/Warsaw'"
    assert _lit("time_zone", "etc/utc") == "'Etc/UTC'"
    assert _lit("time_zone", "utc") == "'UTC'"
    for v in ("Etc/GMT+5", "Etc/GMT-3", "UT+1", "uct-2", "America/X+1"):
        _expect(session.SettingError, lambda: _lit("time_zone", v),
                "is an offset")
    for v in ("Mars/Olympus", ""):
        _expect(session.SettingError, lambda: _lit("time_zone", v),
                "not a time zone name")


def test_timezone_without_zoneinfo():
    with mock.patch.object(session, "_available_timezones", lambda: None):
        _expect(session.SettingError, lambda: _lit("time_zone", "Europe/Paris"),
                "no zoneinfo module")
        assert _lit("time_zone", "UTC") == "'UTC'"


def test_query_timeout_values():
    r = _resolve({"statement_timeout": "600"})
    assert r["query_timeout"][0] == 600
    _expect(session.SettingError, lambda: _lit("query_timeout", -1), "minimum")
    _expect(session.SettingError, lambda: _lit("query_timeout", 2147484),
            "maximum")
    # apply=client: no SQL statement
    assert session.statements(session.resolve(
        "h", 1, "d", {"query_timeout": 5}, dict(NO_FILES))) == []


# ------------------------------------------------------------ quoting

def test_quoting_injection():
    bad = "x'; DROP TABLE t; --"
    stmts = session.statements(session.resolve(
        "h", 1, "d", {"client_application_name": bad}, dict(NO_FILES)))
    assert len(stmts) == 1
    sql = stmts[0][1]
    assert sql == "SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'"
    # Outside the one literal there is no DROP.
    prefix = "SET CLIENT_APPLICATION_NAME TO "
    lit = sql[len(prefix):]
    assert lit[0] == "'" and lit[-1] == "'"
    assert "'" not in lit[1:-1].replace("''", "")
    assert "DROP" not in prefix
    _expect(session.SettingError, lambda: _lit("priority", "LOW; DROP TABLE t"),
            "is not one of")
    _expect(session.SettingError,
            lambda: _lit("inlist_threshold", "5; DROP TABLE t"),
            "not a decimal integer")


# ------------------------------------------------------------ sources

def test_precedence_and_sections():
    machine = _file("machine.conf", "# machine\n[default]\n"
                    "client_application_name = machine\n"
                    "client_user_id = machine\nclient_workstation_name = machine\n"
                    "client_accounting_string = machine\n", 0o644)
    user = _file("user.conf", "; user\n[default]\nclient_user_id = user\n"
                 "client_workstation_name = user\n"
                 "client_accounting_string = user\n"
                 "priority = LOW\n\n"
                 "[NzHost.Example.COM:5480/sales]\npriority = NORMAL\n"
                 "[other:5480/sales]\nserializable = on\n")
    env = {"SMARTWIRE_SESSION_MACHINE_FILE": machine,
           "SMARTWIRE_SESSION_USER_FILE": user,
           "SMARTWIRE_SESSION_CLIENT_WORKSTATION_NAME": "env",
           "SMARTWIRE_SESSION_CLIENT_ACCOUNTING_STRING": "env"}
    with mock.patch.object(session, "MACHINE_FILE_OWNER_UID", os.geteuid()):
        r = {x[0]["name"]: x for x in session.resolve(
            "nzhost.example.com", 5480, "SALES",
            {"client-accounting-string": "conn"}, env)}
    assert r["client_application_name"][1] == "machine"
    assert r["client_user_id"][1] == "user"
    assert r["client_workstation_name"][1] == "env"
    assert r["client_accounting_string"][1] == "conn"
    assert r["client_accounting_string"][3] == "connect(session=...)"
    assert r["priority"][1] == "NORMAL", "the target section must win"
    assert r["priority"][3] == ("user file %s [NzHost.Example.COM:5480/sales]"
                                % user)
    assert "serializable" not in r
    # Another target: [default] only
    with mock.patch.object(session, "MACHINE_FILE_OWNER_UID", os.geteuid()):
        r = {x[0]["name"]: x for x in session.resolve(
            "nzhost.example.com", 5481, "SALES", None, env)}
    assert r["priority"][1] == "LOW"
    # rule_order
    assert [x[0]["rule_order"] for x in r.values()] == \
        sorted(x[0]["rule_order"] for x in r.values())


def test_section_name_with_colon_parses():
    user = _file("colon.conf", "[h:5480/DB]\nquery_timeout = 7\n")
    assert _resolve(env={"SMARTWIRE_SESSION_USER_FILE": user})[
        "query_timeout"][0] == 7


def test_missing_file_is_not_an_error():
    assert _resolve(env={"SMARTWIRE_SESSION_USER_FILE":
                         os.path.join(TMP, "absent.conf")}) == {}


def test_bad_files():
    p = _file("parse.conf", "[default]\ntime_zone = UTC\nnot a pair\n")
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
            p, "line 3")
    p = _file("nosect.conf", "time_zone = UTC\n")
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
            p, "line 1")
    p = _file("dup.conf", "[default]\npriority = LOW\npriority = HIGH\n")
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
            p, "line 3")
    p = _file("unknown.conf", "[default]\nbogus = 1\n")
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
            "unknown session setting 'bogus' (from user file " + p
            + " [default])")


def test_posix_permissions():
    if os.name != "posix":
        return
    p = _file("gw.conf", "[default]\n", 0o664)
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
            p, "group-writable or world-writable")
    p = _file("ww.conf", "[default]\n", 0o646)
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_MACHINE_FILE": p}),
            p, "group-writable or world-writable")
    p = _file("owner.conf", "[default]\n", 0o644)
    with mock.patch.object(session, "MACHINE_FILE_OWNER_UID", os.geteuid() + 1):
        _expect(session.SettingError,
                lambda: _resolve(env={"SMARTWIRE_SESSION_MACHINE_FILE": p}),
                p, "not root")
    with mock.patch.object(session.os, "geteuid", lambda: os.getuid() + 1), \
            mock.patch.object(session, "MACHINE_FILE_OWNER_UID", os.getuid() + 2):
        _expect(session.SettingError,
                lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
                p, "not the current user")


def test_windows_acl_verdict():
    v = session.windows_acl_verdict
    SYS, ADM = "S-1-5-18", "S-1-5-32-544"
    TI = "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"
    USERS, AUTH, ME = "S-1-5-32-545", "S-1-5-11", "S-1-5-21-1-2-3-1001"
    full, read = 0x1F01FF, 0x1200A9
    ok_aces = [(0, 0, SYS, full), (0, 0, ADM, full), (0, 0, TI, full),
               (0, 0, USERS, read), (1, 0, AUTH, full)]
    for owner in (SYS, ADM, TI):
        assert v("machine", owner, ok_aces) is None, owner
    assert "not SYSTEM" in v("machine", ME, ok_aces)
    assert "no DACL" in v("machine", SYS, None)
    # The ProgramData default: Users may create files (WD, AD).
    assert USERS in v("machine", SYS, ok_aces + [(0, 0, USERS, 0x2 | 0x4)])
    for bit in (0x2, 0x4, 0x10000, 0x40000, 0x80000, 0x10000000, 0x40000000):
        assert v("machine", ADM, [(0, 0, AUTH, bit)]), hex(bit)
    # Inherit-only entries do not apply to the object itself.
    assert v("machine", SYS, [(0, 0x08 | 0x02, "S-1-3-0", full)]) is None
    assert "cannot check" in v("machine", SYS, [(5, 0, None, None)])
    assert v("user", ME, [], ME) is None
    assert "not the current user" in v("user", USERS, [], ME)
    # s.9.5: an elevated editor saves as Administrators; no other writer.
    assert v("user", ADM, [], ME) is None
    assert v("user", ME, [(0, 0, ME, full), (0, 0, SYS, full)], ME) is None
    assert USERS in v("user", ME, [(0, 0, USERS, 0x2)], ME)
    assert "no DACL" in v("user", ME, None, ME)
    # nt dispatch: the machine file AND its folder are checked.
    seen = []

    def fake(target):
        seen.append(target)
        return (SYS, ok_aces) if len(seen) == 1 else (USERS, ok_aces)
    fake_msvcrt = mock.MagicMock()
    fake_msvcrt.get_osfhandle = lambda fd: 1000 + fd
    with mock.patch.object(session.os, "name", "nt"), \
            mock.patch.dict(sys.modules, {"msvcrt": fake_msvcrt}), \
            mock.patch.object(session, "_windows_security", fake):
        _expect(session.SettingError,
                lambda: session._check_owner(r"C:\PD\SW\session.conf", mock.Mock(st_mode=0o100600, st_file_attributes=0),
                                             "machine", 7),
                "its folder", "owned by " + USERS)
    # The file by its open handle; the folder by path.
    assert seen[0] == 1007 and isinstance(seen[1], str), seen


def test_links_refused():
    real = _file("real.conf", "[default]\npriority = LOW\n")
    link = os.path.join(TMP, "link.conf")
    os.symlink(real, link)
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": link}),
            link, "symbolic link")
    d = tempfile.mkdtemp(prefix="sw102d-")
    _file_in = os.path.join(d, "session.conf")
    with open(_file_in, "w") as f:
        f.write("[default]\n")
    os.chmod(_file_in, 0o600)
    dlink = os.path.join(TMP, "dirlink")
    os.symlink(d, dlink)
    p = os.path.join(dlink, "session.conf")
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
            "its folder", "symbolic link")
    # A Windows junction: lstat reports FILE_ATTRIBUTE_REPARSE_POINT.
    st = mock.Mock(st_mode=0o40755, st_file_attributes=0x400)
    assert session._is_link(st)
    assert not session._is_link(mock.Mock(st_mode=0o100600,
                                          st_file_attributes=0x20))


def test_check_and_read_use_one_descriptor():
    # The checked fd is the read fd: swap the path after the check and the
    # read must still see the checked content.
    good = _file("swap.conf", "[default]\npriority = LOW\n")
    evil = _file("evil.conf", "[default]\npriority = CRITICAL\n")
    real_check = session._check_owner

    def check_then_swap(path, st, kind, fd=None, trust=None):
        real_check(path, st, kind, fd, trust)
        os.replace(evil, good)
    with mock.patch.object(session, "_check_owner", check_then_swap):
        r = _resolve(env={"SMARTWIRE_SESSION_USER_FILE": good})
    assert r["priority"][0] == "LOW", r


# ------------------------------------------------------------ site catalog

def _site_owner():
    return mock.patch.object(session, "MACHINE_FILE_OWNER_UID", os.geteuid())


def _site(rows):
    path = os.path.join(TMP, "site-%d.json" % len(os.listdir(TMP)))
    with open(path, "w") as f:
        json.dump({"version": 1, "settings": rows}, f)
    return path


def test_site_catalog_switches_off_and_adds():
    shipped = {r["name"]: r for r in json.load(open(SOURCE_CATALOG))["settings"]}
    off = dict(shipped["serializable"], is_active=False,
               reason_excluded="site policy")
    new = dict(shipped["inlist_threshold"], name="new_site_option",
               aliases=[], rule_order=500,
               sql_template="SET NEW_SITE_OPTION TO {value}")
    env = {"SMARTWIRE_SESSION_CATALOG": _site([off, new])}
    owner = _site_owner()
    owner.start()
    assert _lit("serializable", "on") == "TRUE"
    _expect(session.SettingError,
            lambda: _resolve({"serializable": "on"}, env),
            "not enabled: site policy")
    _expect(session.SettingError, lambda: _lit("new_site_option", 7),
            "unknown session setting")
    stmts = session.statements(session.resolve(
        "h", 1, "d", {"new_site_option": 7}, dict(NO_FILES, **env)))
    assert [s[1] for s in stmts] == ["SET NEW_SITE_OPTION TO 7"]
    owner.stop()


def test_site_catalog_missing_or_malformed():
    with _site_owner():
        _site_missing_or_malformed()


def _site_missing_or_malformed():
    env = {"SMARTWIRE_SESSION_CATALOG": os.path.join(TMP, "absent.json")}
    _expect(session.SettingError, lambda: _resolve(None, env),
            "cannot read the session catalog")
    bad = _file("bad.json", "{not json")
    _expect(session.SettingError,
            lambda: _resolve(None, {"SMARTWIRE_SESSION_CATALOG": bad}),
            "cannot read the session catalog")
    bad = _file("bad2.json", '{"settings": [{"name": "x"}]}')
    _expect(session.SettingError,
            lambda: _resolve(None, {"SMARTWIRE_SESSION_CATALOG": bad}),
            "row 0 needs")


# ------------------------------------------------------------ fake server

PID, KEY = 4242, -123456789


def _frame(code, payload=b""):
    # The driver reads: code, 4 ignored bytes, int32 length, payload.
    return code + b"\0\0\0\0" + struct.pack("!i", len(payload)) + payload


class FakeServer:
    """Handshake, 'K' with PID/KEY, then answer each query. A query that
    contains a key of `errors` gets that error. A query with 'SLOWQUERY'
    waits for a CancelRequest on a second connection."""

    def __init__(self, errors=None, send_key=True):
        self.errors = errors or {}
        self.send_key = send_key
        self.queries = []
        self.cancels = []
        self.client_closed = threading.Event()
        self.terminated = threading.Event()     # #1181: 'X' came
        self.cancelled = threading.Event()
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(4)
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        first = True
        while True:
            try:
                peer, _ = self.listener.accept()
            except OSError:
                return
            if first:
                first = False
                threading.Thread(target=self._serve, args=(peer,),
                                 daemon=True).start()
            else:
                data = b""
                peer.settimeout(5)
                while len(data) < 16:
                    chunk = peer.recv(16 - len(data))
                    if not chunk:
                        break
                    data += chunk
                self.cancels.append(struct.unpack("!iiii", data))
                peer.close()
                self.cancelled.set()

    @staticmethod
    def _exact(peer, n):
        buf = b""
        while len(buf) < n:
            chunk = peer.recv(n - len(buf))
            if not chunk:
                raise EOFError
            buf += chunk
        return buf

    def _serve(self, peer):
        try:
            while True:
                (length,) = struct.unpack("!i", self._exact(peer, 4))
                payload = self._exact(peer, length - 4)
                if struct.unpack("!h", payload[:2])[0] == 1000:
                    break
                peer.sendall(b"N")
            peer.sendall(b"R" + struct.pack("!i", 0))
            if self.send_key:
                peer.sendall(_frame(b"K", struct.pack("!ii", PID, KEY)))
            peer.sendall(_frame(b"Z"))
            while True:
                code = self._exact(peer, 1)
                if code == b"X":
                    self.terminated.set()
                    break
                self._exact(peer, 4)
                sql = b""
                while not sql.endswith(b"\0"):
                    sql += self._exact(peer, 1)
                sql = sql[:-1].decode()
                self.queries.append(sql)
                if "NOTICES150" in sql:
                    for i in range(150):
                        peer.sendall(_frame(b"N", b"NOTICE:  n%d\0" % i))
                if "SLOWQUERY" in sql:
                    self.cancelled.wait(10)
                    peer.sendall(_frame(b"E", b"ERROR:  Query was cancelled.\n\0"))
                else:
                    for k, v in self.errors.items():
                        if k in sql:
                            peer.sendall(_frame(b"E", v.encode() + b"\0"))
                    if sql.lower().startswith("select"):
                        # One int4 column, no rows: fetchall() gives [].
                        peer.sendall(_frame(b"T", struct.pack(
                            "!h", 1) + b"c\0" + struct.pack(
                            "!ihic", 23, 4, -1, b"\0")))
                peer.sendall(b"Z" + b"\0" * 8)   # the driver reads 4 now, 4 at the next execute
        except (EOFError, OSError):
            pass
        finally:
            self.client_closed.set()
            peer.close()


def _connect(server, **kw):
    return smartwire.connect(user="u", host="127.0.0.1", port=server.port,
                             database="d", password="p", securityLevel=0,
                             logLevel=40, **kw)


def _env(**values):
    e = dict(NO_FILES)
    e.update(values)
    return mock.patch.dict(os.environ, e)


def test_connect_applies_in_rule_order_and_keeps_key():
    srv = FakeServer()
    with _env(SMARTWIRE_SESSION_PRIORITY="low"):
        c = _connect(srv, session={"serializable": "yes",
                                   "time_zone": "Europe/Warsaw"})
    assert c._backend_key_data == (PID, KEY)
    tail = srv.queries[-3:]
    assert tail == ["SET TIME ZONE 'Europe/Warsaw'",
                    "ALTER SESSION SET PRIORITY TO LOW",
                    "SET SERIALIZABLE TO TRUE"], tail
    c.close()


def test_no_setting_no_extra_round_trip():
    srv = FakeServer()
    with _env():
        c = _connect(srv)
    assert not any(q.upper().startswith(("ALTER SESSION", "SET TIME ZONE",
                                         "SET SERIALIZABLE"))
                   for q in srv.queries)
    base = len(srv.queries)
    c.close()
    srv2 = FakeServer()
    with _env():
        c = _connect(srv2, session={"query_timeout": 5})
    assert len(srv2.queries) == base, "query_timeout must add no statement"
    assert c.query_timeout == 5
    c.close()


def test_failed_set_fails_connect_and_closes_socket():
    srv = FakeServer(errors={"PRIORITY": "ERROR:  request exceeds maximum "
                                         "priority limit"})
    # #1181: the failed connect closes with _close_quietly(), which must
    # take its socket file out of core._OPEN_SOCKET_FILES. No collection
    # here: Connection.__del__ would release the file too.
    gc.disable()
    try:
        files = len(core._OPEN_SOCKET_FILES)
        with _env():
            exc = _expect(smartwire.ProgrammingError,
                          lambda: _connect(srv, session={"priority": "HIGH",
                                                         "serializable": "on"}),
                          "session setting 'priority' failed: request "
                          "exceeds maximum priority limit (from "
                          "connect(session=...))")
        assert len(core._OPEN_SOCKET_FILES) == files, (
            "the failed connect left its socket file in _OPEN_SOCKET_FILES")
    finally:
        gc.enable()
    assert srv.client_closed.wait(5), "the socket was not closed"
    assert not any("SERIALIZABLE" in q for q in srv.queries), \
        "a statement after the failed one ran"
    assert exc is not None


def test_bad_value_fails_before_any_socket():
    with _env():
        with mock.patch.object(core.socket, "socket") as sock:
            _expect(smartwire.ProgrammingError,
                    lambda: smartwire.connect(user="u", host="127.0.0.1",
                                              port=1, database="d",
                                              session={"priority": "x"}),
                    "priority")
    assert not sock.called


def test_query_timeout_cancels_and_connection_stays_usable():
    srv = FakeServer()
    with _env(SMARTWIRE_SESSION_QUERY_TIMEOUT="1"):
        c = _connect(srv)
    cur = c.cursor()
    t = time.time()
    exc = _expect(smartwire.QueryTimeoutError,
                  lambda: cur.execute("select SLOWQUERY"),
                  "query timeout expired", "1 s",
                  "query_timeout from environment", "Query was cancelled.")
    assert isinstance(exc, smartwire.OperationalError)
    assert 0.9 <= time.time() - t < 5
    assert srv.cancels == [(16, 80877102, PID, KEY)], srv.cancels
    cur.execute("select 1")             # usable after
    assert srv.queries[-1] == "select 1"
    c.close()


def test_cursor_timeout_overrides_and_zero_means_none():
    srv = FakeServer()
    with _env():
        c = _connect(srv, session={"query_timeout": 0})
    cur = c.cursor()
    cur.query_timeout = 1
    _expect(smartwire.QueryTimeoutError, lambda: cur.execute("select SLOWQUERY"),
            "cursor.query_timeout")
    c.close()


def test_cancel_only_while_running():
    srv = FakeServer()
    with _env():
        c = _connect(srv)
    assert c.cancel() is False, "idle: no cancel may be sent"
    time.sleep(0.2)
    assert srv.cancels == []
    cur = c.cursor()
    threading.Timer(0.5, c.cancel).start()
    exc = _expect(smartwire.ProgrammingError,
                  lambda: cur.execute("select SLOWQUERY"), "Query was cancelled")
    assert not isinstance(exc, smartwire.QueryTimeoutError)
    assert srv.cancels == [(16, 80877102, PID, KEY)]
    cur.execute("select 1")
    c.close()


def test_tls_cancel_warns_once():
    srv = FakeServer()
    with _env():
        c = _connect(srv)
    cur = c.cursor()
    with mock.patch.object(core, "_is_tls_socket", lambda s: True), \
            mock.patch.object(c.log, "warning") as warn:
        for _ in range(2):
            threading.Timer(0.3, c.cancel).start()
            _expect(smartwire.ProgrammingError,
                    lambda: cur.execute("select SLOWQUERY"), "cancelled")
            srv.cancelled.clear()
    tls = [a for a in warn.call_args_list if "plaintext" in a[0][0]]
    assert len(tls) == 1, warn.call_args_list
    assert len(srv.cancels) == 2, "the cancel must still be sent"
    c.close()
    # A plain session never warns.
    srv = FakeServer()
    with _env():
        c = _connect(srv)
    with mock.patch.object(c.log, "warning") as warn:
        threading.Timer(0.3, c.cancel).start()
        _expect(smartwire.ProgrammingError,
                lambda: c.cursor().execute("select SLOWQUERY"), "cancelled")
    assert not any("plaintext" in a[0][0] for a in warn.call_args_list)
    c.close()


def test_timer_does_not_cancel_a_later_statement():
    srv = FakeServer()
    with _env():
        c = _connect(srv, session={"query_timeout": 1})
    cur = c.cursor()
    cur.execute("select 1")     # quick: its timer must die with it
    time.sleep(1.5)
    assert srv.cancels == []
    c.close()


# ------------------------------------------------------------ section 9

def _shipped(name):
    return dict({r["name"]: r for r in
                 json.load(open(SOURCE_CATALOG))["settings"]}[name])


def _site_env(rows):
    return dict(NO_FILES, SMARTWIRE_SESSION_CATALOG=_site(rows))


def test_91_site_catalog_trust():
    path = _site([_shipped("serializable")])
    env = dict(NO_FILES, SMARTWIRE_SESSION_CATALOG=path)
    with mock.patch.object(session, "MACHINE_FILE_OWNER_UID", os.geteuid() + 1):
        _expect(session.SettingError, lambda: session.load_catalog(env),
                path, "not root")
    os.chmod(path, 0o664)
    with _site_owner():
        _expect(session.SettingError, lambda: session.load_catalog(env),
                path, "group-writable")
    os.chmod(path, 0o644)
    link = path + ".link"
    os.symlink(path, link)
    with _site_owner():
        _expect(session.SettingError, lambda: session.load_catalog(
            dict(NO_FILES, SMARTWIRE_SESSION_CATALOG=link)), "symbolic link")
        assert session.load_catalog(env)["serializable"]


def test_91_client_rows():
    ghost = dict(_shipped("query_timeout"), name="ghost", aliases=[])
    with _site_owner():
        _expect(session.SettingError,
                lambda: session.load_catalog(_site_env([ghost])),
                "session setting 'ghost': apply=client is not implemented "
                "by this driver")
        qt = dict(_shipped("query_timeout"), max=10)
        assert session.load_catalog(_site_env([qt]))["query_timeout"]["max"] == 10


def test_91_template_rules():
    base = _shipped("inlist_threshold")
    bad = ["SET A TO {value}; DROP TABLE t", "SET A TO {value} -- x",
           "SET A TO {value} /* x */", "SET A TO '{value}'",
           'SET A TO "{value}"', "SET A TO {value}{value}", "SET A TO 1",
           "DROP TABLE t {value}", "SELECT {value}", " SET A TO {value}"]
    with _site_owner():
        for tpl in bad:
            row = dict(base, name="site_x", aliases=[], sql_template=tpl)
            _expect(session.SettingError,
                    lambda: session.load_catalog(_site_env([row])),
                    "row 'site_x'")
        for tpl in ("set a to {value}", "alter session set B to {value}"):
            row = dict(base, name="site_x", aliases=[], sql_template=tpl)
            assert session.load_catalog(_site_env([row]))["site_x"]


def test_91_enum_plain_words():
    row = dict(_shipped("priority"), allowed=["LOW", "LOW; DROP TABLE t"])
    with _site_owner():
        _expect(session.SettingError,
                lambda: session.load_catalog(_site_env([row])),
                "is not a plain word")
    # The shipped rows pass the same rule.
    session._check_rows(json.load(open(SOURCE_CATALOG))["settings"], "file",
                        SOURCE_CATALOG)


def test_91_collisions():
    row = dict(_shipped("inlist_threshold"), name="site_y",
               aliases=["Time-Zone"])
    with _site_owner():
        _expect(session.SettingError,
                lambda: session.load_catalog(_site_env([row])),
                "'time_zone' is used by both")
        # Replace by the same name only: a site row named by an alias of a
        # shipped row is a collision, not a replacement.
        row = dict(_shipped("time_zone"), name="timezone", aliases=[])
        _expect(session.SettingError,
                lambda: session.load_catalog(_site_env([row])),
                "'timezone' is used by both")


def test_92_sections_are_sources():
    p = _file("sect92.conf", "[default]\ntimezone = UTC\npriority = LOW\n"
              "[h:5480/DB]\ntime_zone = Europe/Warsaw\n")
    r = _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p})
    assert r["time_zone"][0] == "Europe/Warsaw", r
    assert r["time_zone"][2].endswith("[h:5480/DB]")
    assert r["priority"][0] == "LOW"
    p = _file("twice92.conf", "[h:5480/DB]\ntimezone = UTC\ntime_zone = UTC\n")
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
            "session setting 'time_zone' is given twice in user file",
            "(as 'timezone' and 'time_zone')")


def test_93_int_overflow_and_bad_number():
    row = dict(_shipped("inlist_threshold"), max=None)
    _expect(session.SettingError,
            lambda: session.to_literal(row, "9" * 30, "t"), "64-bit")
    assert session.to_literal(row, str(2 ** 63 - 1), "t")[1] == str(2 ** 63 - 1)
    for v in ("1e400", "-1e999"):
        _expect(session.SettingError,
                lambda: _lit("factrel_size_threshold", v), "not a finite")


def test_94_missing_folder_variables():
    with mock.patch.object(session.os, "name", "nt"):
        m, u = session.default_paths({"ProgramData": r"C:\PD"})
        assert u is None and m.endswith("session.conf"), (m, u)
        m, u = session.default_paths({"APPDATA": r"C:\U\AD", "ProgramData": ""})
        assert m is None and u.endswith("session.conf")
    m, u = session.default_paths({})
    assert u is None and m == "/etc/smartwire/session.conf"
    m, u = session.default_paths({"HOME": ""})
    assert u is None
    m, u = session.default_paths({"HOME": "/home/x"})
    assert u == "/home/x/.smartwire/session.conf"
    _expect(session.SettingError, lambda: session.default_paths(
        {"SMARTWIRE_SESSION_USER_FILE": "rel/session.conf"}), "not absolute")


def test_95_posix_user_file_owned_by_root():
    p = _file("root95.conf", "[default]\n")
    with mock.patch.object(session.os, "geteuid", lambda: os.getuid() + 7), \
            mock.patch.object(session, "MACHINE_FILE_OWNER_UID", os.getuid()):
        assert _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}) == {}


def test_96_no_key_fails_before_send():
    srv = FakeServer(send_key=False)
    with _env():
        _expect(smartwire.DatabaseError,
                lambda: _connect(srv, session={"query_timeout": 5,
                                               "serializable": "on"}),
                "query_timeout is set but the server sent no cancel key, so "
                "the driver cannot enforce it")
    assert not any("SERIALIZABLE" in q for q in srv.queries), srv.queries
    srv = FakeServer(send_key=False)
    with _env():
        c = _connect(srv)
    cur = c.cursor()
    # s.9.9.4: nothing runs: cancel() returns, key or not.
    assert c.cancel() is False and cur.cancel() is False
    # While a statement runs, no key is the error.
    seen = {}

    def try_cancel():
        try:
            c.cancel()
        except smartwire.OperationalError as exc:
            seen["err"] = str(exc)
        srv.cancelled.set()
    threading.Timer(0.3, try_cancel).start()
    _expect(smartwire.ProgrammingError, lambda: cur.execute("select SLOWQUERY"),
            "cancelled")
    assert "no cancel key" in seen.get("err", ""), seen
    srv.cancelled.clear()
    cur.query_timeout = 1
    n = len(srv.queries)
    _expect(smartwire.OperationalError, lambda: cur.execute("select 1"),
            "cannot enforce it")
    assert len(srv.queries) == n, "the statement was sent"
    cur.query_timeout = 0
    cur.execute("select 1")
    c.close()


def test_188_cancel_dials_the_peer_address():
    """F2 addendum 4: the cancel dials the address of the main socket, not
    a new DNS lookup of the host name (unbounded; round-robin DNS can
    reach another server)."""
    srv = FakeServer()
    with _env():
        c = smartwire.connect(user="u", host="localhost", port=srv.port,
                              database="d", password="p", securityLevel=0,
                              logLevel=40)
    assert c._cancel_target == ("127.0.0.1", srv.port), c._cancel_target
    c.close()


def test_96_send_outside_lock_with_5s_timeout():
    srv = FakeServer()
    with _env():
        c = _connect(srv, session={"query_timeout": 1})
    seen = {}
    real = socket.create_connection

    def spy(addr, timeout=None):
        seen["locked"] = c._cancel_lock.locked()
        seen["timeout"] = timeout
        return real(addr, timeout=timeout)
    with mock.patch.object(core.socket, "create_connection", spy):
        _expect(smartwire.QueryTimeoutError,
                lambda: c.cursor().execute("select SLOWQUERY"), "expired")
    # #188: the dial gets the rest of the one 5 s cancel deadline.
    assert seen["locked"] is False, seen
    assert 4.5 < seen["timeout"] <= 5.0, seen
    c.close()


def test_96_cursor_cancel_only_its_own_run():
    srv = FakeServer()
    with _env():
        c = _connect(srv)
    a, b = c.cursor(), c.cursor()
    out = {}
    threading.Timer(0.4, lambda: out.update(b=b.cancel())).start()
    threading.Timer(0.8, lambda: out.update(a=a.cancel())).start()
    _expect(smartwire.ProgrammingError, lambda: a.execute("select SLOWQUERY"),
            "cancelled")
    assert out == {"b": False, "a": True}, out
    assert len(srv.cancels) == 1
    c.close()


def test_97_notices_capped_at_100():
    srv = FakeServer()
    with _env():
        c = _connect(srv)
    cur = c.cursor()
    cur.execute("select NOTICES150")
    assert isinstance(cur.notices, list)
    assert len(cur.notices) == 100, len(cur.notices)
    assert cur.notices[0] == "n50" and cur.notices[-1] == "n149", cur.notices[:2]
    c.close()


def test_98_loaded_once():
    env = dict(NO_FILES)
    assert session.load_catalog(env) is session.load_catalog(env)
    assert session._available_timezones() is session._available_timezones()
    path = _site([_shipped("serializable")])
    senv = dict(NO_FILES, SMARTWIRE_SESSION_CATALOG=path)
    with _site_owner():
        first = session.load_catalog(senv)
        assert session.load_catalog(senv) is first
        row = dict(_shipped("serializable"), is_active=False,
                   reason_excluded="changed")
        with open(path, "w") as f:
            json.dump({"settings": [row]}, f)
        os.utime(path, ns=(time.time_ns() + 10 ** 9,) * 2)
        again = session.load_catalog(senv)
        assert again is not first and not again["serializable"]["is_active"]


def test_95_two_target_sections():
    p = _file("two95.conf", "[default]\npriority = LOW\n\n[h:5480/DB]\n"
              "priority = NORMAL\n[H:5480/db]\npriority = HIGH\n")
    _expect(session.SettingError,
            lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
            p, "[h:5480/DB] (line 4)", "[H:5480/db] (line 6)",
            "both match")
    # Another target is not affected by them.
    r = _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}, port=5481)
    assert r["priority"][0] == "LOW"


def test_95_posix_user_file_owned_by_current_uid_or_root():
    p = _file("own95.conf", "[default]\npriority = LOW\n")
    real = os.stat(p).st_uid
    # Owned by the current uid (root is something else).
    with mock.patch.object(session.os, "geteuid", lambda: real), \
            mock.patch.object(session, "MACHINE_FILE_OWNER_UID", real + 1):
        assert _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p})["priority"]
    # Owned by root (the current uid is something else).
    with mock.patch.object(session.os, "geteuid", lambda: real + 1), \
            mock.patch.object(session, "MACHINE_FILE_OWNER_UID", real):
        assert _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p})["priority"]
    # Neither: refused.
    with mock.patch.object(session.os, "geteuid", lambda: real + 1), \
            mock.patch.object(session, "MACHINE_FILE_OWNER_UID", real + 2):
        _expect(session.SettingError,
                lambda: _resolve(env={"SMARTWIRE_SESSION_USER_FILE": p}),
                "not the current user")


def test_99_trust_on_every_connect():
    path = _site([_shipped("serializable")])
    env = dict(NO_FILES, SMARTWIRE_SESSION_CATALOG=path)
    with _site_owner():
        assert session.load_catalog(env)["serializable"]
        st = os.stat(path)
        os.chmod(path, 0o666)
        # Same size and mtime: only the trust check can see the change.
        os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))
        with mock.patch.object(session, "_stat_key", lambda p: ("same",)):
            session._SITE_CACHE[path] = (("same",), session._SITE_CACHE[path][1])
            _expect(session.SettingError, lambda: session.load_catalog(env),
                    "world-writable")
        os.chmod(path, 0o644)


def test_99_long_numbers():
    for name in ("inlist_threshold", "factrel_size_threshold"):
        _expect(session.SettingError, lambda: _lit(name, "9" * 5000),
                "too long")
        _expect(session.SettingError, lambda: _lit(name, "1" * 65), "too long")
    assert _lit("inlist_threshold", "0" * 63 + "7") == "7"
    _expect(session.SettingError,
            lambda: _lit("factrel_size_threshold", "1e99999"), "not a finite")


def test_99_failed_timer_cancel_is_not_a_timeout():
    srv = FakeServer(errors={"FAILLATER": "ERROR:  division by zero"})
    with _env():
        c = _connect(srv, session={"query_timeout": 1})
    cur = c.cursor()

    def refuse(*a, **k):
        raise OSError("connection refused (test)")
    real_set = srv.cancelled.set
    with mock.patch.object(core.socket, "create_connection", refuse), \
            mock.patch.object(c.log, "warning") as warn:
        threading.Timer(2.0, real_set).start()   # let the query end
        exc = _expect(smartwire.ProgrammingError,
                      lambda: cur.execute("select SLOWQUERY"), "cancelled")
    assert not isinstance(exc, smartwire.QueryTimeoutError), exc
    assert c._timed_out is None
    assert any("cancel was not sent" in a[0][0] and "refused" in str(a)
               for a in warn.call_args_list), warn.call_args_list
    srv.cancelled.clear()
    c.close()


def test_99_cancel_connect_error():
    srv = FakeServer()
    with _env():
        c = _connect(srv)
    socks = []

    class Boom:
        def __init__(self):
            self.closed = False
            socks.append(self)

        def sendall(self, b):
            raise OSError("reset (test)")

        def close(self):
            self.closed = True
    seen = {}

    def go():
        try:
            c.cancel()
        except Exception as exc:
            seen["exc"] = exc
        srv.cancelled.set()
    with mock.patch.object(core.socket, "create_connection",
                           lambda *a, **k: Boom()):
        threading.Timer(0.3, go).start()
        _expect(smartwire.ProgrammingError,
                lambda: c.cursor().execute("select SLOWQUERY"), "cancelled")
    assert isinstance(seen.get("exc"), smartwire.InterfaceError), seen
    assert socks and socks[0].closed
    srv.cancelled.clear()
    c.close()


def test_99_site_row_replaces_by_normalised_name():
    row = dict(_shipped("inlist_threshold"), name=" Inlist-Threshold ", max=9)
    with _site_owner():
        idx = session.load_catalog(_site_env([row]))
    assert idx["inlist_threshold"]["max"] == 9
    assert sum(1 for r in {id(v): v for v in idx.values()}.values()
               if session.normalise(r["name"]) == "inlist_threshold") == 1


if __name__ == "__main__":
    failed = 0
    names = [n for n in sorted(globals()) if n.startswith("test_")]
    for name in names:
        try:
            globals()[name]()
            print("PASS", name)
        except Exception as exc:
            failed += 1
            print("FAIL", name, repr(exc))
    print("%d passed, %d failed" % (len(names) - failed, failed))
    sys.exit(1 if failed else 0)

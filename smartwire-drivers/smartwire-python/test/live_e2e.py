"""Live end-to-end test of smartwire-python against real appliances.

Hosts and credentials come from the environment, so that no lab address or
password is in the repository:

    SMARTWIRE_TEST_HOSTS         comma-separated: one NPS 7.x and one NPS 11.x
    SMARTWIRE_TEST_USER          a user that can create a table, create an
                                 external table and drop a session
    SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB            default DEVELOPMENT
    SMARTWIRE_TEST_PORT          default 5480
    SMARTWIRE_TEST_SKIP          optional, comma-separated step names
    SMARTWIRE_TEST_ALLOW_PARTIAL 1 = do not require both generations
    SMARTWIRE_TEST_INSTALLED     1 = import the installed wheel, not driver-src
    SMARTWIRE_TEST_KRB_NAMES     optional, "host=fqdn,...": the Kerberos name of
                                 each host (Kerberos needs the name of the SPN,
                                 never an address). A host with no name: the
                                 step kerberos is skipped (exit 3)
    SMARTWIRE_TEST_KRB_USER      the database user of the Kerberos principal
    SMARTWIRE_TEST_KRB_DB        default SYSTEM
    The step kerberos uses the ticket cache of the caller (kinit, KRB5CCNAME).

Run: python3 test/live_e2e.py

Exit codes: 0 = every step ran and passed on both generations. 1 = a step
failed. 2 = a required variable is not set. 3 = INCOMPLETE: no step failed,
but a step was skipped or a generation is absent. Only 0 is a release proof.
"""
import os
import shutil
import signal
import sys
import tempfile
import time

# SMARTWIRE_TEST_INSTALLED=1 tests the installed wheel, not driver-src.
if os.environ.get("SMARTWIRE_TEST_INSTALLED") != "1":
    sys.path.insert(0, os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
import smartwire  # noqa: E402
if os.environ.get("SMARTWIRE_TEST_INSTALLED") == "1":
    assert "driver-src" not in smartwire.__file__, smartwire.__file__
from smartwire import core, handshake  # noqa: E402

USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "DEVELOPMENT")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
SKIP = {s.strip() for s in os.environ.get("SMARTWIRE_TEST_SKIP", "").split(",")
        if s.strip()}
ALLOW_PARTIAL = os.environ.get("SMARTWIRE_TEST_ALLOW_PARTIAL") == "1"
ODBC = handshake.ANNOUNCED_CLIENT_TYPE == handshake.NPSCLIENT_TYPE_ODBC
HANG_LIMIT = 30
KRB_NAMES = dict(p.split("=", 1) for p in
                 os.environ.get("SMARTWIRE_TEST_KRB_NAMES", "").split(",")
                 if "=" in p)
KRB_USER = os.environ.get("SMARTWIRE_TEST_KRB_USER", "")
KRB_DB = os.environ.get("SMARTWIRE_TEST_KRB_DB", "SYSTEM")


class StepSkipped(Exception):
    pass


class Hang(BaseException):
    pass


def _on_alarm(signum, frame):
    raise Hang("no answer in %d s: a read loop spins or waits" % HANG_LIMIT)


def connect(host):
    return smartwire.connect(user=USER, password=PASSWORD, host=host,
                             port=PORT, database=DB, securityLevel=0,
                             timeout=60)


def one(conn, sql, params=None):
    cur = conn.cursor()
    if params:
        cur.execute(sql, params)
    else:
        cur.execute(sql)
    return cur.fetchall()


def step_session_type(host, conn, major):
    sid = one(conn, "SELECT CURRENT_SID")[0][0]
    kind = str(one(conn, "SELECT TYPE FROM _V_SESSION WHERE ID = %d"
                   % sid)[0][0]).strip()
    if ODBC:
        assert kind == "sql-odbc", "session %s has type %r" % (sid, kind)
    else:
        assert kind != "sql-odbc", "type 13 was requested, got %r" % kind
    return "session %s type=%s" % (sid, kind)


def step_parameters(host, conn, major):
    rows = one(conn, "SELECT ?::INTEGER + 1, ?::VARCHAR(20)", (41, "O'Brien ?"))
    assert rows[0][0] == 42 and rows[0][1] == "O'Brien ?", rows
    return "parameterised SELECT round trip"


def step_abort(host, conn, major):
    """The server must be able to end a session of this driver, and the
    victim must then raise at once (issues #10 and #9). A type 13 session on
    NPS 7 is the opposite case: the server must REFUSE, which is the defect
    that the ODBC announcement removes."""
    victim = connect(host)
    try:
        vsid = one(victim, "SELECT CURRENT_SID")[0][0]
        cur = conn.cursor()
        if not ODBC and major < 11:
            try:
                cur.execute("DROP SESSION %d" % vsid)
            except Exception as exc:
                assert "invalid client type" in str(exc), exc
                return ("type 13 session %s: server refused DROP SESSION "
                        "with 'invalid client type', as issue #10 states"
                        % vsid)
            raise AssertionError("NPS %s dropped a type 13 session" % major)
        cur.execute("DROP SESSION %d" % vsid)
        started = time.time()
        signal.signal(signal.SIGALRM, _on_alarm)
        signal.alarm(HANG_LIMIT)
        try:
            one(victim, "SELECT COUNT(*) FROM _V_TABLE")
        except (core.ConnectionClosedError, ConnectionError) as exc:
            seen = "%s in %.2fs" % (type(exc).__name__, time.time() - started)
        else:
            raise AssertionError("victim session %s still answers after "
                                 "DROP SESSION" % vsid)
        finally:
            signal.alarm(0)
        deadline = time.time() + 5
        while one(conn, "SELECT COUNT(*) FROM _V_SESSION WHERE ID = %d"
                  % vsid)[0][0]:
            assert time.time() < deadline, "session %s is still listed" % vsid
            time.sleep(0.5)
        return "DROP SESSION %s ok; victim raised %s" % (vsid, seen)
    finally:
        try:
            victim.close()
        except Exception:
            pass


def step_exttab(host, conn, major):
    table = "SW_PY_E2E_%d" % os.getpid()
    workdir = tempfile.mkdtemp(prefix="sw_py_e2e_")
    path = os.path.join(workdir, "unload.dat")
    cur = conn.cursor()
    try:
        cur.execute("CREATE TABLE %s (I INTEGER, V VARCHAR(20))" % table)
        cur.execute("INSERT INTO %s VALUES (1, 'one')" % table)
        cur.execute("INSERT INTO %s VALUES (2, 'two')" % table)
        # 'python' on purpose: the driver must rewrite it for this session.
        # The second pass uses the value with no quotes.
        # JDBC with no quotes: both generations refuse it from an ODBC
        # session, so this pass fails if the rewrite misses that form.
        for option in ("REMOTESOURCE 'python'", "REMOTESOURCE JDBC"):
            if os.path.exists(path):
                os.unlink(path)
            cur.execute("CREATE EXTERNAL TABLE '%s' USING (%s DELIMITER '|') "
                        "AS SELECT * FROM %s" % (path, option, table))
            data = sorted(open(path).read().split())
            assert data == ["1|one", "2|two"], (option, data)
        cur.execute("DELETE FROM %s" % table)
        cur.execute("INSERT INTO %s SELECT * FROM EXTERNAL '%s' "
                    "SAMEAS %s USING (REMOTESOURCE 'python' DELIMITER '|')"
                    % (table, path, table))
        n = one(conn, "SELECT COUNT(*) FROM %s" % table)[0][0]
        assert n == 2, n
        return "unload (quoted and unquoted option) + load, 2 rows each way"
    finally:
        try:
            cur.execute("DROP TABLE %s" % table)
        except Exception as exc:  # report, do not hide the first error
            print("  [warn] cleanup: DROP TABLE %s failed: %s" % (table, exc))
        shutil.rmtree(workdir, ignore_errors=True)


def step_tls(host, conn, major):
    """securityLevel 3 ("only secured") must connect over TLS, and close()
    must close the TLS socket (#12: level 3 could never connect, and close()
    left the TLS socket open)."""
    import ssl
    tls = smartwire.connect(user=USER, password=PASSWORD, host=host,
                            port=PORT, database=DB, securityLevel=3,
                            timeout=60)
    sock = tls._usock
    try:
        assert isinstance(sock, ssl.SSLSocket), type(sock)
        version = sock.version()
        session_type = one(tls, "SELECT TYPE FROM _V_SESSION "
                                "WHERE ID = CURRENT_SID")[0][0]
    finally:
        tls.close()
    assert sock.fileno() == -1, "close() left the TLS socket open"
    return "securityLevel 3: %s, session type=%s, closed" % (
        version, session_type)


def step_kerberos(host, conn, major):
    """Kerberos login from the ticket cache, in cleartext and with TLS
    (securityLevel 3), with the client type that the driver announces (#12)."""
    import ssl
    name = KRB_NAMES.get(host)
    if not name or not KRB_USER:
        raise StepSkipped("no Kerberos name for this host "
                          "(SMARTWIRE_TEST_KRB_NAMES, SMARTWIRE_TEST_KRB_USER)")
    seen = []
    for level in (0, 3):
        krb = smartwire.connect(user=KRB_USER, host=name, port=PORT,
                                database=KRB_DB, securityLevel=level,
                                timeout=60, kerberos=True)
        try:
            user, session_type = one(krb, "SELECT CURRENT_USER, (SELECT TYPE "
                                          "FROM _V_SESSION WHERE ID = "
                                          "CURRENT_SID)")[0]
            tls = isinstance(krb._usock, ssl.SSLSocket)
        finally:
            krb.close()
        assert user.upper() == KRB_USER.upper(), (user, KRB_USER)
        assert tls == (level == 3), (level, tls)
        seen.append("level %d%s" % (level, " TLS" if tls else ""))
    return "user %s, session type=%s, %s" % (user, session_type,
                                              ", ".join(seen))


def step_load_missing_file(host, conn, major):
    """#29, #292: a load from a client file that does not exist fails at
    once with the file error and the server text. The driver sends the
    12-byte EXTAB_ERROR frame, so the session stays usable and runs the
    next query. Before #29 the statement hung; before #292 the server
    ended the session."""
    victim = connect(host)
    signal.signal(signal.SIGALRM, _on_alarm)
    signal.alarm(HANG_LIMIT)
    try:
        t0 = time.time()
        try:
            victim.cursor().execute(
                "SELECT COUNT(*) FROM EXTERNAL '/nonexistent-sw29/x.dat' "
                "(i INT) USING (REMOTESOURCE 'odbc')")
        except core.ProgrammingError as exc:
            assert "No such file" in str(exc), exc
            took = time.time() - t0
        else:
            raise AssertionError("a load from a missing file succeeded")
        cur = victim.cursor()
        cur.execute("SELECT 1")
        assert list(cur.fetchall()) == [[1]], "the next query failed"
    finally:
        signal.alarm(0)
        victim.close()
    return "failed in %.1fs with the file error; the session runs SELECT 1" % took


STEPS = [("session_type", step_session_type), ("parameters", step_parameters),
         ("abort", step_abort), ("exttab", step_exttab), ("tls", step_tls),
         ("kerberos", step_kerberos), ("load_missing_file", step_load_missing_file)]


def run(host):
    """Return (failed, skipped, major) for one host."""
    try:
        conn = connect(host)
    except Exception as exc:
        print("[%s] [FAIL] connect: %s: %s" % (host, type(exc).__name__, exc))
        return 1, 0, None
    version = str(one(conn, "SELECT SYSTEM_SOFTWARE_VERSION "
                      "FROM _V_SYSTEM_INFO")[0][0])
    digits = "".join(ch if ch.isdigit() else " " for ch in version).split()
    major = int(digits[0])
    print("[%s] NPS %s (major %d), driver %s from %s, announces type %d" % (
        host, version, major, smartwire.__version__,
        os.path.dirname(smartwire.__file__), handshake.ANNOUNCED_CLIENT_TYPE))
    failed = skipped = 0
    for name, step in STEPS:
        if name in SKIP:
            skipped += 1
            print("[%s] [SKIP] %s (SMARTWIRE_TEST_SKIP)" % (host, name))
            continue
        try:
            print("[%s] [OK]   %s: %s" % (host, name, step(host, conn, major)))
        except StepSkipped as why:
            skipped += 1
            print("[%s] [SKIP] %s (%s)" % (host, name, why))
        except Exception as exc:
            failed += 1
            print("[%s] [FAIL] %s: %s: %s" % (host, name,
                                               type(exc).__name__, exc))
            try:
                conn.rollback()
            except Exception:
                pass
    try:
        conn.close()
    except Exception:
        pass
    return failed, skipped, major


def main():
    hosts = [h.strip() for h in
             os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts or not USER or not PASSWORD:
        print("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and "
              "SMARTWIRE_TEST_PASSWORD")
        return 2
    results = [run(h) for h in hosts]
    failed = sum(r[0] for r in results)
    skipped = sum(r[1] for r in results)
    majors = {r[2] for r in results if r[2] is not None}
    both = any(m < 11 for m in majors) and any(m >= 11 for m in majors)
    if failed:
        print("live_e2e: %d step(s) FAILED" % failed)
        return 1
    reasons = []
    if skipped:
        reasons.append("%d step(s) skipped" % skipped)
    if not both:
        reasons.append("need one NPS 7.x and one NPS 11.x host, got majors %s"
                       % sorted(majors))
    if reasons:
        note = " (one generation by request)" if ALLOW_PARTIAL else ""
        print("live_e2e: INCOMPLETE%s: %s" % (note, "; ".join(reasons)))
        return 3
    print("live_e2e: PASS on both generations (the driver announced type %d)"
          % handshake.ANNOUNCED_CLIENT_TYPE)
    return 0


if __name__ == "__main__":
    sys.exit(main())

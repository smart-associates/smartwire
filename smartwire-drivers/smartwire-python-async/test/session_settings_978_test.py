"""Offline: session settings and query_timeout in python-async (issue #978).

The contract is docs/session-settings.md. smartwire_async reads the shared
catalog smartwire-drivers/session-settings.json as smartwire-python does:
the package ships byte copies of the catalog and of the resolver
(smartwire-python/driver-src/smartwire/session.py), and this test fails
when a copy differs. The rules tested here:
  - a bad name, value or file fails connect() before any network I/O;
  - the active 'set' rows run after login, in rule_order, one statement
    each; a value can never end its literal (quoting);
  - no setting gives no extra round trip;
  - a failed SET fails connect() with the name, the server text and the
    source, and the driver closes the socket;
  - precedence: environment < connect(session=...);
  - a site catalog row switches a row off or adds a row, with no code
    change;
  - query_timeout (apply = client) becomes Connection.query_timeout; a
    statement that runs longer is cancelled with the CancelRequest,
    drained, and fails with sqlstate 57014; the connection stays usable;
  - with no cancel key a timeout is refused before the send;
  - BEGIN, COMMIT and ROLLBACK text is never timed out;
  - stream() takes query_timeout as its default timeout.

A fake server answers. No appliance needed.
Run: python3 test/session_settings_978_test.py
"""
import asyncio
import json
import os
import struct
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
for _k in list(os.environ):
    if _k.startswith("SMARTWIRE_SESSION_"):
        del os.environ[_k]
# No machine or user file of this host may change the test.
os.environ["SMARTWIRE_SESSION_MACHINE_FILE"] = ""
os.environ["SMARTWIRE_SESSION_USER_FILE"] = ""

import smartwire_async as sa  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0
PID, KEY = 978, 97800
DRIVERS = os.path.join(HERE, "..", "..")
PKG = os.path.join(HERE, "..", "smartwire_async")


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


def z():
    return frame("Z", b"")


def tag(t):
    return frame("C", t.encode() + b"\0")


def select(value):
    t = struct.pack(">h", 1) + b"x\0" + struct.pack(">ihib", 23, 4, -1, 0)
    v = value.encode()
    return frame("T", t) + frame("D", b"\x80" + struct.pack(">i", len(v) + 4) + v) + tag("SELECT")


SLOW = {
    "SLOW": (1.0, select("101")),
    "SLOW112": (1.0, frame("E", b"ERROR:  Transaction rolled back by client\n\0")),
    "SLOWCANCEL": (1.0, frame("E", b"ERROR:  Query was cancelled.\n\0")),
    "SLOWNZPLSQL": (1.0, frame("E", b"ERROR:  Current transaction block is aborted\n\0")),
    "QUICK": (0.5, select("102")),
}


class FakeNps:
    """Records each SQL text. HANG ends only after a CancelRequest with the
    session key; COMMIT answers after 0.5 s; a SET with FAILME fails."""

    def __init__(self):
        self.events = []
        self.cancelled = asyncio.Event()

    async def serve(self, reader, writer):
        try:
            first = await reader.readexactly(1)
            if first == b"\0":                 # a CancelRequest: int32 16 ...
                length, code, pid, key = struct.unpack(">iiii", first + await reader.readexactly(15))
                self.events.append(("cancel", pid, key))
                if (length, code, pid, key) == (16, 80877102, PID, KEY):
                    self.cancelled.set()
                return
            await reader.readexactly(4)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.events.append(("sql", sql))
                if sql in ("HANG", "HANG112"):
                    await self.cancelled.wait()
                    self.cancelled.clear()
                    # NPS 7.2 and NPS 11.2 answer a cancel with other texts.
                    text = (b"ERROR:  Transaction rolled back by client\n\0" if sql == "HANG112"
                            else b"ERROR:  Query was cancelled.\n\0")
                    writer.write(frame("E", text) + z())
                elif sql in SLOW:
                    # Review M1: a statement that ends by itself after 1 s,
                    # whatever cancel comes. "answered" is logged before the
                    # answer goes out, so a client EOF before it is a close
                    # mid-query.
                    await asyncio.sleep(SLOW[sql][0])
                    self.events.append(("answered", sql))
                    writer.write(SLOW[sql][1] + z())
                elif sql == "COMMIT":
                    await asyncio.sleep(0.5)
                    writer.write(tag("COMMIT") + z())
                elif "FAILME" in sql:
                    writer.write(frame("E", b"ERROR:  bad value FAILME\n\0") + z())
                elif sql.startswith(("SET ", "ALTER ")):
                    writer.write(tag("SET VARIABLE") + z())
                else:
                    writer.write(select(sql.split()[-1]) + z())
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError):
            self.events.append(("eof",))
        finally:
            writer.close()

    def sql(self):
        return [e[1] for e in self.events if e[0] == "sql"]


async def no_login(c, reader, writer, **kw):
    """Replaces _login: the fake server has no handshake. It keeps the
    session key, as the real login does from the 'K' message."""
    c._backend_key = (PID, KEY)


async def connect_fake(nps_port, **kw):
    return await sa.connect(host="127.0.0.1", port=nps_port, database="d", user="u",
                            password="p", **kw)


async def with_fake(fn):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    real = sa._login
    sa._login = no_login
    try:
        await asyncio.wait_for(fn(nps, port), 30)
    finally:
        sa._login = real
        server.close()
    print(f"  ok {fn.__name__}")


# ---- the copies ------------------------------------------------------------

def t_copies():
    with open(os.path.join(DRIVERS, "session-settings.json"), "rb") as a, \
            open(os.path.join(PKG, "session-settings.json"), "rb") as b:
        check(a.read() == b.read(), "smartwire_async/session-settings.json differs from "
                                    "smartwire-drivers/session-settings.json: copy it again")
    with open(os.path.join(DRIVERS, "smartwire-python", "driver-src", "smartwire", "session.py"),
              "rb") as a, open(os.path.join(PKG, "_session.py"), "rb") as b:
        check(a.read() == b.read(), "smartwire_async/_session.py differs from smartwire-python "
                                    "driver-src/smartwire/session.py: copy it again")
    with open(os.path.join(HERE, "..", "pyproject.toml")) as f:
        check('"session-settings.json"' in f.read(), "the catalog is package data")
    check(sa._session.CATALOG_FILE == os.path.join(os.path.abspath(PKG), "session-settings.json"),
          f"the resolver reads the package copy: {sa._session.CATALOG_FILE}")
    print("  ok t_copies")


# ---- connect() ----------------------------------------------------------------

async def t_bad_setting_no_socket():
    accepted = []

    async def note(reader, writer):
        accepted.append(1)
        writer.close()

    server = await asyncio.start_server(note, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        for session, text in [({"no_such_setting": 1}, "unknown session setting"),
                              ({"priority": "urgent"}, "is not one of"),
                              ({"time_zone": "+02:00"}, "is an offset"),
                              ({"inlist_threshold": "1; DROP TABLE t"}, "decimal integer"),
                              ({"datestyle": "ISO"}, "is not enabled"),
                              ("time_zone=UTC", "must be a dict")]:
            try:
                await connect_fake(port, session=session)
                check(False, f"{session!r} must raise")
            except SmartWireError as e:
                check(text in str(e), f"{session!r}: {text!r} in {e}")
        await asyncio.sleep(0.05)
        check(accepted == [], f"no TCP connection was made: {accepted}")
    finally:
        server.close()
    print("  ok t_bad_setting_no_socket")


async def t_applied_in_order(nps, port):
    c = await connect_fake(port, session={"Application-Name": "x'; DROP TABLE t; --",
                                          "priority": "high", "TimeZone": "UTC"})
    try:
        got = nps.sql()
        check(got == ["SET TIME ZONE 'UTC'",
                      "SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'",
                      "ALTER SESSION SET PRIORITY TO HIGH"], f"rule_order and quoting: {got}")
        r = await c.query("SELECT 7")
        check(r.rows == [[7]], f"the connection works after the settings: {r.rows}")
    finally:
        await c.close()


async def t_no_settings_no_round_trip(nps, port):
    c = await connect_fake(port)
    try:
        check(nps.sql() == [], f"no setting gives no statement: {nps.sql()}")
        check(c.query_timeout == 0, f"no query_timeout by default: {c.query_timeout}")
    finally:
        await c.close()


async def t_env_precedence(nps, port):
    os.environ["SMARTWIRE_SESSION_CLIENT_APPLICATION_NAME"] = "from-env"
    try:
        c = await connect_fake(port)
        await c.close()
        c = await connect_fake(port, session={"client_application_name": "from-arg"})
        await c.close()
    finally:
        del os.environ["SMARTWIRE_SESSION_CLIENT_APPLICATION_NAME"]
    check(nps.sql() == ["SET CLIENT_APPLICATION_NAME TO 'from-env'",
                        "SET CLIENT_APPLICATION_NAME TO 'from-arg'"],
          f"environment applies; connect(session=...) wins: {nps.sql()}")


async def t_failed_set_closes(nps, port):
    try:
        await connect_fake(port, session={"client_application_name": "FAILME"})
        check(False, "a failed SET must fail connect()")
    except SmartWireError as e:
        text = str(e)
        check("client_application_name" in text and "bad value FAILME" in text
              and "connect(session=...)" in text, f"name, server text and source: {text}")
    await asyncio.sleep(0.1)
    check(("eof",) in nps.events, f"the driver closed the socket: {nps.events}")


async def t_site_catalog(nps, port):
    shipped = json.load(open(os.path.join(PKG, "session-settings.json")))
    tz = dict(next(r for r in shipped["settings"] if r["name"] == "time_zone"))
    tz["is_active"] = False
    tz["reason_excluded"] = "switched off by the site (test)"
    extra = {"rule_order": 5, "name": "i978_custom", "aliases": [], "apply": "set",
             "sql_template": "SET I978_CUSTOM TO {value}", "type": "int", "min": 0,
             "max": 10, "is_active": True}
    folder = tempfile.mkdtemp(prefix="sw978-")
    path = os.path.join(folder, "site.json")
    with open(path, "w") as f:
        json.dump({"settings": [tz, extra]}, f)
    os.chmod(path, 0o600)
    old_uid = sa._session.MACHINE_FILE_OWNER_UID
    sa._session.MACHINE_FILE_OWNER_UID = os.geteuid()   # CI does not run as root
    os.environ["SMARTWIRE_SESSION_CATALOG"] = path
    try:
        try:
            await connect_fake(port, session={"time_zone": "UTC"})
            check(False, "a row that the site switched off must fail")
        except SmartWireError as e:
            check("is not enabled" in str(e) and "switched off by the site" in str(e), str(e))
        c = await connect_fake(port, session={"i978_custom": "7"})
        await c.close()
        check(nps.sql() == ["SET I978_CUSTOM TO 7"], f"the site row is applied: {nps.sql()}")
    finally:
        del os.environ["SMARTWIRE_SESSION_CATALOG"]
        sa._session.MACHINE_FILE_OWNER_UID = old_uid


async def t_query_timeout_from_session(nps, port):
    c = await connect_fake(port, session={"statement_timeout": "2"})
    try:
        check(c.query_timeout == 2, f"query_timeout from the session: {c.query_timeout}")
        check(nps.sql() == [], f"query_timeout is a client setting, not a SET: {nps.sql()}")
        try:
            await connect_fake(port, session={"query_timeout": -1})
            check(False, "a negative query_timeout must fail")
        except SmartWireError as e:
            check("less than the minimum" in str(e), str(e))
    finally:
        await c.close()


# ---- query_timeout on a statement ---------------------------------------------

async def with_conn(fn, key=True):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "127.0.0.1", "d", "u")
    conn.port = port
    if key:
        conn._backend_key = (PID, KEY)
    try:
        await asyncio.wait_for(fn(conn, nps), 30)
    finally:
        await conn.close()
        server.close()
    print(f"  ok {fn.__name__}")


async def t_timeout_cancels_and_drains(conn, nps):
    conn.query_timeout = 0.3
    t = time.monotonic()
    try:
        await conn.query("HANG")
        check(False, "the statement must time out")
    except SmartWireError as e:
        check(e.sqlstate == "57014", f"sqlstate 57014: {e.sqlstate} {e}")
        check("query_timeout" in str(e) and "0.3" in str(e)
              and "connection.query_timeout" in str(e), f"the message says why: {e}")
    dt = time.monotonic() - t
    check(0.25 < dt < 3, f"the timeout fired near 0.3 s: {dt:.2f}")
    check(("cancel", PID, KEY) in nps.events, f"a CancelRequest with the key: {nps.events}")
    check(not conn._closed and not conn._busy, "the connection stays open and free")
    r = await conn.query("SELECT 42")
    check(r.rows == [[42]], f"the next statement reads its own answer: {r.rows}")
    # NPS 11.2 answers the cancel with "Transaction rolled back by client".
    try:
        await conn.query("HANG112")
        check(False, "the statement must time out")
    except SmartWireError as e:
        check(e.sqlstate == "57014", f"the NPS 11.2 cancel answer is a timeout too: {e}")
    n = conn.cancels_sent
    r = await conn.query("SELECT 43")
    check(r.rows == [[43]] and conn.cancels_sent == n, "a quick statement is not cancelled")


async def t_timeout_without_key_refused(conn, nps):
    conn.query_timeout = 1
    try:
        await conn.query("SELECT 1")
        check(False, "no key and a timeout must refuse")
    except SmartWireError as e:
        check("no cancel key" in str(e), str(e))
    check(nps.sql() == [], f"nothing was sent: {nps.sql()}")
    conn.query_timeout = 0
    r = await conn.query("SELECT 5")
    check(r.rows == [[5]], "with no timeout the statement runs")


async def t_tx_control_not_timed_out(conn, nps):
    conn.query_timeout = 0.2
    r = await conn.query("COMMIT")
    check(r.command_tag == "COMMIT", f"COMMIT is never cancelled by query_timeout: {r}")
    check(not any(e[0] == "cancel" for e in nps.events), f"no cancel: {nps.events}")


async def t_stream_default_timeout(conn, nps):
    conn.query_timeout = 0.3
    try:
        async with conn.stream("HANG") as rows:
            async for _ in rows:
                pass
        check(False, "the stream must time out")
    except SmartWireError as e:
        check(e.sqlstate == "57014", f"stream sqlstate 57014: {e}")
    r = await conn.query("SELECT 9")
    check(r.rows == [[9]], f"the connection is free after the stream: {r.rows}")


class FailedCancel:
    """Review M1: every cancel send fails (a refused cancel port). The
    drain time is short, so a close at a drain deadline comes well before
    the 1 s answer of SLOW."""

    def __enter__(self):
        self.real, self.drain = Connection._send_cancel, sa._DRAIN_SECONDS
        self.tries = 0

        async def refused(conn):
            self.tries += 1
            raise OSError("cancel port refused (test)")
        Connection._send_cancel = refused
        sa._DRAIN_SECONDS = 0.4
        return self

    def __exit__(self, *exc):
        Connection._send_cancel, sa._DRAIN_SECONDS = self.real, self.drain


def no_close_mid_query(nps, sql):
    ev = nps.events
    check(("answered", sql) in ev, f"{sql}: the server answered: {ev}")
    check(("eof",) not in ev[:ev.index(("answered", sql))],
          f"{sql}: no client EOF before the answer (NPS 7.2 restarts): {ev}")


async def t_failed_cancel_runs_on(conn, nps):
    """Review M1 (9.9.3, 9.10 step 3): a timeout whose cancel send fails
    never closes the socket mid-query. The statement runs on; its result
    comes back, and its own error is never a timeout."""
    conn.query_timeout = 0.2
    with FailedCancel() as fc:
        r = await conn.query("SLOW")
        check(r.rows == [[101]], f"the statement ran on to its result: {r.rows}")
        no_close_mid_query(nps, "SLOW")
        check(fc.tries == 1, f"one cancel try, as smartwire-python: {fc.tries}")
        check(conn.cancels_sent == 0 and not conn._closed and not conn._busy,
              "no cancel was counted; the connection is open and free")
        # Review S5: "Transaction rolled back by client" (it also ends a
        # failed external-table load) and the NZPLSQL abort text are a
        # cancel only after a sent cancel. N1: "Query was cancelled" too
        # (the server text keeps its own rule sqlstate, but the driver
        # never claims a timeout it did not cause).
        for sql, text in (("SLOW112", "Transaction rolled back by client"),
                          ("SLOWNZPLSQL", "Current transaction block is aborted"),
                          ("SLOWCANCEL", "Query was cancelled")):
            try:
                await conn.query(sql)
                check(False, f"{sql} must raise its server error")
            except SmartWireError as e:
                check(text in str(e) and "query timeout" not in str(e)
                      and (e.sqlstate is None or e.sqlstate_source == "rule"),
                      f"{sql}: the plain server error, not a driver timeout: {e!r} {e.sqlstate}")
                if sql != "SLOWCANCEL":
                    check(e.sqlstate != "57014", f"{sql}: not 57014: {e.sqlstate}")
            no_close_mid_query(nps, sql)
    r = await conn.query("SELECT 44")
    check(r.rows == [[44]], f"the connection is usable: {r.rows}")


async def t_caller_cancel_failed_send_drains(conn, nps):
    """Review M1 on the #188 path: a task cancel whose cancel send fails
    tries once more at half the drain time, then reads the answer to its
    end. No drain deadline runs, so no close mid-query."""
    with FailedCancel() as fc:
        task = asyncio.ensure_future(conn.query("SLOW"))
        await asyncio.sleep(0.1)
        task.cancel()
        try:
            await task
            check(False, "the caller gets the cancel")
        except asyncio.CancelledError:
            pass
        r = await conn.query("SELECT 45")      # waits for the drain
        check(r.rows == [[45]], f"the next statement reads its own answer: {r.rows}")
        no_close_mid_query(nps, "SLOW")
        check(fc.tries == 2, f"one send and one retry at half the drain time: {fc.tries}")
        # close() while a statement runs takes the same path.
        task = asyncio.ensure_future(conn.query("SLOW"))
        await asyncio.sleep(0.1)
        await conn.close()
        no_close_mid_query(nps, "SLOW")
        check(conn._closed, "close() waited for the answer, then closed")
        r = await asyncio.wait_for(task, 1)
        check(r.rows == [[101]], f"the statement ended by itself: {r.rows}")


async def t_stream_failed_cancel_runs_on(conn, nps):
    """Review M1 and S2: a stream timeout whose cancel send fails reads on
    with no limit; it never claims a cancel."""
    conn.query_timeout = 0.2
    with FailedCancel():
        async with conn.stream("SLOW") as rows:
            got = [row async for row in rows]
    check(got == [[101]], f"the stream read the rows of the statement: {got}")
    no_close_mid_query(nps, "SLOW")
    check(not conn._closed and not conn._busy, "the connection is open and free")


async def t_timeout_completed_during_cancel(conn, nps):
    """Review S5: a statement that ends by itself after a sent cancel
    returns its rows; it ran to its end."""
    conn.query_timeout = 0.2
    r = await conn.query("QUICK")
    check(r.rows == [[102]], f"the rows of the statement: {r.rows}")
    check(conn.cancels_sent == 1, f"a cancel was sent: {conn.cancels_sent}")


async def t_stream_without_key_refused(conn, nps):
    """Review S2: stream() refuses a timeout before the send when the
    server sent no cancel key, as query() does."""
    for timeout, qt in ((None, 0.3), (0.5, 0)):
        conn.query_timeout = qt
        try:
            async with conn.stream("SELECT 1", timeout=timeout) as rows:
                async for _ in rows:
                    pass
            check(False, f"no key and a stream timeout must refuse ({timeout}, {qt})")
        except SmartWireError as e:
            check("no cancel key" in str(e) and "nothing was sent" in str(e), str(e))
        check(nps.sql() == [] and not conn._busy, f"nothing was sent: {nps.sql()}")
    conn.query_timeout = 0
    async with conn.stream("SELECT 6") as rows:
        got = [row async for row in rows]
    check(got == [[6]], f"with no timeout the stream runs: {got}")


def t_setter_validation():
    c = Connection.__new__(Connection)
    for bad in (-1, True, "5", float("nan"), float("inf"), 2147484, None):
        try:
            c.query_timeout = bad
            check(False, f"{bad!r} must raise")
        except SmartWireError as e:
            check("query_timeout" in str(e), str(e))
    c.query_timeout = 1.5
    check(c.query_timeout == 1.5, "a float is accepted")
    c.query_timeout = 0
    check(c.query_timeout == 0, "0 means no limit")
    print("  ok t_setter_validation")


async def amain():
    await t_bad_setting_no_socket()
    await with_fake(t_applied_in_order)
    await with_fake(t_no_settings_no_round_trip)
    await with_fake(t_env_precedence)
    await with_fake(t_failed_set_closes)
    await with_fake(t_site_catalog)
    await with_fake(t_query_timeout_from_session)
    await with_conn(t_timeout_cancels_and_drains)
    await with_conn(t_timeout_without_key_refused, key=False)
    await with_conn(t_tx_control_not_timed_out)
    await with_conn(t_stream_default_timeout)
    await with_conn(t_failed_cancel_runs_on)
    await with_conn(t_caller_cancel_failed_send_drains)
    await with_conn(t_stream_failed_cancel_runs_on)
    await with_conn(t_timeout_completed_during_cancel)
    await with_conn(t_stream_without_key_refused, key=False)


def main():
    t_copies()
    t_setter_validation()
    asyncio.run(amain())
    print(f"all ok ({checks} checks)")


main()

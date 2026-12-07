"""Live: cancel and drain on real appliances (issue #188). Light load only.

A NZPLSQL procedure SW188_LOOP(seconds) loops on timeofday() with no
table data. The driver cancels it after about 1 s:
1. cancel() from a second thread;
2. a KeyboardInterrupt (SIGALRM) in the main thread: the driver sends the
   CancelRequest, drains to 'Z', and keeps the connection;
3. a socket timeout (connect timeout=1): the same.
After each, SELECT 42 must return 42 on the same connection.

Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_LIVE_PORT (default 5480), SMARTWIRE_LIVE_DATABASE
(default SYSTEM), SMARTWIRE_LIVE_USER, SMARTWIRE_LIVE_PASSWORD. The user
must be able to create a procedure; the test drops it.
Run: python3 test/cancel_188_live.py
"""
import os
import signal
import socket
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

PROC = "SW188_LOOP"
RESULTS = {}
ACCEPTED = ("Query was cancelled", "Current transaction block is aborted")

CREATE = """CREATE OR REPLACE PROCEDURE %s(INTEGER) RETURNS INTEGER
LANGUAGE NZPLSQL AS
BEGIN_PROC
DECLARE
  secs ALIAS FOR $1;
  t0 TIMESTAMP;
  n INTEGER := 0;
BEGIN
  t0 := CAST(timeofday() AS TIMESTAMP);
  WHILE CAST(timeofday() AS TIMESTAMP) < t0 + CAST(secs || ' seconds' AS INTERVAL) LOOP
    n := n + 1;
  END LOOP;
  RETURN n;
END;
END_PROC""" % PROC


def _connect(host, **kw):
    args = dict(host=host, port=int(os.environ.get("SMARTWIRE_LIVE_PORT", "5480")),
                database=os.environ.get("SMARTWIRE_LIVE_DATABASE", "SYSTEM"),
                user=os.environ["SMARTWIRE_LIVE_USER"],
                password=os.environ["SMARTWIRE_LIVE_PASSWORD"], logLevel=40)
    args.update(kw)
    return smartwire.connect(**args)


def check(host, what, ok, detail=""):
    name = "NPS %s" % HOSTS_GEN.get(host, "?")
    RESULTS.setdefault(name, [0, 0])[0 if ok else 1] += 1
    print("%s %-9s %s%s" % ("ok  " if ok else "FAIL", name, what,
                             "" if ok else "  [%s]" % (detail,)))


def ex(conn, sql):
    cur = conn.cursor()
    cur.execute(sql)
    return cur


def select42(c):
    try:
        return ex(c, "SELECT 42").fetchall() == ([42],)
    except Exception as exc:
        return "%s: %s" % (type(exc).__name__, exc)


HOSTS_GEN = {}


def run(host):
    c = _connect(host)
    HOSTS_GEN[host] = ex(c, "SELECT system_software_version FROM _v_system_info") \
        .fetchone()[0].split(".")[0].split()[-1] + ".x"
    ex(c, CREATE)
    try:
        t0 = time.monotonic()
        ex(c, "CALL %s(2)" % PROC)
        took = time.monotonic() - t0
        check(host, "the loop procedure runs about 2 s uncancelled",
              1.0 < took < 6, "%.1f s" % took)  # timeofday() has 1 s steps

        # 1. cancel() from a second thread.
        timer = threading.Timer(1.0, c.cancel)
        timer.start()
        t0 = time.monotonic()
        try:
            ex(c, "CALL %s(5)" % PROC)
            err = None
        except core.ProgrammingError as exc:
            err = str(exc)
        took = time.monotonic() - t0
        timer.join()
        check(host, "cancel() from a thread ends the call (%.1f s)" % took,
              err is not None and any(a in err for a in ACCEPTED) and took < 4,
              err)
        check(host, "after cancel(): SELECT 42 returns 42", select42(c) is True,
              select42(c))

        # 2. KeyboardInterrupt (SIGALRM after 1 s) in the main thread.
        def on_alarm(signum, frame):
            raise KeyboardInterrupt()
        old = signal.signal(signal.SIGALRM, on_alarm)
        t0 = time.monotonic()
        try:
            signal.setitimer(signal.ITIMER_REAL, 1.0)
            ex(c, "CALL %s(5)" % PROC)
            got = "no interrupt"
        except KeyboardInterrupt:
            got = "interrupt"
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, old)
        took = time.monotonic() - t0
        check(host, "KeyboardInterrupt: cancel and drain (%.1f s)" % took,
              got == "interrupt" and took < 4 and c._sock is not None,
              (got, c._sock is not None))
        check(host, "after the interrupt: SELECT 42 returns 42",
              select42(c) is True, select42(c))
        c.close()

        # 3. A socket timeout (connect timeout=1 s).
        c = _connect(host, timeout=1)
        t0 = time.monotonic()
        try:
            ex(c, "CALL %s(5)" % PROC)
            got = "no timeout"
        except socket.timeout:
            got = "timeout"
        took = time.monotonic() - t0
        check(host, "socket timeout: cancel and drain (%.1f s)" % took,
              got == "timeout" and took < 4 and c._sock is not None,
              (got, c._sock is not None))
        check(host, "after the timeout: SELECT 42 returns 42",
              select42(c) is True, select42(c))
        c.close()
        c = _connect(host)
    finally:
        try:
            ex(c, "DROP PROCEDURE %s(INTEGER)" % PROC)
        except Exception as exc:
            print("drop failed:", exc)
        c.close()


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_LIVE_HOSTS", "").split(",")
             if h.strip()]
    if not hosts:
        print("SMARTWIRE_LIVE_HOSTS is not set: nothing ran")
        return 2
    for h in hosts:
        try:
            run(h)
        except Exception as exc:
            check(h, "the run ended with an exception", False,
                  "%s: %s" % (type(exc).__name__, exc))
    failed = 0
    for h, (p, f) in RESULTS.items():
        print("%s: %d passed, %d failed" % (h, p, f))
        failed += f
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

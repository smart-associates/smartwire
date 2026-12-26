"""Live: the garbage collector frees and closes abandoned connections,
with no deadlock (issue #1181).

For each host:

1. A probe connection counts the sessions of the test user in _V_SESSION.
2. Open ABANDON connections. Each runs SELECT 1 and reads the whole
   answer, so no statement runs on it (NPS 7.2 restarts when a client
   closes under a running query). Each connection is in a reference
   cycle, so only the cyclic garbage collector can free it. Then drop
   all references: the connections are abandoned while open.
3. Set the collector threshold to 1, so that it runs at nearly every
   allocation. Start WORKERS threads. Each opens connections and runs
   their first statements in a loop. The main thread calls gc.collect()
   in a loop at the same time.
4. The process must finish. A watchdog (faulthandler) prints
   "Timeout" and all stacks, and exits, after LIMIT seconds: that is
   the deadlock.
5. Every abandoned connection must be freed (its weak reference is
   dead), every worker statement must return 1, and the session count
   must come back to the count of step 1.
6. SMARTWIRE_TEST_STREAM=1 only (never on NPS 7.2): one abandoned
   connection with an OPEN streamed result. The collector frees it;
   close() cancels the query and drains the answer, and its session ends.

No table is made.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required),
SMARTWIRE_TEST_PORT (default 5480), SMARTWIRE_TEST_STREAM.
Exit codes: 0 = pass on every host; 1 = a check failed or the watchdog
fired; 2 = no host is set.
"""
import faulthandler
import gc
import os
import sys
import threading
import time
import weakref

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

ABANDON = 50
WORKERS = 4
ROUNDS = 10        # connections for each worker
STATEMENTS = 3     # statements on each worker connection
LIMIT = 600        # seconds for one host
SESSION_WAIT = 30  # seconds for the server to end the closed sessions
# A stream of many rows: the answer stays open after the first batch.
STREAM = ("select a.name from _v_relation_column a cross join "
          "_v_relation_column b")
FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-58s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def connect(host):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"],
        database=os.environ["SMARTWIRE_TEST_DB"])


def sessions(probe):
    """The sessions of the test user from this process (CID is the
    client process id), the probe included. Other test runs of the same
    user do not change the count."""
    cur = probe.cursor()
    cur.execute("select count(*) from _v_session where username = "
                "current_user and cid = %d" % os.getpid())
    return cur.fetchall()[0][0]


def wait_sessions(probe, want):
    """Wait until the server ended the closed sessions."""
    end = time.monotonic() + SESSION_WAIT
    n = sessions(probe)
    while n != want and time.monotonic() < end:
        time.sleep(1)
        n = sessions(probe)
    return n


def abandon(host, refs, count):
    """Open count idle connections in reference cycles and keep only
    weak references to them."""
    for _ in range(count):
        c = connect(host)
        cur = c.cursor()
        cur.execute("select 1")
        cur.fetchall()
        c._issue_1181_cycle = c      # only the cyclic collector frees it
        refs.append(weakref.ref(c))
    del c, cur


def worker(host, results, errors):
    try:
        for _ in range(ROUNDS):
            c = connect(host)
            try:
                cur = c.cursor()
                for _ in range(STATEMENTS):
                    cur.execute("select 1")
                    results.append(cur.fetchall()[0][0])
            finally:
                c.close()
    except Exception as exc:     # report it on the main thread
        errors.append(repr(exc))


def run(label, host, probe):
    base = sessions(probe)
    refs = []
    # No automatic collection yet: all ABANDON connections must be open at
    # the same time before the collection starts.
    gc.disable()
    try:
        abandon(host, refs, ABANDON)
        # Count before gc.enable(): the next allocation after it collects.
        alive = sum(1 for r in refs if r() is not None)
        open_now = sessions(probe)
    finally:
        gc.enable()
    check(label, "abandoned connections are open before the collection",
          alive == ABANDON and open_now == base + ABANDON,
          "%d of %d, sessions %d -> %d" % (alive, ABANDON, base, open_now))

    results, errors = [], []
    threads = [threading.Thread(target=worker, args=(host, results, errors),
                                daemon=True) for _ in range(WORKERS)]
    old = gc.get_threshold()
    gc.set_threshold(1, 1, 1)
    start = time.monotonic()
    try:
        for t in threads:
            t.start()
        collections = 0
        while any(t.is_alive() for t in threads):
            gc.collect()
            collections += 1
        gc.collect()
    finally:
        gc.set_threshold(*old)
    for t in threads:
        t.join()
    took = time.monotonic() - start

    dead = sum(1 for r in refs if r() is None)
    check(label, "the collector freed every abandoned connection",
          dead == ABANDON, "%d of %d, %d gc.collect() calls, %.1f s"
          % (dead, ABANDON, collections, took))
    want = WORKERS * ROUNDS * STATEMENTS
    check(label, "worker statements returned 1",
          not errors and len(results) == want and set(results) == {1},
          "%d of %d, errors %s" % (len(results), want, errors[:3]))
    after = wait_sessions(probe, base)
    check(label, "the sessions of the abandoned connections ended",
          after == base, "sessions %d -> %d -> %d" % (base, open_now, after))


def run_stream(label, host, probe):
    base = sessions(probe)
    gc.disable()
    try:
        c = connect(host)
        cur = c.cursor()
        cur.fetch_size = 100
        cur.execute(STREAM)
        first = cur.fetchone()
        is_open = c._stream is not None
        ref = weakref.ref(c)
        del c, cur
    finally:
        gc.enable()
    check(label, "stream: the result is open when it is abandoned",
          first is not None and is_open)
    start = time.monotonic()
    gc.collect()
    took = time.monotonic() - start
    check(label, "stream: the collector freed the connection",
          ref() is None, "gc.collect() %.2f s" % took)
    after = wait_sessions(probe, base)
    check(label, "stream: the session ended", after == base,
          "sessions %d -> %d" % (base, after))


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SKIP: set SMARTWIRE_TEST_HOSTS")
        return 2
    for i, host in enumerate(hosts, 1):
        label = "[host %d]" % i     # no host name in the output
        faulthandler.dump_traceback_later(LIMIT, exit=True)
        probe = connect(host)
        try:
            run(label, host, probe)
            if os.environ.get("SMARTWIRE_TEST_STREAM") == "1":
                run_stream(label, host, probe)
            cur = probe.cursor()
            cur.execute("select 1")
            check(label, "the probe connection still works",
                  cur.fetchall()[0][0] == 1)
        finally:
            probe.close()
            faulthandler.cancel_dump_traceback_later()
    print("%d failed" % len(FAILS))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

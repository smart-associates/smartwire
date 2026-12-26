"""Live: the garbage collector closes abandoned connections without a
deadlock (issue #1181).

For each host:

1. Open ABANDON connections. Each runs SELECT 1 and reads the whole
   answer, so no statement runs on it (NPS 7.2 restarts when a client
   closes under a running query). Each connection is in a reference
   cycle, so only the cyclic garbage collector can free it.
   CPython's io.BufferedRWPair does not report its reader and writer
   to the collector. The socket file of the connection (#1025) is such a
   pair, and its raw stream points back to the connection (owner). The
   collector then can never free the connection: it stays open until the
   process ends. So the test sets owner to None (the state of a socket
   file that is not watched), and the collector can free it. The test
   counts the connections that the collector cannot free without that
   step (LEAK).
2. Drop all references: the connections are abandoned while open.
3. Set the collector threshold to 1, so that it runs at nearly every
   allocation. Start WORKERS threads. Each opens connections and runs
   their first statements in a loop. The main thread calls gc.collect()
   in a loop at the same time.
4. The process must finish. A watchdog (faulthandler) prints
   "Timeout" and all stacks, and exits, after LIMIT seconds: that is
   the deadlock.
5. Every abandoned connection must be collected (its weak reference is
   dead), and every worker statement must return 1.

No table is made.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required),
SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed or the watchdog
fired; 2 = no host is set.
"""
import faulthandler
import gc
import os
import sys
import threading
import weakref

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

ABANDON = 50
LEAK = 5           # connections for the LEAK count
WORKERS = 4
ROUNDS = 10        # connections for each worker
STATEMENTS = 3     # statements on each worker connection
LIMIT = 600        # seconds for one host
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


def abandon(host, refs, count=ABANDON, unlink=True):
    """Open count idle connections in reference cycles and keep only
    weak references to them."""
    for _ in range(count):
        c = connect(host)
        cur = c.cursor()
        cur.execute("select 1")
        cur.fetchall()
        c._issue_1181_cycle = c      # only the cyclic collector frees it
        if unlink:
            c._sock._watch.owner = None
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


def leak(label, host):
    """LEAK: without the unlink step the collector frees no connection
    (CPython io.BufferedRWPair). Information only: the test closes them."""
    refs = []
    abandon(host, refs, count=LEAK, unlink=False)
    gc.collect()
    kept = [r() for r in refs if r() is not None]
    print("info %s %-58s %d of %d" % (
        label, "LEAK: connections the collector cannot free", len(kept),
        len(refs)))
    for c in kept:
        c.close()


def run(label, host):
    refs = []
    # No automatic collection yet: all ABANDON connections must be open at
    # the same time before the collection starts.
    gc.disable()
    try:
        abandon(host, refs)
        # Count before gc.enable(): the next allocation after it collects.
        alive = sum(1 for r in refs if r() is not None)
    finally:
        gc.enable()
    check(label, "abandoned connections are open before the collection",
          alive == ABANDON, "%d of %d" % (alive, ABANDON))

    results, errors = [], []
    threads = [threading.Thread(target=worker, args=(host, results, errors),
                                daemon=True) for _ in range(WORKERS)]
    old = gc.get_threshold()
    gc.set_threshold(1, 1, 1)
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

    dead = sum(1 for r in refs if r() is None)
    check(label, "the collector closed every abandoned connection",
          dead == ABANDON, "%d of %d, %d gc.collect() calls"
          % (dead, ABANDON, collections))
    want = WORKERS * ROUNDS * STATEMENTS
    check(label, "worker statements returned 1",
          not errors and len(results) == want and set(results) == {1},
          "%d of %d, errors %s" % (len(results), want, errors[:3]))
    # The session still works after the collection.
    c = connect(host)
    try:
        cur = c.cursor()
        cur.execute("select 1")
        check(label, "a new connection works after the collection",
              cur.fetchall()[0][0] == 1)
    finally:
        c.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SKIP: set SMARTWIRE_TEST_HOSTS")
        return 2
    for i, host in enumerate(hosts, 1):
        label = "[host %d]" % i     # no host name in the output
        faulthandler.dump_traceback_later(LIMIT, exit=True)
        try:
            leak(label, host)
            run(label, host)
        finally:
            faulthandler.cancel_dump_traceback_later()
    print("%d failed" % len(FAILS))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

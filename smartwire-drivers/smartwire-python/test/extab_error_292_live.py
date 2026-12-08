"""Live: issue #292. A failed local-file load keeps the session.

The driver answers a load that it cannot finish with the 12-byte
EXTAB_ERROR frame. The server then answers 'x', 'e', 'E' "Transaction
rolled back by client" and 'Z', and the same session runs the next query.

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480),
SMARTWIRE_TEST_292_CASES (default "missing,refused,midfile,tx"; NPS 7.2
must run "missing" only, see issue #292). The test makes only the table
SW292_T and drops it. Every statement has a query_timeout of 30 s.
Run: python3 test/extab_error_292_live.py
Exit codes: 0 = every check passed on every host; 1 = a check failed;
2 = no host is set.
"""
import builtins
import errno
import os
import shutil
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

T = "SW292_T"
RESULTS = {}
CASES = {c.strip() for c in os.environ.get(
    "SMARTWIRE_TEST_292_CASES", "missing,refused,midfile,tx").split(",")}


def _connect(host, **extra):
    args = dict(host=host,
                port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=50)
    args.update(extra)
    return smartwire.connect(**args)


def check(host, what, ok, detail=""):
    RESULTS.setdefault(host, [0, 0])[0 if ok else 1] += 1
    print("%s %-6s %s%s" % ("ok  " if ok else "FAIL", host[:6], what,
                            "" if ok else "  [%s]" % (detail,)))


def ex(conn, sql):
    cur = conn.cursor()
    cur.query_timeout = 30
    cur.execute(sql)
    return cur


def load_sql(path, logdir):
    return ("INSERT INTO %s SELECT * FROM EXTERNAL '%s' (a INTEGER) USING "
            "(REMOTESOURCE 'python' DELIMITER '|' LOGDIR '%s')"
            % (T, path, logdir))


def failed_load(host, c, label, path, logdir, want):
    start = time.time()
    try:
        ex(c, load_sql(path, logdir))
        err = None
    except Exception as exc:
        err = exc
    took = time.time() - start
    check(host, "%s: ProgrammingError with the local reason" % label,
          isinstance(err, core.ProgrammingError) and want in str(err),
          "%s: %s" % (type(err).__name__, err))
    check(host, "%s: the error has the server text" % label,
          err is not None and "rolled back by client" in str(err), err)
    check(host, "%s: the answer came in %.1f s (< 10 s)" % (label, took),
          took < 10, took)
    try:
        n = ex(c, "SELECT COUNT(*) FROM %s" % T).fetchall()[0][0]
        kept = True
    except Exception as exc:
        n, kept = exc, False
    check(host, "%s: the same session runs the next query" % label, kept, n)
    return n


def run(host):
    base = tempfile.mkdtemp(prefix="py292_live_")
    logdir = os.path.join(base, "logs")
    os.makedirs(logdir)
    c = _connect(host)
    try:
        try:
            ex(c, "DROP TABLE %s" % T)
        except core.ProgrammingError:
            pass
        ex(c, "CREATE TABLE %s (a INTEGER) DISTRIBUTE ON (a)" % T)

        if "missing" in CASES:
            n = failed_load(host, c, "missing file",
                            os.path.join(base, "no-such.dat"), logdir,
                            "No such file")
            check(host, "missing file: no row stored", n == 0, n)

        if "refused" in CASES:
            root = os.path.join(base, "root")
            os.makedirs(root)
            outside = os.path.join(base, "outside.dat")
            with open(outside, "w") as f:
                f.write("1\n")
            r = _connect(host, local_data_dir=root)
            try:
                failed_load(host, r, "local_data_dir refusal", outside,
                            os.path.join(root), "outside")
            finally:
                r.close()

        if "midfile" in CASES:
            # A read error after the first DATA block: the first read
            # returns real data, the second raises EIO.
            big = os.path.join(base, "big.dat")
            with open(big, "w") as f:
                f.write("1\n" * (6 << 20))       # 12 MiB, > one 8 MiB block
            real_open = builtins.open
            reads = []

            class Broken:
                def __init__(self, fh):
                    self.fh = fh

                def read(self, n):
                    reads.append(n)
                    if len(reads) == 1:
                        return self.fh.read(n)
                    raise OSError(errno.EIO, "Input/output error (py292)")

                def close(self):
                    self.fh.close()

            def fake_open(name, *a, **k):
                fh = real_open(name, *a, **k)
                return Broken(fh) if name == big else fh
            builtins.open = fake_open
            try:
                n = failed_load(host, c, "read error after one block", big,
                                logdir, "Input/output error (py292)")
            finally:
                builtins.open = real_open
            check(host, "read error: one block was sent before the error",
                  len(reads) == 2, reads)
            check(host, "read error: no row stored", n == 0, n)

        if "tx" in CASES:
            t = _connect(host)
            try:
                t.autocommit = False
                ex(t, "INSERT INTO %s VALUES (5)" % T)
                try:
                    ex(t, load_sql(os.path.join(base, "no-such.dat"), logdir))
                    err = None
                except Exception as exc:
                    err = exc
                check(host, "in a transaction: the load fails",
                      isinstance(err, core.ProgrammingError), err)
                check(host, "in a transaction: the driver marks it failed",
                      t._tx_failed, t._tx_failed)
                t.rollback()
                n = ex(t, "SELECT COUNT(*) FROM %s" % T).fetchall()[0][0]
                t.commit()
                check(host, "in a transaction: rollback leaves no row",
                      n == 0, n)
            finally:
                t.close()
    finally:
        try:
            ex(c, "DROP TABLE %s" % T)
        except Exception as exc:
            print("WARN drop %s: %s" % (T, exc))
        c.close()
        shutil.rmtree(base, ignore_errors=True)


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS",
                                               "").split(",") if h.strip()]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for h in hosts:
        try:
            run(h)
        except Exception as exc:
            check(h, "run", False, "%s: %s" % (type(exc).__name__, exc))
    bad = sum(v[1] for v in RESULTS.values())
    print("extab_error_292_live: %s" % ("PASS" if not bad else
                                         "%d FAILED" % bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

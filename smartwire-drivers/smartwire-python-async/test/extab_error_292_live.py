"""Live: issues #292, #257 and #273 on the async driver.

#292: a failed local-file load sends the 12-byte EXTAB_ERROR frame. The
server answers 'x', 'e', 'E' "Transaction rolled back by client" and 'Z',
and the same session runs the next query.
#273: a connect to a wrong database shows the server's reason.
#257: the live socket has keepalive 60/15/4.

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480),
SMARTWIRE_TEST_292_CASES (default "missing,refused,midfile,tx,db,keepalive";
NPS 7.2 runs "missing,db,keepalive" only, see issue #292). The test makes
only the table SW292_AS_T and drops it. Every statement has a 30 s limit.
Run: python3 test/extab_error_292_live.py
Exit codes: 0 = every check passed on every host; 1 = a check failed;
2 = no host is set.
"""
import asyncio
import errno
import os
import shutil
import socket
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import smartwire_async as sw  # noqa: E402

T = "SW292_AS_T"
RESULTS = {}
CASES = {c.strip() for c in os.environ.get(
    "SMARTWIRE_TEST_292_CASES", "missing,refused,midfile,tx,db,keepalive").split(",")}


def _args(host, **extra):
    a = dict(host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
             database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
             user=os.environ["SMARTWIRE_TEST_USER"],
             password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    a.update(extra)
    return a


async def _connect(host, **extra):
    return await sw.connect(**_args(host, **extra))


def check(host, what, ok, detail=""):
    RESULTS.setdefault(host, [0, 0])[0 if ok else 1] += 1
    print("%s %s%s" % ("ok  " if ok else "FAIL", what,
                      "" if ok else "  [%s]" % (detail,)))


async def ex(conn, sql):
    return await asyncio.wait_for(conn.query(sql), 30)


def load_sql(path, logdir):
    return ("INSERT INTO %s SELECT * FROM EXTERNAL '%s' (a INTEGER) USING "
            "(REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '%s')" % (T, path, logdir))


async def failed_load(host, c, label, path, logdir, want):
    start = time.time()
    try:
        await ex(c, load_sql(path, logdir))
        err = None
    except sw.SmartWireError as exc:
        err = exc
    took = time.time() - start
    check(host, "%s: error with the local reason" % label, err is not None and want in str(err),
          "%s" % (err,))
    check(host, "%s: the error has the server text" % label,
          err is not None and "rolled back by client" in str(err), err)
    check(host, "%s: the answer came in %.1f s (< 10 s)" % (label, took), took < 10, took)
    try:
        n = int((await ex(c, "SELECT COUNT(*) FROM %s" % T)).rows[0][0])
        kept = True
    except Exception as exc:
        n, kept = exc, False
    check(host, "%s: the same session runs the next query" % label, kept and not c._closed, n)
    return n


async def run(host):
    base = tempfile.mkdtemp(prefix="as292_live_")
    logdir = os.path.join(base, "logs")
    os.makedirs(logdir)
    c = await _connect(host)
    try:
        try:
            await ex(c, "DROP TABLE %s" % T)
        except sw.SmartWireError:
            pass
        await ex(c, "CREATE TABLE %s (a INTEGER) DISTRIBUTE ON (a)" % T)

        if "keepalive" in CASES:
            s = c._w.get_extra_info("socket")
            got = (s.getsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE),)
            if sys.platform.startswith("linux"):
                got += tuple(s.getsockopt(socket.IPPROTO_TCP, o) for o in
                             (socket.TCP_KEEPIDLE, socket.TCP_KEEPINTVL, socket.TCP_KEEPCNT))
            check(host, "keepalive on the live socket: %s" % (got,),
                  got[0] != 0 and (len(got) == 1 or got[1:] == (60, 15, 4)), got)

        if "db" in CASES:
            try:
                await asyncio.wait_for(sw.connect(**_args(host, database="SW292_NOSUCHDB")), 30)
                err = None
            except sw.SmartWireError as exc:
                err = exc
            print("     wrong database error: %s" % (err,))
            msg = str(err or "")
            check(host, "#273: a wrong database shows the server reason",
                  "authentication failed:" in msg and msg.split("authentication failed:")[1].strip()
                  not in ("", "the server gave no reason"), msg)

        if "missing" in CASES:
            n = await failed_load(host, c, "missing file", os.path.join(base, "no-such.dat"),
                                  logdir, "No such file")
            check(host, "missing file: no row stored", n == 0, n)

        if "refused" in CASES:
            root = os.path.join(base, "root")
            os.makedirs(root)
            outside = os.path.join(base, "outside.dat")
            with open(outside, "w") as f:
                f.write("1\n")
            r = await _connect(host, local_data_dir=root)
            try:
                await failed_load(host, r, "local_data_dir refusal", outside, root, "outside")
            finally:
                await r.close()

        if "midfile" in CASES:
            big = os.path.join(base, "big.dat")
            with open(big, "w") as f:
                f.write("1\n" * (6 << 20))           # 12 MiB, more than one 8 MiB block
            real_open = open
            reads = []

            class Broken:
                def __init__(self, fh):
                    self.fh = fh

                def read(self, n=-1):
                    reads.append(n)
                    if len(reads) == 1:
                        return self.fh.read(n)
                    raise OSError(errno.EIO, "Input/output error (as292)")

                def __enter__(self):
                    return self

                def __exit__(self, *a):
                    self.fh.close()
                    return False

            def fake_open(name, *a, **k):
                fh = real_open(name, *a, **k)
                return Broken(fh) if name == big else fh
            sw.open = fake_open
            try:
                n = await failed_load(host, c, "read error after one block", big, logdir,
                                      "Input/output error (as292)")
            finally:
                del sw.open
            check(host, "read error: one block was sent before the error", len(reads) == 2, reads)
            check(host, "read error: no row stored", n == 0, n)

        if "tx" in CASES:
            t = await _connect(host)
            try:
                await t.begin()
                await ex(t, "INSERT INTO %s VALUES (5)" % T)
                try:
                    await ex(t, load_sql(os.path.join(base, "no-such.dat"), logdir))
                    err = None
                except sw.SmartWireError as exc:
                    err = exc
                check(host, "in a transaction: the load fails", err is not None, err)
                check(host, "in a transaction: the driver marks it failed",
                      t.transaction_failed, t.transaction_failed)
                await t.rollback()
                n = int((await ex(t, "SELECT COUNT(*) FROM %s" % T)).rows[0][0])
                check(host, "in a transaction: rollback leaves no row", n == 0, n)
            finally:
                await t.close()
    finally:
        try:
            await ex(c, "DROP TABLE %s" % T)
        except Exception as exc:
            print("WARN drop %s: %s" % (T, exc))
        await c.close()
        shutil.rmtree(base, ignore_errors=True)


async def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for h in hosts:
        try:
            await run(h)
        except Exception as exc:
            check(h, "run", False, "%s: %s" % (type(exc).__name__, exc))
    bad = sum(v[1] for v in RESULTS.values())
    print("extab_error_292_live: %s" % ("PASS" if not bad else "%d FAILED" % bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))

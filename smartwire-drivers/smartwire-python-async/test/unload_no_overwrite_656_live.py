"""Live: #656 an unload to a client file that exists is refused; the file
stays as it was. unload_overwrite=True replaces it.

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (required), SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import asyncio
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async  # noqa: E402

FAILS = []
OLD = "precious\n"


def check(label, what, ok, detail=""):
    print("%s %s %-44s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


async def _conn(host, **kw):
    return await smartwire_async.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], **kw)


async def run(label, host, tmp):
    t = "T656_PYA"
    path = os.path.join(tmp, "out.txt")
    unload = ("CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' "
              "DELIMITER '|') AS SELECT * FROM %s" % (path, t))
    conn = await _conn(host)
    res = await conn.query("SELECT count(*) FROM _v_table WHERE tablename='%s'" % t)
    if res.rows[0][0]:
        await conn.query("DROP TABLE " + t)
    await conn.query("CREATE TABLE %s (i int) DISTRIBUTE ON RANDOM" % t)
    try:
        await conn.query("INSERT INTO %s VALUES (1)" % t)
        with open(path, "w") as f:
            f.write(OLD)
        try:
            await conn.query(unload)
            check(label, "unload to existing file refused", False, "no error")
        except smartwire_async.SmartWireError as e:
            check(label, "unload to existing file refused",
                  path in str(e) and "unload_overwrite=True" in str(e))
        check(label, "existing file unchanged", open(path).read() == OLD)
        res = await conn.query("SELECT 42")
        check(label, "connection in step", res.rows[0][0] == 42)
        await conn.close()
        conn = await _conn(host, unload_timestamp=True)
        await conn.query(unload)
        new = [n for n in os.listdir(tmp) if n.startswith("out.txt.")]
        check(label, "unload_timestamp: new stamped file, old kept",
              len(new) == 1 and open(path).read() == OLD
              and open(os.path.join(tmp, new[0])).read().strip() == "1", new)
        os.remove(os.path.join(tmp, new[0]))
        await conn.close()
        conn = await _conn(host, unload_overwrite=True)
        await conn.query(unload)
        check(label, "unload_overwrite=True replaces the file",
              open(path).read().strip() == "1", repr(open(path).read()))
        src = os.path.join(tmp, "in.txt")
        with open(src, "w") as f:
            f.write("2\n")
        logdir = os.path.join(tmp, "logs")
        os.mkdir(logdir)
        load = ("INSERT INTO %s SELECT * FROM EXTERNAL '%s' (i int) USING "
                "(REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '%s')" % (t, src, logdir))
        await conn.query(load)
        first = sorted(os.listdir(logdir))
        snap = {n: open(os.path.join(logdir, n), "rb").read() for n in first}
        res = await conn.query(load)
        new = [n for n in sorted(os.listdir(logdir)) if n not in first]
        check(label, "second load: old logs unchanged", all(
            open(os.path.join(logdir, n), "rb").read() == snap[n] for n in first))
        check(label, "second load: new logs under .2 names, notice",
              bool(new) and all(n.endswith(".2") for n in new)
              and any(".2" in n for n in res.notices), "%s -> %s" % (first, new))
    finally:
        await conn.query("DROP TABLE " + t)
        await conn.close()


async def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h.strip()]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, host in enumerate(hosts):
        with tempfile.TemporaryDirectory() as tmp:
            await run("host%d" % (i + 1), host, tmp)
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))

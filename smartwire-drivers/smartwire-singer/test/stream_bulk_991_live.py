"""Live: #991 tap streaming, incremental bookmarks and the bulk-load target.

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Makes the tables I991_SRC,
I991_SEED, I991_DST and I991_BAD (about 2000 rows) and drops them at the
end. Exit 0 ok, 1 fail, 2 no host.
Run (from smartwire-drivers): python smartwire-singer/test/stream_bulk_991_live.py

Checks on each host:
  - the tap streams 2013 rows (tricky strings with control characters,
    NULLs, a BC date, NUMERIC, TIMESTAMP) and target-smartwire loads them with external tables
    (batch_size 500): the target table equals the source;
  - a second run of the same messages replaces the rows (key_properties),
    with no duplicates;
  - an incremental run from the STATE bookmark reads only the rows from
    the bookmark on, and the target upserts them;
  - a bad value fails the load: the run raises with no row value in the
    error, rolls back, and the target table keeps its rows;
  - a wide stream (4 free strings that share the 15000-character budget,
    50 NUMBERs and one BIGINT, BOOLEAN, DATE, TIMESTAMP and NUMERIC(12,3))
    loads: the tight field widths keep the external table below 65535
    bytes, and the extreme values of each type fit their fields;
  - no temp directory of the target is left.
"""
import asyncio
import io
import json
import os
import sys
import tempfile
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, ".."), os.path.join(HERE, "..", "..", "smartwire-python-async")]
import smartwire_async as sa  # noqa: E402
from smartwire_singer import tap, target  # noqa: E402

SRC, SEED, DST, BAD, WIDE = "I991_SRC", "I991_SEED", "I991_DST", "I991_BAD", "I991_WIDE"
TRICKY = ["NULL", "null", "", "a|b", "a\\b", "x" + chr(10) + "y", "x" + chr(13) + "z",
          "€ uro", "\\NULL", "tab" + chr(9) + "x", "bell" + chr(7), chr(1) + chr(31)]
N = len(TRICKY) + 1 + 2000  # tricky rows, the NULL row, the generated rows
FAILS = []


def creds(host):
    return dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"])


def check(label, what, ok, detail=""):
    print("%s %s %-58s %s" % ("ok  " if ok else "FAIL", label, what, "" if ok else detail))
    if not ok:
        FAILS.append((label, what))


async def sql_all(host, statements, ignore=False):
    c = await sa.connect(**creds(host))
    try:
        for q in statements:
            try:
                await c.execute(q)
            except sa.SmartWireError as e:
                if not ignore:
                    raise
                if "does not exist" not in str(e):
                    print("note %s: %s" % (q[:30], e))
    finally:
        await c.close()


async def rows_of(host, sql):
    c = await sa.connect(**creds(host), text_values=True)
    try:
        return (await c.query(sql)).rows
    finally:
        await c.close()


def lit(s):
    return "'" + s.replace("'", "''") + "'"


def setup(host):
    stmts = ["CREATE TABLE %s (id int, s nvarchar(40), n numeric(12,3), d date, ts timestamp,"
             " ok boolean) DISTRIBUTE ON RANDOM" % SRC,
             "CREATE TABLE %s (i int) DISTRIBUTE ON RANDOM" % SEED]
    stmts += ["INSERT INTO %s VALUES (%d)" % (SEED, i) for i in range(10)]
    for i, t in enumerate(TRICKY):
        stmts.append("INSERT INTO %s VALUES (%d, %s, %d.125, '2024-01-15', '2024-01-15 10:20:30.5',"
                     " true)" % (SRC, i + 1, lit(t), i))
    stmts.append("INSERT INTO %s VALUES (%d, NULL, NULL, '0044-03-15 BC', NULL, NULL)" % (SRC, len(TRICKY) + 1))
    for off in (100, 1100):
        stmts.append("INSERT INTO %s SELECT k, 'r' || k, k * 0.5, '2000-01-01'::date + k,"
                     " '2001-01-01 00:00:00'::timestamp + cast(k || ' minutes' AS interval),"
                     " mod(k, 2) = 0 FROM (SELECT a.i * 100 + b.i * 10 + c.i + %d AS k"
                     " FROM %s a, %s b, %s c) g" % (SRC, off, SEED, SEED, SEED))
    asyncio.run(sql_all(host, stmts))


def teardown(host):
    asyncio.run(sql_all(host, ["DROP TABLE %s" % t for t in (SRC, SEED, DST, BAD, WIDE)],
                         ignore=True))


def run_tap(host, stream_cfg, state=None):
    with tempfile.TemporaryDirectory() as d:
        cfg = os.path.join(d, "tap.json")
        with open(cfg, "w") as f:
            json.dump({**creds(host), "streams": [stream_cfg]}, f)
        argv = ["--config", cfg]
        if state is not None:
            st = os.path.join(d, "state.json")
            with open(st, "w") as f:
                json.dump(state, f)
            argv += ["--state", st]
        buf = io.StringIO()
        with redirect_stdout(buf):
            tap.main(argv)
    return buf.getvalue()


def run_target(host, text, batch_size=500):
    with redirect_stdout(io.StringIO()):
        asyncio.run(target._run({**creds(host), "batch_size": batch_size}, io.StringIO(text)))


def ours():
    return sorted(n for n in os.listdir(tempfile.gettempdir()) if n.startswith("smartwire_singer_"))


def run(label, host):
    teardown(host)
    setup(host)
    before = ours()
    try:
        cols = "id, s, n, d, ts, ok"
        stream = {"stream": DST, "sql": "SELECT %s FROM %s" % (cols, SRC),
                  "key_properties": ["ID"], "replication_key": "ID"}
        text = run_tap(host, stream)
        msgs = [json.loads(l) for l in text.splitlines()]
        n_rec = sum(1 for m in msgs if m["type"] == "RECORD")
        check(label, "tap streamed %d records" % N, n_rec == N, n_rec)
        state = [m for m in msgs if m["type"] == "STATE"][-1]["value"]
        check(label, "bookmark is the largest ID", state["bookmarks"][DST]["replication_key_value"]
              == "2099", state)
        run_target(host, text)
        q = "SELECT %s FROM %s ORDER BY id" % (cols, "%s")
        src = asyncio.run(rows_of(host, q % SRC))
        dst = asyncio.run(rows_of(host, q % DST))
        diff = [(a, b) for a, b in zip(src, dst) if [a[0], a[1], a[3], a[5]] != [b[0], b[1], b[3], b[5]]]
        check(label, "target equals source (ID, text, date, boolean)", len(src) == len(dst) == N
              and not diff, (len(src), len(dst), diff[:3]))
        num = [(a[0], a[2], b[2]) for a, b in zip(src, dst)
               if (a[2] is None) != (b[2] is None) or (a[2] is not None and float(a[2]) != float(b[2]))]
        check(label, "NUMERIC values equal", not num, num[:3])
        ts = [(a[0], a[4], b[4]) for a, b in zip(src, dst) if a[4] != b[4]]
        check(label, "TIMESTAMP values equal", not ts, ts[:3])
        tricky = [r[1] for r in dst[:len(TRICKY)]]
        check(label, "tricky strings unchanged ('NULL', '|', LF, control chars)", tricky == TRICKY,
              tricky)
        check(label, "NULL stays NULL, BC date kept", dst[len(TRICKY)][1] is None
              and dst[len(TRICKY)][3] == "0044-03-15 BC", dst[len(TRICKY)])

        run_target(host, text)
        n = asyncio.run(rows_of(host, "SELECT count(*), count(DISTINCT id) FROM %s" % DST))[0]
        check(label, "second run replaces rows (no duplicates)", n == [str(N), str(N)], n)

        asyncio.run(sql_all(host, [
            "UPDATE %s SET s = 'changed' WHERE id = 2099" % SRC,
            "INSERT INTO %s VALUES (3000, 'new', 1, '2024-01-01', NULL, false)" % SRC]))
        text2 = run_tap(host, stream, state)
        recs = [json.loads(l)["record"]["ID"] for l in text2.splitlines()
                if json.loads(l)["type"] == "RECORD"]
        check(label, "incremental run reads from the bookmark on (>=)", recs == [2099, 3000], recs)
        run_target(host, text2)
        got = asyncio.run(rows_of(host, "SELECT id, s FROM %s WHERE id IN (2099, 3000) ORDER BY id"
                                  % DST))
        n = asyncio.run(rows_of(host, "SELECT count(*) FROM %s" % DST))[0][0]
        check(label, "incremental upsert", got == [["2099", "changed"], ["3000", "new"]]
              and n == str(N + 1), (got, n))

        bad = "\n".join([
            json.dumps({"type": "SCHEMA", "stream": DST, "key_properties": ["ID"],
                        "schema": {"properties": {"ID": {"type": ["integer", "null"]},
                                                  "S": {"type": ["string", "null"]}}}}),
            json.dumps({"type": "RECORD", "stream": DST, "record": {"ID": 1, "S": "x"}}),
            json.dumps({"type": "RECORD", "stream": DST, "record": {"ID": "abc", "S": "y"}})])
        try:
            run_target(host, bad)
            check(label, "bad value fails the load", False, "no error")
        except RuntimeError as e:
            check(label, "bad value fails the load", "external representation" in str(e), str(e))
            check(label, "error text has no row value (#991)", "abc" not in str(e), str(e))
        n = asyncio.run(rows_of(host, "SELECT count(*) FROM %s" % DST))[0][0]
        s1 = asyncio.run(rows_of(host, "SELECT s FROM %s WHERE id = 1" % DST))
        check(label, "failed load rolled back: rows unchanged", n == str(N + 1) and s1 == [["NULL"]],
              (n, s1))
        # The wide stream (#991 review W-S1).
        props = {"s%d" % i: {"type": ["string", "null"]} for i in range(4)}
        props.update({"n%d" % i: {"type": ["number", "null"]} for i in range(50)})
        props.update({"i": {"type": ["integer", "null"]}, "b": {"type": ["boolean", "null"]},
                      "d": {"type": ["string", "null"], "format": "date"},
                      "t": {"type": ["string", "null"], "format": "date-time"},
                      "p": {"type": ["string", "number", "null"], "x-precision": 12,
                            "x-scale": 3}})
        r1 = {"s0": "x" * 3750, "s1": chr(233) * 3750, "s2": "y", "s3": None,
              "n0": "-1234567890123456789012345678.1234567890", "n1": "1E+5",
              "n2": "0.0000000001", "i": -9223372036854775808, "b": False,
              "d": "-0043-03-15", "t": "-0043-03-15T10:20:30.123456", "p": "-123456789.125"}
        r1.update({"n%d" % i: i for i in range(3, 50)})
        lines = [json.dumps({"type": "SCHEMA", "stream": WIDE, "key_properties": [],
                             "schema": {"properties": props}})]
        # The JSON numbers as JSON numbers (the target parses them exactly).
        rec = json.dumps({"type": "RECORD", "stream": WIDE, "record": r1})
        for k in ("n0", "n1", "n2", "p"):
            rec = rec.replace('"%s": "%s"' % (k, r1[k]), '"%s": %s' % (k, r1[k]))
        lines.append(rec)
        lines.append(json.dumps({"type": "RECORD", "stream": WIDE, "record": {"s2": "only"}}))
        try:
            run_target(host, "\n".join(lines))
            got = asyncio.run(rows_of(host, "SELECT length(s0), length(s1), n0, n1, n2, n49, i, b,"
                                      " d, t, p FROM %s WHERE s3 IS NULL AND s2 = 'y'" % WIDE))
            n = asyncio.run(rows_of(host, "SELECT count(*) FROM %s" % WIDE))[0][0]
            want = ["3750", "3750", "-1234567890123456789012345678.1234567890",
                    "100000.0000000000", "0.0000000001", "49.0000000000",
                    "-9223372036854775808", "false", "0044-03-15 BC",
                    "0044-03-15 10:20:30.123456 BC", "-123456789.125"]
            check(label, "wide stream loads; extreme values fit their fields",
                  n == "2" and len(got) == 1 and got[0] == want, (n, got, want))
        except Exception as e:
            check(label, "wide stream loads; extreme values fit their fields", False, repr(e))
        check(label, "no temp directory left", ours() == before, (before, ours()))
    finally:
        teardown(host)


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, host in enumerate(hosts):
        run("host%d" % (i + 1), host)
    print("%d failure(s)" % len(FAILS))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

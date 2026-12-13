"""Live: #992 incremental cursor state, streamed reads and the bulk-load
destination of the Airbyte connector.

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Makes the tables I992_SRC,
I992_SEED and I992_DST (about 2000 rows) and drops them at the end.
Exit 0 ok, 1 fail, 2 no host.
Run (from smartwire-drivers): python smartwire-airbyte/test/incremental_bulk_992_live.py

Checks on each host:
  - a full_refresh read streams 2013 rows, and write (batch_size 500, five
    bulk loads of smartwire_async) makes a table equal to the source (tricky
    strings with control characters, NULLs, a BC date, NUMERIC, TIMESTAMP);
  - an incremental read emits per-stream STATE with the last cursor; the
    next read with that STATE reads only the rows from the cursor on;
  - a bad value fails the write: rc 1, TRACE with no row value, and the
    table keeps its rows;
  - a wide stream (4 free strings that share the 15000-character budget,
    50 numbers and one integer, boolean, date, date-time and NUMERIC(12,3))
    loads: the bulk load keeps the row below the 65535 byte limit, and the
    extreme values of each type fit;
  - an incremental read with a FLOAT cursor fails with a clear TRACE;
  - no temp directory of the destination is left.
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
from smartwire_airbyte import connector as C  # noqa: E402

SRC, SEED, DST, WIDE = "I992_SRC", "I992_SEED", "I992_DST", "I992_WIDE"
LOWER = "I992_LOWER"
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
    asyncio.run(sql_all(host, ["DROP TABLE %s" % t for t in (SRC, SEED, DST, WIDE, LOWER)],
                         ignore=True))


def capture(fn, *a):
    buf = io.StringIO()
    with redirect_stdout(buf):
        rc = fn(*a)
    return rc, [json.loads(l) for l in buf.getvalue().splitlines()]


def ours():
    return sorted(n for n in os.listdir(tempfile.gettempdir()) if n.startswith("smartwire_airbyte_"))


def run(label, host):
    teardown(host)
    setup(host)
    before = ours()
    try:
        cols = "id, s, n, d, ts, ok"
        cfg = {**creds(host), "batch_size": 500,
               "streams": [{"name": DST, "sql": "SELECT %s FROM %s" % (cols, SRC),
                            "cursor_field": "ID"}]}
        rc, cat = capture(C.cmd_discover, cfg)
        stream = cat[-1]["catalog"]["streams"][0]
        check(label, "discover offers incremental", rc == 0
              and "incremental" in stream["supported_sync_modes"], stream)
        full = {"streams": [{"stream": stream, "sync_mode": "full_refresh",
                             "destination_sync_mode": "overwrite"}]}
        rc, msgs = capture(C.cmd_read, cfg, full, 1)
        recs = [m for m in msgs if m["type"] == "RECORD"]
        check(label, "full_refresh read streamed %d records" % N, rc == 0 and len(recs) == N,
              (rc, len(recs), msgs[-1:]))
        lines = "\n".join(json.dumps(m) for m in msgs)
        rc, out = capture(C.cmd_write, cfg, full, io.StringIO(lines))
        check(label, "write rc 0, STATE echoed", rc == 0 and out and out[-1]["type"] == "STATE",
              out[-3:])
        q = "SELECT %s FROM %s ORDER BY id" % (cols, "%s")
        src = asyncio.run(rows_of(host, q % SRC))
        dst = asyncio.run(rows_of(host, q % DST))
        diff = [(a, b) for a, b in zip(src, dst) if [a[0], a[1], a[3], a[5]] != [b[0], b[1], b[3], b[5]]]
        check(label, "destination equals source (ID, text, date, boolean)",
              len(src) == len(dst) == N and not diff, (len(src), len(dst), diff[:3]))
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

        inc = {"streams": [{"stream": stream, "sync_mode": "incremental", "cursor_field": ["ID"],
                            "destination_sync_mode": "append"}]}
        rc, msgs = capture(C.cmd_read, cfg, inc, 1)
        st = [m for m in msgs if m["type"] == "STATE"]
        check(label, "incremental STATE: per stream, last cursor", rc == 0 and st
              and st[-1]["state"]["stream"]["stream_state"] == {"cursor_field": ["ID"],
                                                                "cursor": "2099"}, st[-1:])
        asyncio.run(sql_all(host, [
            "UPDATE %s SET s = 'changed' WHERE id = 2099" % SRC,
            "INSERT INTO %s VALUES (3000, 'new', 1, '2024-01-01', NULL, false)" % SRC]))
        rc, msgs = capture(C.cmd_read, cfg, inc, 1, [st[-1]["state"]])
        ids = [m["record"]["data"]["ID"] for m in msgs if m["type"] == "RECORD"]
        st2 = [m for m in msgs if m["type"] == "STATE"][-1]["state"]["stream"]["stream_state"]
        check(label, "next read from the cursor on (>=)", rc == 0 and ids == [2099, 3000]
              and st2["cursor"] == "3000", (ids, st2))
        lines = "\n".join(json.dumps(m) for m in msgs)
        rc, out = capture(C.cmd_write, cfg, inc, io.StringIO(lines))
        n = asyncio.run(rows_of(host, "SELECT count(*) FROM %s" % DST))[0][0]
        check(label, "append write of the incremental rows", rc == 0 and n == str(N + 2), (rc, n, out[-1:]))

        bad = "\n".join(json.dumps({"type": "RECORD", "record": {
            "stream": DST, "data": {"ID": v, "S": "x"}, "emitted_at": 1}}) for v in (1, "abc"))
        rc, out = capture(C.cmd_write, cfg, inc, io.StringIO(bad))
        n2 = asyncio.run(rows_of(host, "SELECT count(*) FROM %s" % DST))[0][0]
        msg = out[-1]["trace"]["error"]["message"] if out and out[-1]["type"] == "TRACE" else ""
        check(label, "bad value fails the write; rows unchanged", rc == 1 and msg
              and n2 == str(N + 2), (rc, out[-1:], n2))
        check(label, "error text names the reason, not the value (#992)",
              "refused by the server" in msg and "column ID" in msg and "abc" not in json.dumps(out), msg)
        # The wide stream (#992 review W-S1).
        props = {"S%d" % i: {"type": ["null", "string"]} for i in range(4)}
        props.update({"N%d" % i: {"type": ["null", "number"]} for i in range(50)})
        props.update({"I": {"type": ["null", "integer"]}, "B": {"type": ["null", "boolean"]},
                      "D": {"type": ["null", "string"], "format": "date"},
                      "T": {"type": ["null", "string"], "format": "date-time"},
                      "P": {"type": ["null", "number"], "x-precision": 12, "x-scale": 3}})
        wcat = {"streams": [{"stream": {"name": WIDE, "json_schema": {"properties": props}},
                             "destination_sync_mode": "overwrite"}]}
        data = {"S0": "x" * 3750, "S1": chr(233) * 3750, "S2": "y", "S3": None,
                "N0": "NUM0", "N1": "NUM1", "N2": "NUM2", "I": -9223372036854775808,
                "B": False, "D": "-0043-03-15", "T": "2024-01-01T10:20:30.123456+01:00",
                "P": "NUMP"}
        data.update({"N%d" % i: i for i in range(3, 50)})
        line = json.dumps({"type": "RECORD", "record": {"stream": WIDE, "data": data,
                                                        "emitted_at": 1}})
        for k, v in (("NUM0", "-1234567890123456789012345678.1234567890"), ("NUM1", "1E+5"),
                     ("NUM2", "0.0000000001"), ("NUMP", "-123456789.125")):
            line = line.replace('"%s"' % k, v)
        line2 = json.dumps({"type": "RECORD", "record": {"stream": WIDE, "data": {"S2": "only"},
                                                         "emitted_at": 1}})
        rc, out = capture(C.cmd_write, {**creds(host)}, wcat, io.StringIO(line + "\n" + line2))
        got = asyncio.run(rows_of(host, "SELECT length(s0), length(s1), n0, n1, n2, n49, i, b,"
                                  " d, t, p FROM %s WHERE s3 IS NULL AND s2 = 'y'" % WIDE)) \
            if rc == 0 else None
        want = ["3750", "3750", "-1234567890123456789012345678.1234567890", "100000.0000000000",
                "0.0000000001", "49.0000000000", "-9223372036854775808", "false",
                "0044-03-15 BC", "2024-01-01 09:20:30.123456", "-123456789.125"]
        check(label, "wide stream loads; extreme values fit their fields",
              rc == 0 and got == [want], (rc, out[-1:], got))
        # An existing table with lower-case and mixed-case quoted columns (an
        # older version made such tables): append maps the fields to them.
        asyncio.run(sql_all(host, ['CREATE TABLE %s ("id" bigint, "Name" nvarchar(20), "d" date)'
                                   % LOWER]))
        lprops = {"ID": {"type": ["null", "integer"]}, "NAME": {"type": ["null", "string"]},
                  "D": {"type": ["null", "string"], "format": "date"}}
        lcat = {"streams": [{"stream": {"name": LOWER, "json_schema": {"properties": lprops}},
                             "destination_sync_mode": "append"}]}
        lrec = json.dumps({"type": "RECORD", "record": {"stream": LOWER, "emitted_at": 1,
                           "data": {"ID": 7, "NAME": "n7", "D": "-0043-03-15"}}})
        rc, out = capture(C.cmd_write, {**creds(host)}, lcat, io.StringIO(lrec))
        got = asyncio.run(rows_of(host, 'SELECT "id", "Name", "d" FROM %s' % LOWER)) \
            if rc == 0 else None
        check(label, "append to a lower-case column table (BC date via stage)", rc == 0
              and got == [["7", "n7", "0044-03-15 BC"]], (rc, out[-1:], got))
        lbad = {"streams": [{"stream": {"name": LOWER, "json_schema": {"properties": {
            "NOPE": {"type": ["null", "string"]}}}}, "destination_sync_mode": "append"}]}
        rc, out = capture(C.cmd_write, {**creds(host)}, lbad, io.StringIO(
            lrec.replace("ID", "NOPE")))
        check(label, "a field with no column is refused", rc == 1 and "NOPE matches no column"
              in out[-1]["trace"]["error"]["message"], out[-1:])
        # A FLOAT cursor is refused before the stream (rounded text).
        fcfg = {**creds(host), "streams": [{"name": "F", "sql": "SELECT id, CAST(id AS FLOAT8)"
                                            " AS f FROM %s" % SRC}]}
        fcat = {"streams": [{"stream": {"name": "F"}, "sync_mode": "incremental",
                             "cursor_field": ["F"]}]}
        rc, out = capture(C.cmd_read, fcfg, fcat, 1)
        msg = out[-1]["trace"]["error"]["message"] if out and out[-1]["type"] == "TRACE" else ""
        check(label, "FLOAT cursor refused with a clear TRACE", rc == 1 and "FLOAT" in msg
              and not [m for m in out if m["type"] == "RECORD"], msg)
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

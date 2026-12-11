"""Live: stream_arrow and stream_arrow_async (#990).

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Makes the tables
I990_STREAM (3000 rows) and I990_SSEED and drops them at the end.
Exit 0 ok, 1 fail, 2 no host.
Run (from smartwire-drivers): python smartwire-arrow/test/stream_990_live.py

Checks on each host:
  - stream_arrow gives batches of batch_rows rows, in the ORDER BY order,
    and read_all() equals to_arrow;
  - stream_arrow_async gives the same batches;
  - a bound parameter;
  - a reader dropped after its first batch drains (no cancel) and closes,
    and the appliance answers the next query, also when the reader is
    dropped inside a running event loop;
  - a server error in the statement raises SmartWireError.
"""
import asyncio
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, ".."),
                os.path.join(HERE, "..", "..", "smartwire-python-async")]
import smartwire_async as sa  # noqa: E402
import smartwire_arrow as na  # noqa: E402

T, SEED = "I990_STREAM", "I990_SSEED"
FAILS = []


def kw(host):
    return dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"])


def check(label, what, ok, detail=""):
    print("%s %s %-58s %s" % ("ok  " if ok else "FAIL", label, what, "" if ok else detail))
    if not ok:
        FAILS.append((label, what))


async def sql_all(host, statements, ignore=False):
    c = await sa.connect(**kw(host))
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


def setup(host):
    stmts = ["CREATE TABLE %s (id int, n numeric(10,2), d date, v varchar(20))"
             " DISTRIBUTE ON RANDOM" % T,
             "CREATE TABLE %s (i int) DISTRIBUTE ON RANDOM" % SEED]
    stmts += ["INSERT INTO %s VALUES (%d)" % (SEED, i) for i in range(10)]
    for off in (0, 1000, 2000):
        stmts.append("INSERT INTO %s SELECT k, k * 0.25, '2000-01-01'::date + k,"
                     " CASE WHEN mod(k, 7) = 0 THEN NULL ELSE 'r' || k END"
                     " FROM (SELECT a.i * 100 + b.i * 10 + c.i + %d AS k FROM %s a, %s b, %s c) g"
                     % (T, off, SEED, SEED, SEED))
    asyncio.run(sql_all(host, stmts))


def teardown(host):
    asyncio.run(sql_all(host, ["DROP TABLE %s" % t for t in (T, SEED)], ignore=True))


def alive(label, host):
    tbl = na.to_arrow(sql="SELECT 42 AS X", **kw(host))
    check(label, "the appliance answers the next query", tbl.column("X").to_pylist() == [42])


def run(label, host):
    teardown(host)
    setup(host)
    try:
        sql = "SELECT * FROM %s ORDER BY id" % T
        ref = na.to_arrow(sql=sql, **kw(host))
        reader = na.stream_arrow(sql=sql, batch_rows=700, fetch_size=250, **kw(host))
        sizes, batches = [], []
        for b in reader:
            sizes.append(b.num_rows)
            batches.append(b)
        del reader
        import pyarrow as pa
        tbl = pa.Table.from_batches(batches)
        check(label, "batches of 700 rows", sizes == [700] * 4 + [200], sizes)
        check(label, "stream equals to_arrow (3000 rows, in order)",
              tbl.num_rows == 3000 and tbl.equals(ref), (tbl.num_rows, tbl.schema, ref.schema))

        async def a():
            out = []
            async with na.stream_arrow_async(sql=sql, batch_rows=1000, **kw(host)) as s:
                async for b in s:
                    out.append(b)
            return pa.Table.from_batches(out, schema=s.schema)
        atbl = asyncio.run(a())
        check(label, "async stream equals to_arrow", atbl.equals(ref))
        p = na.stream_arrow(sql="SELECT id, v FROM %s WHERE v = ? OR id = ?" % T,
                            params=["r11", 2999], **kw(host)).read_all()
        check(label, "bound parameters", sorted(p.column("ID").to_pylist()) == [11, 2999],
              p.to_pydict())
        reader = na.stream_arrow(sql=sql, batch_rows=100, fetch_size=100, **kw(host))
        first = reader.read_next_batch()
        del reader          # drains the rest with no cancel, then closes
        check(label, "dropped reader: first batch was 100 rows", first.num_rows == 100)
        alive(label, host)
        # A reader dropped inside a running event loop: the drain runs in a
        # helper thread (the private loop cannot run in this thread).
        import threading
        holder = [na.stream_arrow(sql=sql, batch_rows=100, fetch_size=100, **kw(host))]
        holder[0].read_next_batch()

        async def drop():
            holder.clear()
        asyncio.run(drop())
        for t in threading.enumerate():
            if t.name == "smartwire_arrow-drain":
                t.join(60)
        check(label, "reader dropped inside a running loop: drain thread ended",
              not any(t.name == "smartwire_arrow-drain" for t in threading.enumerate()))
        alive(label, host)
        try:
            na.stream_arrow(sql="SELECT id / (id - id) FROM %s" % T, **kw(host)).read_all()
            check(label, "server error raises", False, "no error")
        except sa.SmartWireError as e:
            check(label, "server error raises", "divide" in str(e).lower() or "zero" in str(e).lower(),
                  str(e))
        alive(label, host)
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

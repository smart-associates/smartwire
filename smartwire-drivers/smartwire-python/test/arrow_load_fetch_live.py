"""Live: load_arrow, load_dataframe, Cursor.fetch_arrow and
Cursor.fetch_dataframe on every host (smartwire/_arrow.py).

Builds a 1000-row Arrow table of every mapped type with NULLs, loads it with
the bulk load into a new table, fetches it back, and checks that the fetched
table equals the input value by value. Then the same through pandas, a load
into an existing table, an empty table and one refusal. Every object is
named ICX_ARROW_* and dropped at the end. The loads are small (a client
close during a running statement restarts NPS 7.2; this test never closes
mid-statement).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (required), SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import datetime
import decimal
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import pandas as pd  # noqa: E402
import pyarrow as pa  # noqa: E402
import smartwire  # noqa: E402

FAILS = []
N = 1000
D = decimal.Decimal
UTC = datetime.timezone.utc


def check(label, what, ok, detail=""):
    print("%s %s %-60s %s" % ("ok  " if ok else "FAIL", label, what,
                              "" if ok else detail))
    if not ok:
        FAILS.append((label, what))


def _conn(host):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
        timeout=120)


def make_table():
    def nul(i, v, k=7):
        return None if i % k == 3 else v
    ids = list(range(N))
    base = datetime.datetime(2020, 1, 1)
    cols = {
        "id": pa.array(ids, pa.int64()),
        "i8": pa.array([nul(i, i % 256 - 128) for i in ids], pa.int8()),
        "i16": pa.array([nul(i, i * 30 - 15000) for i in ids], pa.int16()),
        "i32": pa.array([nul(i, i * 2000003 - 10**9) for i in ids],
                        pa.int32()),
        "i64": pa.array([nul(i, (i - 500) * 9007199254740993)
                         for i in ids], pa.int64()),
        "f32": pa.array([nul(i, i * 0.25 - 100) for i in ids], pa.float32()),
        "f64": pa.array([nul(i, float("inf") if i == 10 else
                          float("-inf") if i == 20 else i * 1.1e-5 - 3)
                         for i in ids], pa.float64()),
        "dec": pa.array([nul(i, D(i - 500) / D(100)) for i in ids],
                        pa.decimal128(12, 2)),
        "str": pa.array([nul(i, "r%d €Š|\\\n" % i if i % 5 == 0
                             else "row %d" % i) for i in ids], pa.string()),
        "lstr": pa.array([nul(i, "" if i % 9 == 0 else "l%d" % i)
                          for i in ids], pa.large_string()),
        "bool": pa.array([nul(i, i % 2 == 0) for i in ids], pa.bool_()),
        "dt": pa.array([nul(i, datetime.date(1990, 1, 1)
                            + datetime.timedelta(days=i * 11))
                        for i in ids], pa.date32()),
        "tm": pa.array([nul(i, datetime.time(i % 24, i % 60, i % 60, i))
                        for i in ids], pa.time64("us")),
        "ts": pa.array([nul(i, base + datetime.timedelta(
            seconds=i * 7919, microseconds=i)) for i in ids],
            pa.timestamp("us")),
        "tz": pa.array([nul(i, (base + datetime.timedelta(
            seconds=i * 31, microseconds=i * 3)).replace(tzinfo=UTC))
            for i in ids], pa.timestamp("us", tz="UTC")),
        "bin": pa.array([nul(i, bytes([i % 255 + 1, 1, 255, 92, 124]) * (i % 4))
                         for i in ids], pa.binary()),
    }
    return pa.table(cols)


def expected(tbl):
    """What the fetch must give: the input, tz-aware as naive UTC, strings
    and binaries as plain types, the decimal at precision 38."""
    out = {}
    for name in tbl.schema.names:
        col = tbl.column(name)
        if pa.types.is_timestamp(col.type) and col.type.tz:
            col = col.cast(pa.timestamp("us"))
        elif pa.types.is_large_string(col.type):
            col = col.cast(pa.string())
        elif pa.types.is_decimal(col.type):
            col = col.cast(pa.decimal128(38, col.type.scale))
        out[name] = col.to_pylist()
    return out


def run(label, host):
    conn = _conn(host)
    conn.autocommit = True
    cur = conn.cursor()
    names = ["ICX_ARROW_RT", "ICX_ARROW_DF", "ICX_ARROW_EMPTY",
             "ICX_ARROW_EXIST", "ICX_ARROW_NULL"]

    def drop():
        for n in names:
            cur.execute("DROP TABLE %s IF EXISTS" % n)
    drop()
    try:
        tbl = make_table()
        res = smartwire.load_arrow(conn, tbl, "ICX_ARROW_RT")
        check(label, "load_arrow: %d rows inserted" % N, res.inserted == N,
              repr(res))
        cur.execute("SELECT * FROM ICX_ARROW_RT ORDER BY id")
        got = cur.fetch_arrow()
        check(label, "fetch_arrow: %d rows, %d columns" % (N, len(tbl.schema)),
              got.num_rows == N and got.schema.names == [n.upper() for n in tbl.schema.names])
        want = expected(tbl)
        for name in tbl.schema.names:
            have = got.column(name.upper()).to_pylist()
            check(label, "round trip equal: %-5s %s -> %s" % (
                name, tbl.schema.field(name).type, got.schema.field(name.upper()).type),
                have == want[name],
                "first diff %r" % next(
                    ((i, a, b) for i, (a, b) in enumerate(zip(have, want[name]))
                     if a != b), None))
        cur.execute("SELECT * FROM ICX_ARROW_RT ORDER BY id")
        df = cur.fetch_dataframe()
        check(label, "fetch_dataframe: shape and exact big int64",
              df.shape == (N, len(tbl.schema))
              and df["I64"][0] == -500 * 9007199254740993
              and df["I64"].isna().sum() == tbl.column("i64").null_count)

        # existing table: the table's own types decide
        cur.execute("CREATE TABLE ICX_ARROW_EXIST (a BIGINT, b NVARCHAR(20))")
        r = smartwire.load_arrow(conn, pa.table({"a": pa.array([1, None], pa.int32()),
                                                "b": ["x", None]}),
                                 "ICX_ARROW_EXIST", create="never")
        cur.execute("SELECT a, b FROM ICX_ARROW_EXIST")
        check(label, "load into an existing table (create=never)",
              r.inserted == 2 and set(tuple(x) for x in cur.fetchall())
              == {(1, "x"), (None, None)}, repr(r))

        # a null-type column: an existing BIGINT column takes the NULLs
        cur.execute("CREATE TABLE ICX_ARROW_NULL (a BIGINT, b INTEGER)")
        r = smartwire.load_arrow(conn, pa.table({"a": pa.nulls(2),
                                                 "b": [1, 2]}),
                                 "ICX_ARROW_NULL", create="never")
        cur.execute("SELECT a, b FROM ICX_ARROW_NULL")
        check(label, "null-type column into an existing table",
              r.inserted == 2 and sorted(
                  tuple(x) for x in cur.fetchall()) == [(None, 1), (None, 2)])
        cur.execute("SELECT a FROM ICX_ARROW_NULL")
        check(label, "table type is kept (BIGINT, fetched as int64)",
              str(cur.fetch_arrow().schema.types[0]) == "int64")

        # pandas round trip
        frame = pd.DataFrame({
            "id": range(5), "n": pd.array([1, None, 3, 4, 5], dtype="Int64"),
            "f": [0.5, None, 2.5, 3.5, 4.5], "s": list("abcd") + [None],
            "t": pd.to_datetime(["2026-01-02 03:04:05.000006"] * 5)})
        smartwire.load_dataframe(conn, frame, "ICX_ARROW_DF")
        cur.execute("SELECT * FROM ICX_ARROW_DF ORDER BY id")
        back = cur.fetch_dataframe()
        check(label, "load_dataframe then fetch_dataframe equal",
              back["N"].isna().tolist() == [False, True, False, False, False]
              and back["N"].dropna().tolist() == [1, 3, 4, 5]
              and back["F"].isna().tolist() == [False, True] + [False] * 3
              and back["S"].isna().tolist() == [False] * 4 + [True]
              and back["S"].dropna().tolist() == ["a", "b", "c", "d"]
              and back["T"][0] == pd.Timestamp("2026-01-02 03:04:05.000006"),
              repr(back.to_dict("list")))

        # empty table: the table is created, no row
        e = pa.table({"i": pa.array([], pa.int32()),
                      "s": pa.array([], pa.string())})
        r = smartwire.load_arrow(conn, e, "ICX_ARROW_EMPTY")
        cur.execute("SELECT * FROM ICX_ARROW_EMPTY")
        back = cur.fetch_arrow()
        check(label, "empty table: created, zero rows, typed columns",
              r.inserted == 0 and back.num_rows == 0
              and [str(f.type) for f in back.schema] == ["int32", "string"])
        # refusal: nothing is created
        try:
            smartwire.load_arrow(conn, pa.table({"u": pa.array([1], pa.uint32())}),
                                 "ICX_ARROW_REFUSED")
            check(label, "uint32 is refused", False, "no error")
        except smartwire.ProgrammingError as exc:
            cur.execute("SELECT count(*) FROM _v_table WHERE tablename = "
                        "'ICX_ARROW_REFUSED'")
            check(label, "uint32 is refused and no table is created",
                  "unsigned" in str(exc) and cur.fetchone()[0] == 0)
    finally:
        drop()
        conn.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, host in enumerate(hosts):
        run("host%d" % (i + 1), host)
    print("FAILED: %s" % FAILS if FAILS else "all passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

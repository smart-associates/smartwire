"""Live: unload_arrow and unload_parquet (#990).

Needs SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB. Makes the tables
I990_UNLOAD, I990_SEED, I990_FLT and I990_BC (about 1000 rows in all) and
drops them at the end. Exit 0 ok, 1 fail, 2 no host.
Run (from smartwire-drivers): python smartwire-arrow/test/unload_990_live.py

Checks on each host:
  - unload_arrow gives the same schema and values as to_arrow, for every
    type: the string 'NULL', empty strings, '|', '\\', '"', LF, CR, TAB,
    the latin9 euro sign, NCHAR, CHAR(n) padding, VARBINARY, NULLs;
  - unload_parquet writes the same table;
  - a bound parameter, a trailing -- comment, a zero-row result;
  - FLOAT refused by default, read with allow_float_rounding=True;
  - a BC date raises; a top-level ORDER BY raises before any statement;
  - a failed unload raises the server error and leaves no file;
  - the connection after each case answers a query.
"""
import asyncio
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, ".."),
                os.path.join(HERE, "..", "..", "smartwire-python-async")]
import pyarrow.parquet as pq  # noqa: E402
import smartwire_async as sa  # noqa: E402
import smartwire_arrow as na  # noqa: E402

T, SEED, FLT, BC = "I990_UNLOAD", "I990_SEED", "I990_FLT", "I990_BC"
COLS = ("id int, b byteint, s smallint, big bigint, n numeric(12,3), ok boolean, d date,"
        " ts timestamp, t time, v varchar(60), nv nvarchar(20), ch char(4), nch nchar(3),"
        " vb varbinary(8), iv interval, tz timetz")
SPECIAL = [
    "1, -128, -32768, 9223372036854775807, 123456789.125, true, '2024-01-15',"
    " '2024-01-15 10:20:30.123456', '10:20:30', 'a|b\\c\"q', 'euro ' || chr(8364), 'x', 'u',"
    " x'00ff10', '1 day 02:00:00', '10:20:00+01'",
    "2, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 'NULL', 'NULL', 'NULL', NULL, NULL, NULL,"
    " '10:20:30-05:30'",
    "3, 127, 0, 0, -0.001, false, '0001-01-01', '0001-01-01 00:00:00', '00:00:00', '', '', '',"
    " '', x'', '0 seconds', '00:00:00+00'",
    "4, 0, 1, -1, 0, true, '9999-12-31', '2000-01-01 12:00:00.5', '23:59:59',"
    " 'line1' || chr(10) || 'line2' || chr(13) || 'x', 'tab' || chr(9) || 'x', 'ab', 'abc',"
    " x'0a7c5c0d22', '-1 day -02:00:00', NULL",
    "5, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '" + "€" + " \\N \\', NULL,"
    " NULL, NULL, x'4e554c4c', '3 mons 00:00:01', NULL",
    "6, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL",
    "7, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '10:20:30.5', NULL, NULL, NULL, NULL, NULL,"
    " '1 year 2 mons', NULL",
    "8, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '-2 days', NULL",
    "9, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,"
    " '1 year -1 mon 1 day 00:00:00.5', NULL",
    "10, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '-00:30:00',"
    " NULL",
    # Control characters (codes 1-31): the unload must give them unchanged.
    "11, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 'bell' || chr(7) || chr(1) || chr(31),"
    " 'esc' || chr(27), NULL, NULL, NULL, NULL, NULL",
]
FAILS = []


def kw(host, **extra):
    return dict(host=host, database=os.environ["SMARTWIRE_TEST_DB"],
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"], **extra)


def check(label, what, ok, detail=""):
    print("%s %s %-58s %s" % ("ok  " if ok else "FAIL", label, what, "" if ok else detail))
    if not ok:
        FAILS.append((label, what))


def raises(call):
    try:
        call()
    except Exception as e:  # the check names the expected type
        return e
    return None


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
    stmts = ["CREATE TABLE %s (%s) DISTRIBUTE ON RANDOM" % (T, COLS),
             "CREATE TABLE %s (i int) DISTRIBUTE ON RANDOM" % SEED]
    stmts += ["INSERT INTO %s VALUES (%s)" % (T, r) for r in SPECIAL]
    stmts += ["INSERT INTO %s VALUES (%d)" % (SEED, i) for i in range(10)]
    stmts.append(
        "INSERT INTO %s SELECT k, mod(k, 100), k, k * 1000003, k * 1.125, mod(k, 2) = 0,"
        " '2000-01-01'::date + k, '2000-01-01 00:00:00'::timestamp + k * interval '61 seconds',"
        " '12:00:00', 'row ' || k, 'nrow ' || k, cast(mod(k, 1000) AS varchar(4)), 'n', x'0a7c', NULL, NULL"
        " FROM (SELECT a.i * 100 + b.i * 10 + c.i + 100 AS k FROM %s a, %s b, %s c) g"
        % (T, SEED, SEED, SEED))
    stmts += ["CREATE TABLE %s (id int, f8 float8, f4 real) DISTRIBUTE ON RANDOM" % FLT,
              "INSERT INTO %s VALUES (1, 3.141592653589793, 1.2345678)" % FLT,
              "CREATE TABLE %s (d date) DISTRIBUTE ON RANDOM" % BC,
              "INSERT INTO %s VALUES ('0044-03-15 BC')" % BC]
    asyncio.run(sql_all(host, stmts))


def teardown(host):
    asyncio.run(sql_all(host, ["DROP TABLE %s" % t for t in (T, SEED, FLT, BC)], ignore=True))


def alive(label, host):
    tbl = na.to_arrow(sql="SELECT 42 AS X", **kw(host))
    check(label, "a new query after the case answers", tbl.column("X").to_pylist() == [42])


def run(label, host):
    teardown(host)
    setup(host)
    try:
        ref = na.to_arrow(sql="SELECT * FROM %s ORDER BY id" % T, **kw(host))
        tbl = na.unload_arrow(sql="SELECT * FROM %s;" % T, **kw(host)).sort_by("ID")
        check(label, "unload_arrow: %d rows" % tbl.num_rows, tbl.num_rows == ref.num_rows == 1000 + len(SPECIAL),
              (tbl.num_rows, ref.num_rows))
        check(label, "unload_arrow: schema equals to_arrow", tbl.schema == ref.schema,
              "\n%s\n%s" % (tbl.schema, ref.schema))
        for name in ref.column_names:
            a, b = tbl.column(name).to_pylist(), ref.column(name).to_pylist()
            diff = [(ref.column("ID")[i].as_py(), x, y) for i, (x, y) in enumerate(zip(a, b))
                    if x != y][:3]
            check(label, "column %s equals to_arrow" % name, not diff, diff)
        with tempfile.TemporaryDirectory() as out:
            dest = os.path.join(out, "i990.parquet")
            n = na.unload_parquet(dest, sql="SELECT * FROM %s" % T,
                                  parquet_options={"compression": "zstd"}, **kw(host))
            back = pq.read_table(dest).sort_by("ID")
            check(label, "unload_parquet: same table as unload_arrow",
                  n == 1000 + len(SPECIAL) and back.equals(tbl), n)
        p = na.unload_arrow(sql="SELECT id, v FROM %s WHERE v = ? OR v = ?" % T,
                            params=["NULL", 'a|b\\c"q'], **kw(host)).sort_by("ID")
        check(label, "bound parameters", p.column("ID").to_pylist() == [1, 2], p.to_pydict())
        c = na.unload_arrow(sql="SELECT id FROM %s WHERE id <= 3 -- a note" % T, **kw(host))
        check(label, "SQL with a trailing -- comment", sorted(c.column("ID").to_pylist())
              == [1, 2, 3], c.to_pydict())
        z = na.unload_arrow(sql="SELECT * FROM %s WHERE 1 = 0" % T, **kw(host))
        check(label, "zero rows: empty table, same schema", z.num_rows == 0
              and z.schema == ref.schema, z.schema)
        alive(label, host)
        e = raises(lambda: na.unload_arrow(sql="SELECT * FROM %s" % FLT, **kw(host)))
        check(label, "FLOAT refused by default", isinstance(e, ValueError)
              and "allow_float_rounding" in str(e), repr(e))
        f = na.unload_arrow(sql="SELECT * FROM %s" % FLT, allow_float_rounding=True, **kw(host))
        check(label, "FLOAT read with allow_float_rounding=True (15 and 6 digits)",
              f.column("F8").to_pylist() == [3.14159265358979]
              and abs(f.column("F4")[0].as_py() - 1.23457) < 1e-6, f.to_pydict())
        e = raises(lambda: na.unload_arrow(sql="SELECT * FROM %s" % BC, **kw(host)))
        check(label, "BC date raises and names the column", isinstance(e, ValueError)
              and "'D'" in str(e) and "BC" in str(e), repr(e))
        alive(label, host)
        e = raises(lambda: na.unload_arrow(sql="SELECT * FROM %s ORDER BY id" % T, **kw(host)))
        check(label, "top-level ORDER BY raises", isinstance(e, ValueError), repr(e))
        with tempfile.TemporaryDirectory() as root:
            e = raises(lambda: na.unload_arrow(sql="SELECT * FROM I990_MISSING",
                                               local_data_dir=root, **kw(host)))
            check(label, "failed unload raises the server error",
                  isinstance(e, sa.SmartWireError) and "I990_MISSING" in str(e).upper(), repr(e))
            check(label, "failed unload leaves no file", os.listdir(root) == [], os.listdir(root))
            n = len(na.unload_arrow(sql="SELECT id FROM %s" % T, local_data_dir=root,
                                    **kw(host)))
            check(label, "local_data_dir: unload works, directory left empty",
                  n == 1000 + len(SPECIAL) and os.listdir(root) == [], (n, os.listdir(root)))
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

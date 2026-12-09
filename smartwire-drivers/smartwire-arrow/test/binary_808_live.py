"""Live: BYTEINT is int8 and VARBINARY is binary (#808).

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (default SWTEST). Makes the table
T808_X and drops it. Exit: 0 = pass, 1 = failed, 2 = no host set.
Run (from smartwire-drivers): python3 smartwire-arrow/test/binary_808_live.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [os.path.join(HERE, ".."),
                os.path.join(HERE, "..", "..", "smartwire-python-async"),
                os.path.join(HERE, "..", "..", "smartwire-python", "driver-src")]
import pyarrow as pa  # noqa: E402
import smartwire  # noqa: E402
import smartwire_arrow as na  # noqa: E402


def run(host):
    kw = dict(host=host, database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
              user=os.environ["SMARTWIRE_TEST_USER"],
              password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    c = smartwire.connect(port=5480, logLevel=40, **kw)
    c.autocommit = True
    cur = c.cursor()
    cur.execute("drop table t808_x if exists")
    try:
        cur.execute("create table t808_x (id int, b byteint, v varbinary(10))")
        cur.execute("insert into t808_x values (1, 127, null)")
        cur.execute("insert into t808_x values (2, -128, null)")
        cur.execute("update t808_x set v = ? where id = 1", (b"\x00\xff\x10abc",))
        t = na.to_arrow(sql="select * from t808_x order by id", **kw)
        assert t.schema.field("B").type == pa.int8(), t.schema
        assert t.schema.field("V").type == pa.binary(), t.schema
        assert t.column("B").to_pylist() == [127, -128]
        assert t.column("V").to_pylist() == [b"\x00\xff\x10abc", None]
    finally:
        cur.execute("drop table t808_x if exists")
        c.close()


hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
if not hosts:
    print("no SMARTWIRE_TEST_HOSTS")
    sys.exit(2)
for i, h in enumerate(hosts, 1):
    run(h)
    print("ok   live #808 on host %d of %d" % (i, len(hosts)))

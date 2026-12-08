"""Offline regression test for #443: TIMESTAMP (OID 1184 on NPS) becomes
timestamp[us], and BC dates and timestamps are represented, not fatal.
The row text is what NPS 11.2 sends. No appliance.
Run (from smartwire-drivers): python3 smartwire-arrow/test/types_443_test.py
"""
import datetime as dt
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import pyarrow as pa  # noqa: E402
import smartwire_arrow as na  # noqa: E402

# 1. TIMESTAMP with OID 1184 and with 1114, incl. NPS text forms.
cols = [("TS", 1184), ("T2", 1114)]
rows = [["2020-02-29 12:00:00.5", "2026-12-08 23:17"], [None, None]]
t = na._to_table(cols, rows)
assert t.schema.field("TS").type == pa.timestamp("us"), t.schema
assert t.schema.field("T2").type == pa.timestamp("us"), t.schema
assert t.column("TS").to_pylist() == [dt.datetime(2020, 2, 29, 12, 0, 0, 500000), None]
assert t.column("T2").to_pylist()[0] == dt.datetime(2026, 12, 8, 23, 17)

# 2. BC values do not abort the fetch and keep their exact day count.
t = na._to_table([("DB", 1082), ("TB", 1184), ("D", 1082)],
                 [["0044-03-15 BC", "0044-03-15 12:00 BC", "0001-01-01"],
                  ["0001-12-31 BC", None, "1970-01-01"],
                  # the DBOS (table scan) form of 44 BC and 1 BC
                  ["-043-03-15", "-043-03-15 12:00:00", "0000-12-31"]])
assert t.schema.field("DB").type == pa.date32()
assert t.schema.field("TB").type == pa.timestamp("us")
days = t.column("DB").cast(pa.int32()).to_pylist()
d1 = t.column("D").cast(pa.int32()).to_pylist()
assert d1[:2] == [dt.date(1, 1, 1).toordinal() - dt.date(1970, 1, 1).toordinal(), 0]
assert d1[2] == days[1], d1   # 0000-12-31 is 1 BC Dec 31
assert days[2] == days[0], days
assert t.column("TB").cast(pa.int64()).to_pylist()[2] == t.column("TB").cast(pa.int64()).to_pylist()[0]
assert days[1] == d1[0] - 1, days   # 1 BC Dec 31 is the day before AD 1 Jan 1
# 44 BC = astronomical -43; 400-year cycles are 146097 days.
want = (dt.date(-43 + 400, 3, 15).toordinal() - 146097
        - dt.date(1970, 1, 1).toordinal())
assert days[0] == want, (days, want)
us = t.column("TB").cast(pa.int64()).to_pylist()[0]
assert us == (want * 86400 + 12 * 3600) * 1_000_000, us

# 3. An unparsable value fails loudly and names the column.
try:
    na._to_table([("BAD", 1082)], [["not-a-date"]])
except ValueError as e:
    assert "'BAD'" in str(e), e
else:
    raise AssertionError("bad date did not raise")
print("ok types_443")

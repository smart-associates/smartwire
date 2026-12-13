"""Offline regression test for #444 (target). A fake connection records the
SQL. No appliance.
Run (from smartwire-drivers): python3 smartwire-singer/test/target_444_test.py
"""
import asyncio
import io
import json
import os
import re
import sys
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async  # noqa: E402
sys.path.insert(0, HERE)
import _fake_bulk  # noqa: E402  (the target loads through smartwire_async.load.load_rows)
from _fake_bulk import LOADS  # noqa: E402

LOG = []
EXISTING = set()


class _Res:
    def __init__(self, rows, count=-1):
        self.columns, self.rows, self.update_count = [], rows, count


class _Conn:
    transaction_failed = False

    async def execute(self, sql):
        LOG.append(sql)

    async def query(self, sql):
        LOG.append(sql)
        if sql.startswith("INSERT INTO") and "SW_SINGER_STAGE" in sql:
            # The rows that the stage table gives to the target table.
            rows = LOADS[-1][1]
            LOADS.append((sql.split()[2], rows))
            return _Res([], len(rows))
        return _Res([])

    async def query_params(self, sql, params):
        LOG.append((sql, params))
        if "_v_table" in sql:
            return _Res([["1"]] if params[0].upper() in EXISTING else [])
        return _Res([])

    async def close(self):
        pass


async def _connect(**kw):
    return _Conn()


smartwire_async.connect = _connect
_fake_bulk.install()
from smartwire_singer import target  # noqa: E402


def run(lines):
    LOG.clear()
    _fake_bulk.reset()
    buf = io.StringIO()
    err = None
    with redirect_stdout(buf):
        try:
            asyncio.run(target._run({"host": "h", "database": "d", "user": "u"},
                                    io.StringIO("\n".join(lines))))
        except Exception as e:
            err = e
    return err


def schema(props, keys=(), stream="s1"):
    return json.dumps({"type": "SCHEMA", "stream": stream, "key_properties": list(keys),
                       "schema": {"properties": props}})


def rec(r, stream="s1"):
    return json.dumps({"type": "RECORD", "stream": stream, "record": r})


def creates():
    return [x for x in LOG if isinstance(x, str) and x.startswith("CREATE")]


def inserts():
    # #991: the rows that reached the target table through the load file.
    return [r for table, rows in LOADS if not table.startswith("SW_SINGER_STAGE") for r in rows]


S = {"type": ["string", "null"]}
NUM = {"type": ["string", "number", "null"]}      # what tap-smartwire sends
TS = {"type": ["string", "null"], "format": "date-time"}
D = {"type": ["string", "null"], "format": "date"}

# 5 + 11: NUMERIC and TIMESTAMP keep their types; columns are upper case.
assert run([schema({"id": {"type": ["integer", "null"]}, "n1": NUM, "ts": TS})]) is None
assert creates() == ['CREATE TABLE s1 ("ID" bigint, "N1" numeric(38,10), "TS" timestamp)'], creates()

# 6: five string columns fit in one row.
assert run([schema({f"c{i}": S for i in range(5)})]) is None
assert "nvarchar(3000)" in creates()[0] and "4000" not in creates()[0], creates()

# 7 + 4: ISO 8601 date-time and BC dates from the tap.
assert run([schema({"ts": TS, "d": D}),
            rec({"ts": "2020-02-29T12:00:00.5Z", "d": "-0043-03-15"}),
            rec({"ts": "2020-02-29T12:00:00+02:00", "d": "2020-01-01"})]) is None
assert inserts() == [["2020-02-29 12:00:00.5", "0044-03-15 BC"],
                     ["2020-02-29 10:00:00", "2020-01-01"]], inserts()

# 8: no silent loss; exact NUMERIC digits pass through.
assert run([schema({"n": NUM}), '{"type":"RECORD","stream":"s1","record":{"n":1234567890123456789012345678.1234567890}}']) is None
assert inserts()[0][0] == "1234567890123456789012345678.1234567890", inserts()
e = run([schema({"n": NUM}), rec({"n": 1.23e-12})])
assert e and "decimal places" in str(e) and "ROLLBACK" in LOG and "COMMIT" not in LOG, (e, LOG)

# 9: key_properties replace rows; an existing table is checked, not hidden.
EXISTING.add("S1")
assert run([schema({"id": {"type": ["integer"]}, "a": S}, keys=["id"]),
            rec({"id": 1, "a": "x"}), rec({"id": 1, "a": "y"})]) is None
assert not creates(), LOG
assert 'SELECT "ID", "A" FROM s1 LIMIT 0' in LOG, LOG
# #991: one load; the last record of a key wins, as with DELETE + INSERT.
dels = [x for x in LOG if isinstance(x, str) and x.startswith("DELETE")]
assert len(dels) == 1 and re.fullmatch(
    r'DELETE FROM s1 WHERE EXISTS \(SELECT 1 FROM (SW_SINGER_STAGE_\w+) WHERE \1\."ID" = s1\."ID"\)',
    dels[0]), dels
assert inserts() == [["1", "y"]], inserts()
assert LOG[-1] == "COMMIT"
EXISTING.clear()

# 10: RECORD before SCHEMA is a clear error, not a KeyError.
e = run([rec({"a": 1}, stream="nostream")])
assert isinstance(e, ValueError) and "nostream" in str(e), repr(e)

# long value: error gives the length, not the text.
e = run([schema({"a": {"type": "string", "maxLength": 5}}), rec({"a": "SECRET" * 50})])
assert e and "SECRET" not in str(e), e
print("ok target_444")

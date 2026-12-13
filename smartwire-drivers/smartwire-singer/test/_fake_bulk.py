"""A fake of the bulk load of smartwire_async for the target tests.

The target calls smartwire_async.load.load_rows (contract 7.1) for every
batch. The load itself (file format, escape rules, type rules, reject
report) has its own tests in smartwire-python-async. These tests check
the boundary: what the target hands to load_rows, and what it does with
the answer. The fake records each call and gives the rows back as text.
"""
import decimal

import smartwire_async
import smartwire_async.load

CALLS = []     # one dict for each load_rows call
LOADS = []     # (table, rows as text) for each load_rows call
MODE = {"count_off": 0, "fail": None}


def text(v):
    if v is None:
        return None
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, decimal.Decimal):
        return format(v, "f")
    return str(v)


class Result:
    def __init__(self, sent, inserted):
        self.sent, self.inserted, self.rejected = sent, inserted, sent - inserted
        self.created, self.bad_rows = False, []


async def load_rows(conn, table, rows, columns=None, schema=None,
                    create="if_missing", max_errors=0):
    CALLS.append({"table": table, "columns": columns, "schema": schema, "create": create,
                  "max_errors": max_errors, "in_tx": getattr(conn, "in_transaction", True)})
    if MODE["fail"]:
        conn._failed = True      # contract rule 18: a failed load marks the tx failed
        raise smartwire_async.SmartWireError(MODE["fail"])
    texts = [[text(v) for v in row] for row in rows]
    LOADS.append((table, texts))
    return Result(len(rows), len(rows) - MODE["count_off"])


def install():
    smartwire_async.load.load_rows = load_rows


def reset():
    CALLS.clear()
    LOADS.clear()

"""Offline: describe(), percentiles, min() and max() (issue #436).

Before the fix: describe() raised IndexError on a table of 4 rows, a one
column describe() put namedtuples in the percentile cells, min() and max()
gave NaN for a VARCHAR column that has a NULL, and the percentile query had
no ORDER BY. A stub ida_query answers the SQL from a list of rows. It returns
the rows in reverse order when the query has no ORDER BY rn, as NPS 7.2 did.
No appliance is necessary.

Run: python3 test/describe_436_test.py
"""
import os
import re
import sys

import numpy as np
import pandas as pd

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire_pyida import statistics as st  # noqa: E402

FAILURES = []


def check(label, got, expected):
    if got != expected:
        FAILURES.append("%s:\n    got      %r\n    expected %r" % (label, got, expected))


class StubDb:
    def _is_netezza_system(self):
        return True


class State:
    current_state = "T"


class Frame:
    """Columns: name -> list of values (None is NULL)."""
    internal_state = State()
    _idadb = StubDb()

    def __init__(self, cols):
        self.cols = cols
        self.columns = list(cols)
        n = len(next(iter(cols.values())))
        self.shape = (n, len(cols))

    def _get_numerical_columns(self):
        return [c for c, v in self.cols.items()
                if all(x is None or isinstance(x, (int, float)) for x in v)]

    def ida_query(self, query, silent=False, first_row_only=False, autocommit=False):
        m = re.search(r'IS NULL\) AS "T_', query)
        if m or query.startswith("SELECT * FROM (SELECT COUNT"):
            return tuple(sum(x is None for x in v) for v in self.cols.values())
        m = re.search(r'rn\s+in\(([\d,]+)\)', query)
        if m:
            col = re.search(r'ROW_NUMBER\(\) OVER\(ORDER BY "(\w+)"', query).group(1)
            vals = sorted(x for x in self.cols[col] if x is not None)
            rows = [int(x) for x in m.group(1).split(",")]
            out = [vals[r - 1] for r in rows]
            if "ORDER BY rn)" not in query:
                out.reverse()
            return pd.Series(out)
        m = re.match(r"SELECT (.*) FROM T$", query)
        funcs = re.findall(r'(COUNT|AVG|STDDEV|MIN|MAX)\(', m.group(1))
        cols = re.findall(r'"(\w+)"', m.group(1))
        res = []
        for f, c in zip(funcs, cols):
            v = [x for x in self.cols[c] if x is not None]
            res.append({"COUNT": len(v), "AVG": float(np.mean(v)) if v and not isinstance(v[0], str) else None,
                        "STDDEV": float(np.std(v)) if v and not isinstance(v[0], str) else None,
                        "MIN": min(v) if v else None, "MAX": max(v) if v else None}[f])
        if len(res) == 1:
            return pd.Series(res)
        return pd.DataFrame([res])


def test_small_table_percentiles():
    f = Frame({"ID": [1, 2, 3, 4], "X": [1.5, None, 3.0, 4.0]})
    d = st.describe(f)
    check("4 rows: shape", d.shape, (8, 2))
    check("4 rows: ID quartiles", list(d["ID"].iloc[4:7]), [1.5, 2.5, 3.5])
    check("3 rows X quartiles", list(d["X"].iloc[4:7]), [2.25, 3.0, 3.5])


def test_one_column_is_floats():
    f = Frame({"A": [1, 2, 3, 4, 5, 6, 7, 8]})
    d = st.describe(f)
    check("one column: cells are floats", {isinstance(x, float) for x in d["A"]}, {True})
    check("one column: quartiles", list(d["A"].iloc[4:7]), [2.5, 4.5, 6.5])


def test_order_by_in_query():
    seen = []
    f = Frame({"A": [1, 2, 3, 4, 5, 6, 7, 8]})
    orig = f.ida_query
    f.ida_query = lambda q, *a, **k: (seen.append(q), orig(q, *a, **k))[1]
    st._get_percentiles(f, [0.25, 0.75], ["A"])
    check("percentile query has ORDER BY rn", any("ORDER BY rn)" in q for q in seen), True)


def test_empty_column():
    f = Frame({"A": [None, None]})
    d = st._get_percentiles(f, [0.5], ["A"])
    check("all NULL gives NaN", bool(np.isnan(d["A"].iloc[0])), True)


def test_min_max_varchar_with_null():
    f = Frame({"S": ["a", "b", None, "d"], "C": ["u", "u", "v", "v"]})
    check("min", list(st.ida_min(f)), ["a", "u"])
    check("max", list(st.ida_max(f)), ["d", "v"])
    one = Frame({"S": ["a", "b", None, "d"]})
    check("min one column", list(st.ida_min(one)), ["a"])
    check("max one column", list(st.ida_max(one)), ["d"])
    allnull = Frame({"S": [None, None]})
    check("min all NULL", bool(np.isnan(st.ida_min(allnull).iloc[0])), True)


if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            try:
                fn()
            except Exception as e:  # report each test, not only the first
                FAILURES.append("%s raised %r" % (name, e))
    if FAILURES:
        print("FAIL\n" + "\n".join(FAILURES))
        sys.exit(1)
    print("ok")

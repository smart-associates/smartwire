"""Offline: a % in a column name cannot break get_state() (issue #13).

NPS accepts % in a column name. Upstream used each view as a %-format string,
so a name such as "50%" or "a%sb" raised or changed the SQL. A stub
IdaDataFrame (no appliance) carries the InternalState with real views.

Run: python3 test/percent_state_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from collections import OrderedDict  # noqa: E402
from smartwire_pyida.internals import InternalState  # noqa: E402
from smartwire_pyida.filtering import FilterQuery  # noqa: E402
from smartwire_pyida.utils import quote_identifier  # noqa: E402

FAILURES = []


def check(label, got, expected):
    if got != expected:
        FAILURES.append("%s:\n    got      %r\n    expected %r" % (label, got, expected))


def need(label, condition, text):
    if not condition:
        FAILURES.append("%s: SQL not as expected: %r" % (label, text))


class StubDb(object):
    def __init__(self, netezza=True):
        self.netezza = netezza

    def _is_netezza_system(self):
        return self.netezza


class StubIdaDataFrame(object):
    def __init__(self, columns, netezza=True, indexer=None):
        self._idadb = StubDb(netezza)
        self._name = "SCH.T"
        self.tablename = "T"
        self.columns = columns
        self.org_columns_names = columns
        self.indexer = indexer
        self.shape = (3, len(columns))


def state_for(columns, netezza=True, indexer=None):
    idadf = StubIdaDataFrame(columns, netezza, indexer)
    state = InternalState(idadf)
    state.columndict = OrderedDict((c, quote_identifier(c)) for c in columns)
    return state


NAMES = ["50%", "a%sb", "%%", "x%d", "%", "100% 'q'"]


def test_names_round_trip():
    for name in NAMES:
        q = quote_identifier(name)
        # one view: the column list
        state = state_for([name, "B"])
        state.update()
        check("select %r" % name, state.get_state(),
              "SELECT %s,\"B\" FROM SCH.T" % q)
        # two views: a filter on the column, then the column list
        state = state_for([name, "B"])
        state.update()
        state.update(FilterQuery([name], "T", "eq", "50%"))
        state.update()
        text = state.get_state()
        need("filter %r" % name, q in text and "'50%'" in text
             and text.count("SCH.T") == 1, text)
        # three views: order, then filter, then the column list
        state = state_for([name, "B"])
        state.update()
        state.order = [name]
        state.update()
        state.order = None
        state.update(FilterQuery(["B"], "T", "eq", "x"))
        state.update()
        text = state.get_state()
        need("order %r" % name,
             ("ORDER BY %s ASC" % q) in text and text.count("SCH.T") == 1, text)
        # an index on an indexer column that has a %
        state = state_for([name, "B"], indexer=name)
        state.update()
        state.index = "7%"
        state.update()
        state.update()
        text = state.get_state()
        need("index %r" % name, (q + " = '7%'") in text, text)


def test_db2_has_no_alias():
    state = state_for(["50%", "B"], netezza=False)
    state.update()
    state.update(FilterQuery(["50%"], "T", "eq", 1))
    check("no alias on db2", " as t" in state.get_state(), False)


def test_raw_innermost_view_is_kept():
    # groupby appends raw SQL (no placeholder) that holds a real %.
    state = state_for(["A"])
    raw = "SELECT AVG(\"50%\") FROM (SELECT 1) AS TEMP_GB GROUP BY \"A\""
    state._views.append(raw)
    check("raw view", state.get_state(), raw)
    state.update(FilterQuery(["A"], "T", "eq", 1))
    need("raw view under a filter", raw in state.get_state(), state.get_state())


if __name__ == "__main__":
    for test in (test_names_round_trip, test_db2_has_no_alias,
                 test_raw_innermost_view_is_kept):
        try:
            test()
        except Exception as exc:  # a crash is a failure, never a skip
            FAILURES.append("%s raised %s: %s" % (test.__name__, type(exc).__name__, exc))
    if FAILURES:
        print("FAILED (%d):" % len(FAILURES))
        for f in FAILURES:
            print(" - " + f)
        sys.exit(1)
    print("percent_state_test: all passed")

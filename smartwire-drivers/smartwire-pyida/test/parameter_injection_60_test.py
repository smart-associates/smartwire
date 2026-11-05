"""Offline regression test for #60: a comma in a scalar stored-procedure
parameter (a table name, a model name, or a column name in incolumn) or a
double quote in a key="value" parameter raises ValueError, and no CALL is
sent. Fake database object; no appliance.
Run: python3 test/parameter_injection_60_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire_pyida.base import IdaDataBase  # noqa: E402
from smartwire_pyida.utils import quote_identifier  # noqa: E402
import smartwire_pyida.statistics as st  # noqa: E402


def db():
    d = object.__new__(IdaDataBase)
    d.calls = []
    d._is_netezza_system = lambda: True
    d._prepare_and_execute = lambda call, *a, **k: d.calls.append(call)
    return d


def refused(label, **kw):
    d = db()
    try:
        d._call_stored_procedure("COVARIANCE1000MATRIX", **kw)
    except ValueError:
        assert not d.calls, label + ": CALL sent after refusal"
        print("ok   %s: refused, no CALL sent" % label)
        return
    raise AssertionError("%s: accepted: %r" % (label, d.calls))


hostile_col = quote_identifier("a,outtable=PYIDA_PROBE") + ";" + quote_identifier("b") + ";"
refused("comma in incolumn column name", intable="T", incolumn=hostile_col, outtable="O")
refused("comma in intable", intable="T,outtable=X", outtable="O")
refused("comma in table name with a space", intable='"MY T",outtable=X')
refused("comma in model", model="M,outtable=X")
refused("comma in key=\"value\" parameter", by="x,outtable=X")
refused("double quote in key=\"value\" parameter", by='x"y')

d = db()
d._call_stored_procedure("COVARIANCE1000MATRIX", intable="T",
                         incolumn=quote_identifier("A") + ";" + quote_identifier('B"C') + ";",
                         outtable="O", by="col")
assert len(d.calls) == 1 and "outtable=O" in d.calls[0], d.calls
print("ok   plain names, quoted identifiers and key=value: CALL sent (unchanged)")


class _Idadf(object):
    class internal_state:
        current_state = "T"

    def ida_query(self, q):
        raise AssertionError("query sent: " + q)


for kw in ({"id": "ID,outtable=X"}, {"train_table": "TR,x=1"}, {"test_table": "TE,x=1"}):
    args = dict(train_table="TR", test_table="TE", id="ID", fraction=0.5, seed=1)
    args.update(kw)
    try:
        st.train_test_split(_Idadf(), **args)
    except ValueError:
        continue
    raise AssertionError("train_test_split accepted %r" % kw)
print("ok   train_test_split: comma in id/traintable/testtable refused, no query sent")

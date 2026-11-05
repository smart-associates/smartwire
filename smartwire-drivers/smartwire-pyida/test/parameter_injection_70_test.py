"""Offline regression test for #70: the analytics package (ModelManager and
map_to_props), train_test_split fraction/seed and non-string scalars of
_call_stored_procedure use the shared INZA value check. A comma in a value
(or ';' or ',' in a list entry) raises ValueError and no query is sent.
Fake database objects; no appliance.
Run: python3 test/parameter_injection_70_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire_pyida.base import IdaDataBase  # noqa: E402
from smartwire_pyida.analytics.model_manager import ModelManager  # noqa: E402
from smartwire_pyida.analytics.utils import map_to_props  # noqa: E402
import smartwire_pyida.statistics as st  # noqa: E402

failures = 0


class _Empty:
    empty = True


class FakeDb:
    def __init__(self):
        self.queries = []

    def ida_query(self, q, *a, **k):
        self.queries.append(q)
        return _Empty()

    def ida_scalar_query(self, q, *a, **k):
        self.queries.append(q)
        return True

    def commit(self):
        pass


def refused(label, fn, db):
    """Pass only if fn raises ValueError and the fake database saw no query."""
    global failures
    raised = False
    try:
        fn()
    except ValueError:
        raised = True
    except Exception:  # the fake database cannot serve an accepted call
        if not db.queries:
            raise
    if raised and not db.queries:
        print("ok   %s: refused, no query sent" % label)
    else:
        failures += 1
        print("FAIL %s: not refused; queries sent: %r" % (label, [q[:70] for q in db.queries]))


def mm():
    db = FakeDb()
    m = object.__new__(ModelManager)
    m.idadb = db
    return m, db


for label, call in [
    ("model_exists", lambda m: m.model_exists("M1,model=OTHER")),
    ("drop_model", lambda m: m.drop_model("M1,model=OTHER")),
    ("copy_model name", lambda m: m.copy_model("M1,model=OTHER", "C")),
    ("copy_model copy", lambda m: m.copy_model("M1", "C,model=OTHER")),
    ("alter_model owner", lambda m: m.alter_model("M1", owner="BOB,name=X")),
    ("grant_model user list", lambda m: m.grant_model("M1", "list", user=["ALICE,privilege=drop"])),
    ("grant_model user ;", lambda m: m.grant_model("M1", "list", user=["ALICE;BOB"])),
    ("revoke_model privilege", lambda m: m.revoke_model("M1", ["drop,user=X"], user=["U"])),
]:
    m, db = mm()
    refused(label, lambda: call(m), db)

# map_to_props directly
for label, data in [("scalar comma", {"model": "M,x=1"}), ("list comma", {"user": ["a,b"]}),
                    ("list semicolon", {"user": ["a;b"]}), ("list empty item", {"user": [""]})]:
    try:
        map_to_props(data)
        failures += 1
        print("FAIL map_to_props %s: accepted" % label)
    except ValueError:
        print("ok   map_to_props %s: refused" % label)
assert map_to_props({"model": "M1", "user": ["A", "B"], "x": None}) == "model=M1,user=A;B"
print("ok   map_to_props control: model=M1,user=A;B")


class FakeFrame:
    def __init__(self):
        self._idadb = FakeDb()
        self.internal_state = type("S", (), {"current_state": "T"})()

    def ida_query(self, q):
        self._idadb.queries.append(q)

    def commit(self):
        pass


for label, kw in [("fraction", dict(fraction="0.5,outtable=X", seed=1)),
                  ("seed", dict(fraction=0.5, seed="1,outtable=X"))]:
    f = FakeFrame()
    refused("train_test_split " + label,
            lambda: st.train_test_split(f, "TR", "TE", "ID", **kw), f._idadb)


def db():
    d = object.__new__(IdaDataBase)
    d.calls = []
    d._is_netezza_system = lambda: True
    d._prepare_and_execute = lambda call, *a, **k: d.calls.append(call)
    return d


class Odd:
    def __str__(self):
        return "1,outtable=X"


d = db()
try:
    d._call_stored_procedure("KMEANS", intable="T", k=Odd())
    failures += 1
    print("FAIL non-string scalar: accepted %r" % d.calls)
except ValueError:
    if d.calls:
        failures += 1
        print("FAIL non-string scalar: CALL sent")
    else:
        print("ok   non-string scalar with a comma: refused, no CALL sent")

sys.exit(1 if failures else 0)

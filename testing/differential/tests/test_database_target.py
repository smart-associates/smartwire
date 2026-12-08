"""Offline test: setup, drop and the run report must use one database.

A fake cursor and a fake connect stand in for the appliance. The tests fail
on a code path that picks one database for create and another for drop or
report. No lab access.
"""
import importlib.util
import os
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
import compare  # noqa: E402
import swdiff_common as C  # noqa: E402

_spec = importlib.util.spec_from_file_location("swdiff_setup", os.path.join(HERE, "setup.py"))
setup_mod = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(setup_mod)


class FakeCursor:
    """Records each SQL text. Reports zero rows for every COUNT query."""

    def __init__(self):
        self.sql = []

    def execute(self, sql, params=None):
        self.sql.append(sql)

    def fetchone(self):
        return (0,)


def test_create_uses_the_system_test_database():
    system = {"name": "s", "test_database": "SWDIFF_ALT"}
    cur = FakeCursor()
    setup_mod.create_db(system, {}, cur)
    created = [q for q in cur.sql if q.startswith("CREATE DATABASE")]
    assert created == ["CREATE DATABASE SWDIFF_ALT"]
    assert C.wanted_database(system, {}) == "SWDIFF_ALT"


def test_create_and_resolve_agree_on_the_policy_database():
    cfg = {"policy": {"test_database": "SWDIFF_POLICY"}}
    system = {"name": "s"}
    cur = FakeCursor()
    setup_mod.create_db(system, cfg, cur)
    assert [q for q in cur.sql if q.startswith("CREATE DATABASE")] == ["CREATE DATABASE SWDIFF_POLICY"]
    assert C.wanted_database(system, cfg) == "SWDIFF_POLICY"


def test_fallback_is_named_in_the_note(monkeypatch):
    class Conn:
        def cursor(self):
            return FakeCursor()

        def close(self):
            pass

    monkeypatch.setattr(C, "connect", lambda system, database: Conn())
    system = {"name": "s", "database": "SWTEST", "test_database": "SMARTWIRE_DEV"}
    db, note = C.resolve_database(system, {})
    assert db == "SWTEST"
    assert "SMARTWIRE_DEV missing" in note and "using SWTEST" in note


def test_report_names_the_database_it_used():
    corpus = {"cases": []}
    rep = compare.compare(corpus, [{"driver": "d", "system": "s", "database": "SWTEST", "cases": {}}])
    assert rep[0]["database"] == "SWTEST"
    assert "SWTEST" in compare.render(rep, 0)

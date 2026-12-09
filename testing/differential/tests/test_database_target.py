"""Offline test: setup, drop and the run report must use one database.

A fake cursor and a fake connect stand in for the appliance. The tests fail
on a code path that picks one database for create and another for drop or
report. No lab access.
"""
import importlib.util
import json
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


def test_existing_database_without_tables_is_used(monkeypatch):
    """SMARTWIRE_DEV exists but holds no SWDIFF tables: setup loads it there (#693)."""

    class Cur(FakeCursor):
        def fetchone(self):
            return (1,)  # the database exists in _V_DATABASE

    class Conn:
        def cursor(self):
            return Cur()

        def close(self):
            pass

    monkeypatch.setattr(C, "connect", lambda system, database: Conn())
    system = {"name": "s", "database": "SWTEST", "test_database": "SMARTWIRE_DEV"}
    db, note = C.resolve_database(system, {})
    assert db == "SMARTWIRE_DEV"
    assert note is None


def test_existing_database_the_login_cannot_open_falls_back_and_says_why(monkeypatch):
    """A database that exists but cannot be opened must not stop the run (#693)."""

    class Cur(FakeCursor):
        def fetchone(self):
            return (1,)

    class Conn:
        def cursor(self):
            return Cur()

        def close(self):
            pass

    def fake_connect(system, database):
        if database == "SMARTWIRE_DEV":
            raise RuntimeError("permission denied for database SMARTWIRE_DEV")
        return Conn()

    monkeypatch.setattr(C, "connect", fake_connect)
    system = {"name": "s", "database": "SWTEST", "test_database": "SMARTWIRE_DEV"}
    db, note = C.resolve_database(system, {})
    assert db == "SWTEST"
    assert "SMARTWIRE_DEV" in note and "permission denied" in note and "using SWTEST" in note


def test_load_creates_the_prefixed_tables_in_the_chosen_database():
    """setup's load DDL names the run's tables, so it does not touch other runs (#693)."""
    corpus = json.load(open(os.path.join(HERE, "corpus.json"), encoding="utf-8"))
    cur = FakeCursor()
    setup_mod.load_tables(cur, C.apply_prefix(corpus, "SWDIFF_PFX123_"))
    drops = [q for q in cur.sql if q.startswith("DROP TABLE")]
    creates = [q for q in cur.sql if q.startswith("CREATE TABLE")]
    assert drops and len(drops) == len(corpus["tables"])
    assert all("SWDIFF_PFX123_" in q for q in drops + creates)
    assert len(creates) == len(corpus["tables"])

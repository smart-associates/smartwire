# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026 (#303): add_column and train_test_split
# commit only on an autocommit connection (the #232 rule).
"""Offline: no appliance. smartwire.connect is replaced by a stub that
records commit() and rollback() for each connection.

Before #303, add_column() and statistics.train_test_split() called
commit() in every mode, as upstream nzpyida 3d889d0 does (base.py
1378/1390/1412, statistics.py 825). On a manual connection that committed
the caller's earlier work, and a later rollback() undid nothing.

Run: python3 -m pytest test/manual_commit_helpers_303_test.py
"""
import os
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

import smartwire  # noqa: E402
from smartwire_pyida import base  # noqa: E402


class _Cursor(object):
    def __init__(self, con):
        self.con = con
        self.description = None
        self._rows = []

    def execute(self, query):
        self.con.sent.append(query)
        if query.strip().upper().startswith("SELECT"):
            self.description = [("C1",)]
            self._rows = [("UPPERCASE",)]
        else:
            self.description = None
            self._rows = []

    def fetchone(self):
        return self._rows.pop(0) if self._rows else None

    def fetchall(self):
        rows, self._rows = self._rows, []
        return rows

    def close(self):
        pass


class _Con(object):
    def __init__(self):
        self.autocommit = True  # the smartwire default
        self.sent = []
        self.commits = 0
        self.rollbacks = 0

    def cursor(self):
        return _Cursor(self)

    def commit(self):
        self.commits += 1

    def rollback(self):
        self.rollbacks += 1

    def close(self):
        pass


def _fake_connect(host='', port=5480, database='', user='', password='',
                  securityLevel=0, logLevel=0):
    return _Con()


@pytest.fixture(autouse=True)
def _stub_driver(monkeypatch):
    monkeypatch.setattr(smartwire, "connect", _fake_connect)
    monkeypatch.delenv("AUTOCOMMIT", raising=False)
    monkeypatch.setattr(base.IdaDataBase, "_check_connection", lambda self: None)


def _open(autocommit):
    db = base.IdaDataBase({"host": "h", "database": "d", "user": "u",
                           "password": "p"}, autocommit=autocommit)
    db._con.commits = db._con.rollbacks = 0  # count from here
    return db


from smartwire_pyida import statistics  # noqa: E402


class _Df(object):
    """The parts of an IdaDataFrame that the two helpers read."""
    def __init__(self, db):
        self._idadb = db
        self._name = "T303"
        self.columns = ["A"]
        self.internal_state = type("S", (), {"current_state": "T303"})()
        self.reset = 0

    def _reset_attributes(self, names):
        self.reset += 1

    def ida_query(self, query, **kw):
        return self._idadb.ida_query(query, **kw)

    def commit(self):
        self._idadb.commit()


def test_add_column_refuses_a_manual_connection_before_anything_is_sent():
    db = _open(autocommit=False)
    df = _Df(db)
    sent_before = list(db._con.sent)
    with pytest.raises(base.IdaDataBaseError, match="autocommit connection"):
        db.add_column(df, colname="NEWC")
    assert db._con.commits == 0, "add_column() committed a manual connection"
    assert db._con.sent == sent_before, "add_column() sent a statement"


def test_add_column_commits_an_autocommit_connection():
    db = _open(autocommit=True)
    df = _Df(db)
    db.add_column(df, colname="NEWC")
    sent = " ".join(db._con.sent)
    assert "ALTER TABLE T303" in sent and "UPDATE T303" in sent
    # NPS has RANDOM(); the Db2 function RAND() failed on every NPS. NPS
    # rounds into an INTEGER column, so FLOOR keeps the values in 1..ncat.
    assert "FLOOR(RANDOM() * 10) + 1" in sent
    assert db._con.commits >= 1
    assert df.reset == 1


@pytest.mark.parametrize("autocommit", [False, True])
def test_train_test_split_commits_only_an_autocommit_connection(autocommit):
    db = _open(autocommit=autocommit)
    df = _Df(db)
    statistics.train_test_split(df, "TRAIN303", "TEST303", "ID", 0.5, 1)
    assert any("SPLIT_DATA" in q for q in db._con.sent)
    if autocommit:
        assert db._con.commits >= 1
    else:
        assert db._con.commits == 0, "train_test_split() committed a manual connection"


@pytest.mark.parametrize("bad", ["x", 0, -1, 2.5, True, None])
def test_add_column_checks_ncat_before_anything_is_sent(bad):
    db = _open(autocommit=True)
    df = _Df(db)
    sent_before = list(db._con.sent)
    with pytest.raises(ValueError, match="ncat"):
        db.add_column(df, colname="NEWC", ncat=bad)
    assert db._con.sent == sent_before

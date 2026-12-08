# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026 (#232): the autocommit mode belongs to each
# IdaDataBase, not to the process.
"""Offline: no appliance. smartwire.connect is replaced by a stub that
records commit() and rollback() for each connection.

Before #232, IdaDataBase.__init__ wrote the process-wide environment
variable AUTOCOMMIT, and _autocommit() and close() read it. So the LAST
IdaDataBase that a program opened decided the commit for all of them.

Run: python3 -m pytest test/autocommit_per_connection_232_test.py

The live proof against NPS 7.2 and 11.2 is test/live_232.py.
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


def test_a_later_autocommit_connection_does_not_commit_a_manual_one():
    a = _open(autocommit=False)
    b = _open(autocommit=True)
    # as_idadataframe() and every ida_query(..., autocommit=True) call this.
    a._autocommit()
    assert a._con.commits == 0, "the manual connection A was committed"
    b._autocommit()
    assert b._con.commits == 1


def test_a_later_manual_connection_does_not_stop_the_commit_of_an_autocommit_one():
    x = _open(autocommit=True)
    m = _open(autocommit=False)
    x._autocommit()
    assert x._con.commits == 1, "the autocommit connection X was not committed"
    m._autocommit()
    assert m._con.commits == 0


def test_ida_query_entry_point_follows_its_own_connection():
    a = _open(autocommit=False)
    b = _open(autocommit=True)
    a.ida_query("INSERT INTO T VALUES (1)", autocommit=True)
    assert a._con.commits == 0
    b.ida_query("INSERT INTO T VALUES (1)", autocommit=True)
    assert b._con.commits == 1


def test_close_follows_its_own_connection():
    a = _open(autocommit=False)
    b = _open(autocommit=True)
    con_a, con_b = a._con, b._con
    a.close()
    assert (con_a.commits, con_a.rollbacks) == (0, 1), "close() committed A"
    m = _open(autocommit=False)
    b.close()
    assert (con_b.commits, con_b.rollbacks) == (1, 0), "close() did not commit B"
    m.close()


@pytest.mark.parametrize("before", [None, "True", "False", "other"])
def test_the_driver_never_writes_the_environment_variable(monkeypatch, before):
    if before is not None:
        monkeypatch.setenv("AUTOCOMMIT", before)
    _open(autocommit=True)
    _open(autocommit=False)
    assert os.environ.get("AUTOCOMMIT") == before


@pytest.mark.parametrize("env", [None, "True", "False"])
@pytest.mark.parametrize("mode", [True, False])
def test_a_user_set_environment_variable_does_not_change_a_connection(monkeypatch, env, mode):
    # The variable is set AFTER the connections open, to the OPPOSITE of the
    # mode of the connection under test, so the last open cannot overwrite it.
    if env is not None:
        monkeypatch.setenv("AUTOCOMMIT", env)
    db = _open(autocommit=mode)
    other = _open(autocommit=mode)
    monkeypatch.setenv("AUTOCOMMIT", "False" if mode else "True")
    db._autocommit()
    assert db._con.commits == (1 if mode else 0)
    con = other._con
    other.close()
    assert (con.commits, con.rollbacks) == ((1, 0) if mode else (0, 1))


def test_set_autocommit_warns_that_it_has_no_effect(monkeypatch, caplog):
    import logging
    from smartwire_pyida import utils
    text = ("set_autocommit has no effect on an open or new IdaDataBase; "
            "pass autocommit= to the constructor")
    db = _open(autocommit=False)
    for value in (True, False):
        caplog.clear()
        with caplog.at_level(logging.WARNING):
            with pytest.warns(DeprecationWarning, match="set_autocommit has no effect"):
                utils.set_autocommit(value)
        assert any(r.levelno == logging.WARNING and text in r.getMessage()
                   for r in caplog.records), caplog.text
    # The call still does not change the open manual connection.
    db._autocommit()
    assert db._con.commits == 0
    with pytest.raises(ValueError):
        utils.set_autocommit("yes")

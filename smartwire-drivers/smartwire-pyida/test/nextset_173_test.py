# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026 (#173): multi-statement SQL gives one result
# set per statement (smartwire-python #154); pyida returns the last set that
# has a description.
"""Offline: no appliance. The cursor is a stub with PEP 249 nextset().

Run: python3 -m pytest test/nextset_173_test.py

The live proof against NPS 7.2 and 11.2 is test/live_173.py.
"""
import os
import sys

import pandas as pd
import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

from smartwire_pyida import base


class _NoResultSet(Exception):
    pass


def _parse(stmt):
    """'SELECT 5 AS X' -> ([('X',)], [(5,)]); other statements -> no set."""
    words = stmt.split()
    if words and words[0].upper() == "SELECT":
        name = words[3] if len(words) > 3 else "?COLUMN?"
        return [(name,)], [(int(words[1]),)]
    return None, []


class _Cursor(object):
    """One result set per statement, as smartwire-python with #154."""

    def __init__(self, con, with_nextset):
        self.con = con
        self._sets = []
        self.description = None
        self._rows = []
        if not with_nextset:
            self.nextset = None

    def execute(self, query):
        self.con.sent.append(query)
        sets = [_parse(s) for s in query.split(";") if s.strip()]
        (self.description, rows), self._sets = sets[0], sets[1:]
        self._rows = list(rows)

    def nextset(self):  # noqa: F811 (replaced by None for an old driver)
        if not self._sets:
            return None
        self.description, rows = self._sets.pop(0)
        self._rows = list(rows)
        return True

    def fetchone(self):
        if self.description is None:
            raise _NoResultSet("no result set")
        return self._rows.pop(0) if self._rows else None

    def fetchall(self):
        if self.description is None:
            raise _NoResultSet("no result set")
        rows, self._rows = self._rows, []
        return rows

    def close(self):
        pass


class _Con(object):
    autocommit = True

    def __init__(self, with_nextset=True):
        self.sent = []
        self.with_nextset = with_nextset

    def cursor(self):
        return _Cursor(self, self.with_nextset)


def _db(with_nextset=True):
    db = object.__new__(base.IdaDataBase)
    db._con = _Con(with_nextset)
    db._con_type = "nzpy"
    db._database_system = "netezza"
    db._autocommit_setting = True
    db._check_connection = lambda: None
    return db


def _values(r):
    assert isinstance(r, pd.Series), r
    return r.name, list(r)


def test_set_then_select_returns_the_select():
    # Regression with #154: the first set (SET) has no rows, so pyida
    # returned None.
    assert _values(_db().ida_query("SET X = 1; SELECT 5 AS A")) == ("A", [5])


def test_insert_then_select_returns_the_select():
    assert _values(_db().ida_query("INSERT INTO T VALUES (1); SELECT 6 AS B")) == ("B", [6])


def test_two_selects_return_the_last():
    assert _values(_db().ida_query("SELECT 1 AS X; SELECT 2 AS Y")) == ("Y", [2])


def test_one_select():
    assert _values(_db().ida_query("SELECT 3 AS C")) == ("C", [3])


def test_select_then_insert_returns_the_select():
    # The last set WITH a description is the SELECT.
    assert _values(_db().ida_query("SELECT 4 AS D; INSERT INTO T VALUES (1)")) == ("D", [4])


def test_no_set_with_a_description_returns_none():
    assert _db().ida_query("INSERT INTO T VALUES (1); INSERT INTO T VALUES (2)") is None


def test_first_row_only_reads_the_last_set():
    assert _db().ida_query("SET X = 1; SELECT 8 AS E; SELECT 9 AS F",
                           first_row_only=True) == (9,)


@pytest.mark.parametrize("query,want", [("SET X = 1; SELECT 7 AS A", 7),
                                        ("INSERT INTO T VALUES (1); SELECT 6", 6),
                                        ("SELECT 1; SELECT 2", 2),
                                        ("SELECT 3", 3)])
def test_scalar_query_reads_the_last_set(query, want):
    assert _db().ida_scalar_query(query) == want


def test_a_driver_without_nextset_still_works():
    # smartwire-python before #154 and jaydebeapi have no nextset().
    db = _db(with_nextset=False)
    assert _values(db.ida_query("SELECT 3 AS C")) == ("C", [3])
    assert db.ida_scalar_query("SELECT 4") == 4

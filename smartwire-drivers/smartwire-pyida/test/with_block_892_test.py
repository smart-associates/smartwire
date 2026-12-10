# -*- coding: utf-8 -*-
# Smart Associates Limited, 2026 (#892): IdaDataBase works in a with-block.
"""Offline: no appliance. smartwire.connect is replaced by a stub.

Before #892, __exit__(self) took no arguments, as upstream nzpyida 3d889d0
does (base.py 1779). Python calls __exit__(exc_type, exc, tb), so every
with-block raised TypeError on exit, hid the real error and skipped close().

Run: python3 -m pytest test/with_block_892_test.py
"""
import os
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))

import smartwire  # noqa: E402
from smartwire_pyida import base  # noqa: E402


class _Cursor(object):
    def __init__(self):
        self.description = [("C1",)]
        self._rows = [("UPPERCASE",)]

    def execute(self, query):
        pass

    def fetchone(self):
        return self._rows.pop(0) if self._rows else None

    def fetchall(self):
        rows, self._rows = self._rows, []
        return rows

    def close(self):
        pass


class _Con(object):
    def __init__(self):
        self.autocommit = True
        self.closed = 0
        self.fail_close = False

    def cursor(self):
        return _Cursor()

    def commit(self):
        pass

    def rollback(self):
        pass

    def close(self):
        self.closed += 1
        if self.fail_close:
            raise RuntimeError("driver close failed")


def _fake_connect(host='', port=5480, database='', user='', password='',
                  securityLevel=0, logLevel=0):
    return _Con()


@pytest.fixture(autouse=True)
def _stub_driver(monkeypatch):
    monkeypatch.setattr(smartwire, "connect", _fake_connect)
    monkeypatch.delenv("AUTOCOMMIT", raising=False)
    monkeypatch.setattr(base.IdaDataBase, "_check_connection", lambda self: None)


def _open():
    return base.IdaDataBase({"host": "h", "database": "d", "user": "u",
                             "password": "p"})


def test_with_block_exits_cleanly_and_closes():
    with _open() as db:
        con = db._con
        assert con.closed == 0
    assert con.closed == 1


def test_exception_in_block_propagates_unchanged_and_closes():
    boom = ValueError("from the block")
    with pytest.raises(ValueError) as info:
        with _open() as db:
            con = db._con
            raise boom
    assert info.value is boom
    assert con.closed == 1


def test_failed_close_does_not_hide_the_error_of_the_block():
    boom = ValueError("from the block")
    with pytest.raises(ValueError) as info:
        with _open() as db:
            db._con.fail_close = True
            raise boom
    assert info.value is boom


def test_exit_returns_false():
    db = _open()
    assert db.__exit__(None, None, None) is False
    db = _open()
    assert db.__exit__(KeyError, KeyError("k"), None) is False

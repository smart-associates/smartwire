"""Offline: a failed commit keeps the server error that caused it (#806).

pandas to_sql runs its statements in one transaction and commits it at the
end. When a statement failed, the driver commit() raised
TransactionRolledBackError, and the user lost the server reason. The dialect
now chains the first server error of the transaction to that exception and
puts its text in the message.
Run: python3 test/commit_error_806_test.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import transactions_157_driver_test as base  # noqa: E402
from transactions_157_driver_test import (  # noqa: E402
    Store, _engine, _raw, core, sa_exc)


def test_commit_error_names_the_server_reason():
    st = Store()
    eng = _engine(st)
    try:
        with eng.begin() as c:
            c.exec_driver_sql("INSERT INTO t VALUES (1)")
            try:
                c.exec_driver_sql("SELECT 1/0")
            except sa_exc.ProgrammingError:
                pass  # the caller swallows it, as pandas does
    except sa_exc.DBAPIError as e:
        assert isinstance(e.orig, core.TransactionRolledBackError), e.orig
        assert "Divide by 0" in str(e), str(e)
        cause = e.orig.__cause__
        assert cause is not None and "Divide by 0" in str(cause), cause
    else:
        raise AssertionError("commit of a failed transaction raised nothing")
    assert st.committed == [], st.committed
    print("ok   failed commit: server reason in the message and __cause__")


def test_error_does_not_leak_into_next_transaction():
    st = Store()
    eng = _engine(st)
    with eng.connect() as c:
        raw = _raw(c)
        try:
            c.exec_driver_sql("SELECT 1/0")
        except sa_exc.ProgrammingError:
            pass
        c.rollback()
        assert getattr(raw, "_sw_first_error", None) is None
        c.exec_driver_sql("INSERT INTO t VALUES (5)")
        c.commit()
    assert st.committed == [5], st.committed
    print("ok   a rollback clears the remembered error")


if __name__ == "__main__":
    for t in (test_commit_error_names_the_server_reason,
              test_error_does_not_leak_into_next_transaction):
        t()
    print("all commit-error tests passed")

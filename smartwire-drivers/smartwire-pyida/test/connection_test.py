"""Offline: argument errors, ODBC error messages and the ODBC reconnect.

There is no ODBC driver in the test environment, so a fake pyodbc module
records what smartwire_pyida asks of it. The smartwire path of reconnect() has a
live test (step reconnect of test/live_e2e.py).

No appliance is necessary. Run: python3 test/connection_test.py
"""
import os
import sys
import types

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire_pyida.base import IdaDataBase  # noqa: E402
from smartwire_pyida.exceptions import IdaDataBaseError  # noqa: E402

FAILURES = []


class PyodbcError(Exception):
    """As pyodbc raises it: args = (SQLSTATE, message), and no .value."""


def test_wrong_argument_type_is_a_type_error():
    # Upstream: "%," in the message raised ValueError (unsupported format
    # character) in the place of the TypeError.
    try:
        IdaDataBase(dsn=123)
    except TypeError as exc:
        if "dsn" not in str(exc):
            FAILURES.append("TypeError without the argument name: %s" % exc)
    except Exception as exc:
        FAILURES.append("wrong argument type: %s: %s"
                        % (type(exc).__name__, exc))
    else:
        FAILURES.append("wrong argument type: no error")


def _odbc_database():
    db = object.__new__(IdaDataBase)
    db._con_type = "odbc"
    db._database_system = "netezza"
    db._upper_cased = True
    db._connection_string = "DSN=X; UID=u; PWD=p;LONGDATACOMPAT=1;"
    db._autocommit_setting = False
    return db


class BrokenConnection(object):
    def cursor(self):
        raise PyodbcError("08S01", "Communication link failure")


def test_odbc_error_message_is_reported():
    # Upstream read e.value[-1]: a pyodbc error has no .value, so the
    # handler raised AttributeError and hid the real message.
    db = _odbc_database()
    db._con = BrokenConnection()
    try:
        db._check_connection()
    except IdaDataBaseError as exc:
        if "Communication link failure" not in str(exc):
            FAILURES.append("_check_connection message: %s" % exc)
    except Exception as exc:
        FAILURES.append("_check_connection: %s: %s"
                        % (type(exc).__name__, exc))

    class Frame(object):
        _name = "ADMIN.T"

    db.is_table = lambda name: True

    def refuse(query, *args, **kwargs):
        raise PyodbcError("42S02", "relation does not exist")

    db._prepare_and_execute = refuse
    try:
        db.rename(Frame(), "NEWNAME")
    except NameError as exc:
        if "relation does not exist" not in str(exc):
            FAILURES.append("rename message: %s" % exc)
    except Exception as exc:
        FAILURES.append("rename: %s: %s" % (type(exc).__name__, exc))


def test_odbc_reconnect_keeps_autocommit_and_utf8():
    calls = []

    class Connection(object):
        def setdecoding(self, kind, encoding):
            calls.append(("setdecoding", kind, encoding))

        def setencoding(self, encoding):
            calls.append(("setencoding", encoding))

    fake = types.ModuleType("pyodbc")
    fake.SQL_CHAR, fake.SQL_WCHAR = 1, -8

    def connect(connection_string, **kwargs):
        calls.append(("connect", kwargs))
        return Connection()

    fake.connect = connect
    saved = sys.modules.get("pyodbc")
    sys.modules["pyodbc"] = fake
    try:
        db = _odbc_database()
        db._con = BrokenConnection()
        db.reconnect()
    finally:
        if saved is None:
            del sys.modules["pyodbc"]
        else:
            sys.modules["pyodbc"] = saved
    expected = [("connect", {"autocommit": False}),
                ("setdecoding", 1, "utf-8"), ("setdecoding", -8, "utf-8"),
                ("setencoding", "utf-8")]
    if calls != expected:
        FAILURES.append("ODBC reconnect: %r, expected %r" % (calls, expected))


def main():
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for test in tests:
        test()
    print("%d tests" % len(tests))
    if FAILURES:
        print("FAIL\n  " + "\n  ".join(FAILURES))
        return 1
    print("connection_test: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())

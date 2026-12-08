"""Offline: the ODBC constructor detects Netezza without a catalog right (#437).

Before the fix the probe was "select count(*) from _V_OBJECT". A user with no
right on _V_OBJECT got "Permission denied on _T_OBJECT", then the Db2 probe
failed too, and the constructor raised. The stub model: _V_OBJECT is refused,
_v_dual answers on Netezza, SYSIBM.SYSDUMMY1 answers on Db2 only.
No appliance and no ODBC driver are necessary.

Run: python3 test/odbc_probe_437_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
from smartwire_pyida import base  # noqa: E402
from smartwire_pyida.exceptions import IdaDataBaseError  # noqa: E402

FAILURES = []


def check(label, got, expected):
    if got != expected:
        FAILURES.append("%s:\n    got      %r\n    expected %r" % (label, got, expected))


class FakeCon(object):
    autocommit = True

    def close(self):
        pass


def make(system):
    seen = []

    class Db(base.IdaDataBase):
        def _connect_odbc(self):
            return FakeCon()

        def ida_query(self, query, *a, **k):
            seen.append(query)
            q = query.lower()
            if "_v_object" in q:
                raise RuntimeError("Permission denied on _T_OBJECT")
            if "_v_dual" in q:
                if system == "netezza":
                    return 1
                raise RuntimeError("relation _v_dual does not exist")
            if "sysdummy1" in q:
                if system == "db2":
                    return 1
                raise RuntimeError("relation sysdummy1 does not exist")
            raise RuntimeError("unexpected query " + query)

        def ida_scalar_query(self, query, *a, **k):
            return "SWTEST" if "CATALOG" in query else "UPPERCASE"

    return Db, seen


def open_db(system):
    Db, seen = make(system)
    try:
        db = Db("DSN_X", "user", "pw")
    except Exception as e:  # report, do not abort the other cases
        return None, seen, e
    return db, seen, None


def test_netezza_without_catalog_right():
    db, seen, err = open_db("netezza")
    check("netezza user without _V_OBJECT right connects", err, None)
    if db is not None:
        check("system", db._database_system, "netezza")
        check("probe does not read _V_OBJECT", any("_v_object" in q.lower() for q in seen), False)


def test_db2_still_detected():
    db, seen, err = open_db("db2")
    check("db2 connects", err, None)
    if db is not None:
        check("db2 system", db._database_system, "db2")


def test_neither_raises():
    db, seen, err = open_db("other")
    check("unknown system raises IdaDataBaseError", isinstance(err, IdaDataBaseError), True)


if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            try:
                fn()
            except Exception as e:
                FAILURES.append("%s raised %r" % (name, e))
    if FAILURES:
        print("FAIL\n" + "\n".join(FAILURES))
        sys.exit(1)
    print("ok")

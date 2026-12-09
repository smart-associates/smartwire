"""Offline: __all__ names and the PEP 249 type objects (#614).

Before the fix, `from smartwire import *` raised TypeError: __all__ listed
the objects, not their names. STRING, NUMBER and DATETIME were single type
codes, so an INT, DOUBLE, CHAR or TIMESTAMP column (1184) matched no group,
and BINARY was the class bytes, which equals no type code. The codes below
are the description type codes of NPS 7.2 and NPS 11.2 (measured live,
2026-12-09, the same on both).
Run: python3 test/type_objects_614_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def check(what, ok, detail=""):
    print("%s %-40s %s" % ("ok  " if ok else "FAIL", what, detail))
    if not ok:
        FAILS.append(what)


# column type -> (description type code, the one group it must match)
LIVE = {
    "BYTEINT": (2500, "NUMBER"), "SMALLINT": (21, "NUMBER"),
    "INTEGER": (23, "NUMBER"), "BIGINT": (20, "NUMBER"),
    "NUMERIC": (1700, "NUMBER"), "REAL": (700, "NUMBER"),
    "DOUBLE": (701, "NUMBER"),
    "CHAR": (1042, "STRING"), "VARCHAR": (1043, "STRING"),
    "NCHAR": (2522, "STRING"), "NVARCHAR": (2530, "STRING"),
    "DATE": (1082, "DATETIME"), "TIME": (1083, "DATETIME"),
    "TIMETZ": (1266, "DATETIME"), "TIMESTAMP": (1184, "DATETIME"),
    "INTERVAL": (1186, "DATETIME"),
    "VARBINARY": (2568, "BINARY"),
}
GROUPS = ("STRING", "NUMBER", "DATETIME", "BINARY")


def main():
    ns = {}
    try:
        exec("from smartwire import *", ns)  # noqa: S102
        check("from smartwire import *", True)
    except Exception as e:  # noqa: BLE001
        check("from smartwire import *", False, "%s: %s" % (type(e).__name__, e))
    check("__all__ holds only str",
          all(isinstance(n, str) for n in smartwire.__all__))
    missing = [n for n in smartwire.__all__
               if not isinstance(n, str) or not hasattr(smartwire, n)]
    check("every __all__ name exists", not missing, repr(missing))
    for name in ("STRING", "NUMBER", "DATETIME", "BINARY", "ROWID",
                 "apilevel", "threadsafety", "paramstyle"):
        check("%s in __all__" % name, name in smartwire.__all__)
    for col, (code, group) in LIVE.items():
        hits = [g for g in GROUPS if code == getattr(smartwire, g)]
        check("%s (%d) matches %s only" % (col, code, group), hits == [group],
              repr(hits))
        # PEP 249 also shows the reversed form and !=.
        check("%s reversed and !=" % col,
              getattr(smartwire, group) == code
              and not (code != getattr(smartwire, group)))
    check("BOOLEAN (16) matches no group",
          not any(16 == getattr(smartwire, g) for g in GROUPS))
    check("type object is hashable", len({smartwire.NUMBER}) == 1)
    print("FAILED: %d" % len(FAILS) if FAILS else "all ok")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

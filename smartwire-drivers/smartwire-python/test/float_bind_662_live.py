"""Live: each finite float parameter is stored and reads back bit for bit
(#662). Before, NPS refused a float with 17 digits and a large or small
exponent: "make_const: numeric value out of range".

Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_LIVE_PORT (default 5480),
SMARTWIRE_LIVE_DATABASE (default SWTEST), SMARTWIRE_LIVE_USER,
SMARTWIRE_LIVE_PASSWORD. The test makes only the table SWPY_662_F and
drops it. Run: python3 test/float_bind_662_live.py
Exit codes: 0 = all passed; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

T = "SWPY_662_F"
FAILED = []
VALUES = [0.30000000000000004, 1.2345678901234567e+22, 1e+300, 1e+39,
          1.2345678901234567e+38, 1.2345678901234567e+100,
          sys.float_info.max, sys.float_info.min, -2.5, 0.0]


def _connect(host):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_LIVE_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_LIVE_DATABASE", "SWTEST"),
        user=os.environ["SMARTWIRE_LIVE_USER"],
        password=os.environ["SMARTWIRE_LIVE_PASSWORD"], logLevel=40)


def check(host, what, ok, detail=""):
    print("%s %-6s %s%s" % ("ok  " if ok else "FAIL", host.split(".")[0][-6:],
                            what, "" if ok else "  [%s]" % (detail,)))
    if not ok:
        FAILED.append((host, what))


def run(host):
    conn = _connect(host)
    conn.autocommit = True
    cur = conn.cursor()
    cur.execute("DROP TABLE %s IF EXISTS" % T)
    cur.execute("CREATE TABLE %s (k INT, f DOUBLE PRECISION, r REAL)" % T)
    try:
        for k, v in enumerate(VALUES):
            try:
                cur.execute("INSERT INTO %s (k, f) VALUES (?, ?)" % T, (k, v))
                cur.execute("SELECT f FROM %s WHERE k = ?" % T, (k,))
                got = cur.fetchall()[0][0]
                check(host, "double %r" % v,
                      float(got).hex() == v.hex(), got)
            except smartwire.core.Error as exc:
                check(host, "double %r" % v, False, exc)
        cur.execute("SELECT COUNT(*) FROM %s WHERE f = ?" % T,
                    (sys.float_info.max,))
        check(host, "WHERE f = float max", cur.fetchall()[0][0] == 1)
        try:
            import numpy as np
        except ImportError:
            print("skip numpy: not installed")
            return
        for k, v in ((100, np.float32(3.4e38)), (101, np.float32(1.5))):
            try:
                cur.execute("INSERT INTO %s (k, r, f) VALUES (?, ?, ?)" % T,
                            (k, v, v))
                cur.execute("SELECT r, f FROM %s WHERE k = ?" % T, (k,))
                r, f = cur.fetchall()[0]
                ok = float(f) == float(v) and (
                    np.float32(r) == np.float32(v))
                check(host, "numpy %s %r" % (type(v).__name__, v), ok, (r, f))
            except smartwire.core.Error as exc:
                check(host, "numpy %r" % v, False, exc)
        v = np.float64(1.2345678901234567e+100)
        cur.execute("INSERT INTO %s (k, f) VALUES (102, ?)" % T, (v,))
        cur.execute("SELECT f FROM %s WHERE k = 102" % T)
        got = cur.fetchall()[0][0]
        check(host, "numpy float64 %r" % v, float(got) == float(v), got)
    finally:
        cur.execute("DROP TABLE %s IF EXISTS" % T)
        conn.close()


if __name__ == "__main__":
    hosts = [h for h in os.environ.get("SMARTWIRE_LIVE_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_LIVE_HOSTS is not set")
        sys.exit(2)
    for h in hosts:
        run(h)
    sys.exit(1 if FAILED else 0)

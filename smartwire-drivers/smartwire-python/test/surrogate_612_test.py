"""Offline: a value that UTF-8 cannot encode fails before any I/O (#612).

A lone surrogate ('\\udcff', from os.fsdecode or surrogateescape) made
query.encode('utf8') raise a raw UnicodeEncodeError AFTER the driver had
read the 4 bytes of the previous answer. The connection was then 4 bytes
out of step, and the next execute() waited for ever (live, NPS 7.2 and
11.2). Runs the REAL driver against the scripted NPS of
transactions_146_test. No appliance is necessary.
Run: python3 test/surrogate_612_test.py
"""
import os
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from transactions_146_test import FakeNps, _connection  # noqa: E402
import smartwire  # noqa: E402

FAILS = []


def check(what, ok, detail=""):
    print("%s %s %s" % ("ok  " if ok else "FAIL", what, detail))
    if not ok:
        FAILS.append(what)


def run_with_limit(fn, seconds=5):
    out = {}

    def target():
        try:
            out["value"] = fn()
        except BaseException as e:  # noqa: BLE001
            out["error"] = e
    t = threading.Thread(target=target, daemon=True)
    t.start()
    t.join(seconds)
    if t.is_alive():
        return {"error": TimeoutError("hangs")}
    return out


def case(label, sql, args):
    srv = FakeNps()
    c = _connection(srv)
    cur = c.cursor()
    cur.execute("SELECT 1")
    cur.fetchall()
    sent = len(srv.sent)
    try:
        cur.execute(sql, args)
        check(label + ": refused", False, "no error")
    except smartwire.InterfaceError as e:
        check(label + ": InterfaceError", True, str(e)[:60])
    except BaseException as e:  # noqa: BLE001
        check(label + ": InterfaceError", False,
              "%s.%s" % (type(e).__module__, type(e).__name__))
    if sent is not None:
        check(label + ": nothing sent", len(srv.sent) == sent, repr(srv.sent[sent:]))
    res = run_with_limit(lambda: (cur.execute("SELECT 2"), cur.fetchall())[1])
    check(label + ": next execute works", "value" in res,
          repr(res.get("value", res.get("error"))))


def main():
    case("surrogate parameter", "SELECT ?", ("a\udcffb",))
    case("surrogate in SQL", "SELECT 'a\udcffb'", None)
    print("FAILED: %d" % len(FAILS) if FAILS else "all ok")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

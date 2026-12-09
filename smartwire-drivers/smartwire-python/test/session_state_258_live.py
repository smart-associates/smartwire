"""Live: session_state() on a real appliance (#258). Safe for NPS 7.2 and
11.2: no statement is stopped and no client closes during a query.
Runs only when SMARTWIRE_TEST_HOSTS (comma list of hosts) is set.
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
Checks: an open idle session reads running; after close() it reads gone;
an id that never existed reads gone; a wrong password reads unknown.
Exit codes: 0 = pass; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []


def check(what, ok, detail=""):
    print("%s %-40s %s" % ("ok  " if ok else "FAIL", what, detail))
    if not ok:
        FAILS.append(what)


def one(host):
    opts = dict(host=host,
                port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                user=os.environ["SMARTWIRE_TEST_USER"],
                password=os.environ["SMARTWIRE_TEST_PASSWORD"])
    c = smartwire.connect(**opts)
    sid = c.session_id
    check("session_id is set", isinstance(sid, int), "%r" % (sid,))
    res = smartwire.session_state(sid, **opts)
    check("open session reads running", res.state == "running", str(res.state))
    c.close()
    for _ in range(10):
        res = smartwire.session_state(sid, **opts)
        if res.state != "running":
            break
        time.sleep(1)
    check("closed session reads gone", res.state == "gone", str(res))
    res = smartwire.session_state(2000000000, **opts)
    check("never-used id reads gone", res.state == "gone", str(res))
    bad = dict(opts, password="wrong-password-258")
    res = smartwire.session_state(sid, **bad)
    check("bad login reads unknown", res.state == "unknown", str(res.state))


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h]
    if not hosts:
        print("set SMARTWIRE_TEST_HOSTS")
        return 2
    for h in hosts:
        one(h)
    print("FAILED: %s" % FAILS if FAILS else "all passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

"""Live: connect() and execute() failures are smartwire.Error (#446).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
SMARTWIRE_TEST_SLOW=1 also runs a slow SELECT with timeout=1 (the driver
then cancels and drains it): use it only on NPS 11 (#188).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402

FAILS = []
SLOW = ("select count(*) from _v_relation_column a cross join "
        "_v_relation_column b cross join _v_relation_column c")


def args(host, **kw):
    a = dict(host=host,
             port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
             database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
             user=os.environ["SMARTWIRE_TEST_USER"],
             password=os.environ["SMARTWIRE_TEST_PASSWORD"], logLevel=40,
             timeout=10)
    a.update(kw)
    return a


def expect(label, what, fn, cls, text=""):
    try:
        fn()
    except Exception as exc:
        ok = isinstance(exc, cls) and text in str(exc)
        print("%s %s %-26s %s: %s" % ("ok  " if ok else "FAIL", label, what,
                                      type(exc).__name__, exc))
        if not ok:
            FAILS.append((label, what))
        return
    print("FAIL %s %-26s no error" % (label, what))
    FAILS.append((label, what))


def run(label, host):
    c = lambda **kw: smartwire.connect(**args(host, **kw))  # noqa: E731
    expect(label, "database=''", lambda: c(database=""),
           smartwire.OperationalError, "No database name specified")
    expect(label, "database=None", lambda: c(database=None),
           smartwire.OperationalError, "No database name specified")
    expect(label, "user=''", lambda: c(user=""),
           smartwire.OperationalError, "No user name specified")
    expect(label, "port='5480'", lambda: c(port="5480"),
           smartwire.ProgrammingError)
    expect(label, "port=70000", lambda: c(port=70000),
           smartwire.ProgrammingError)
    expect(label, "timeout=inf", lambda: c(timeout=float("inf")),
           smartwire.ProgrammingError)
    expect(label, "missing ca_certs", lambda: c(
        securityLevel=3, ssl={"ca_certs": "/nonexist-446.pem"}),
        smartwire.InterfaceError, "nonexist-446.pem")
    expect(label, "silent port 5481", lambda: c(port=5481, timeout=5),
           smartwire.Error)
    if os.environ.get("SMARTWIRE_TEST_SLOW") == "1":
        conn = c(timeout=1)
        cur = conn.cursor()
        expect(label, "slow select, timeout=1",
               lambda: cur.execute(SLOW), smartwire.OperationalError)
        cur.execute("select 1")
        ok = cur.fetchone()[0] == 1
        print("%s %s connection usable after it" % ("ok  " if ok else "FAIL",
                                                    label))
        if not ok:
            FAILS.append((label, "usable"))
        conn.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, host in enumerate(hosts):
        run("host%d" % (i + 1), host)
    print("FAILED: %r" % FAILS if FAILS else "all #446 live checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

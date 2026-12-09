"""Live: no attribute of a connection holds the password (#511).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
The password is never printed. Creates no objects.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402


def holders(obj, pw):
    out = []
    for name, value in vars(obj).items():
        if isinstance(value, bytes):
            value = value.decode("utf8", "replace")
        if isinstance(value, str) and pw in value:
            out.append(name)
    return out


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    pw = os.environ["SMARTWIRE_TEST_PASSWORD"]
    ok = True
    for i, host in enumerate(hosts):
        c = smartwire.connect(
            host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
            database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
            user=os.environ["SMARTWIRE_TEST_USER"], password=pw, logLevel=40)
        cur = c.cursor()
        cur.execute("select 1")
        open_held = holders(c, pw) + holders(cur, pw)
        c.close()
        closed_held = holders(c, pw)
        good = not open_held and not closed_held
        ok = ok and good
        print("%s host%d attributes with the password: open %r, closed %r"
              % ("ok  " if good else "FAIL", i + 1, open_held, closed_held))
    print("all #511 live checks passed" if ok else "FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

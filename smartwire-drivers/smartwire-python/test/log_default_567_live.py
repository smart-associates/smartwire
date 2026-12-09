"""Live: with the default options no driver record below WARNING reaches a
WARNING root handler (#567).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
Creates no objects.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import io
import logging
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    buf = io.StringIO()
    logging.basicConfig(level=logging.WARNING, stream=buf,
                        format="%(levelname)s %(message)s")
    ok = True
    for i, host in enumerate(hosts):
        c = smartwire.connect(
            host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
            database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
            user=os.environ["SMARTWIRE_TEST_USER"],
            password=os.environ["SMARTWIRE_TEST_PASSWORD"])
        cur = c.cursor()
        cur.execute("select 'LITERAL567'")
        cur.fetchall()
        c.close()
        low = [l for l in buf.getvalue().splitlines()
               if l.startswith(("DEBUG", "INFO"))]
        good = not low and "LITERAL567" not in buf.getvalue()
        ok = ok and good
        print("%s host%d records below WARNING: %d"
              % ("ok  " if good else "FAIL", i + 1, len(low)))
    print("all #567 live checks passed" if ok else "FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

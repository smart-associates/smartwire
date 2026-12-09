"""Live: 20 connections with LogOptions.Logfile leak no file descriptor
(#563).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
SMARTWIRE_TEST_DB (default SWTEST), SMARTWIRE_TEST_PORT (default 5480).
Writes smartwire.log in a temporary directory. Creates no objects.
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import gc
import logging
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import LogOptions  # noqa: E402


def fds():
    return len(os.listdir("/proc/self/fd"))


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    ok = True
    db = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        for i, host in enumerate(hosts):
            start = fds()
            for _ in range(20):
                c = smartwire.connect(
                    host=host,
                    port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                    database=db, user=os.environ["SMARTWIRE_TEST_USER"],
                    password=os.environ["SMARTWIRE_TEST_PASSWORD"],
                    logOptions=LogOptions.Logfile, logLevel=logging.WARNING)
                c.close()
            gc.collect()
            shared = logging.getLogger("smartwire.Connection[%s}]" % db)
            good = fds() <= start and not shared.handlers
            ok = ok and good
            print("%s host%d fds %d -> %d, shared handlers %d"
                  % ("ok  " if good else "FAIL", i + 1, start, fds(),
                     len(shared.handlers)))
        os.chdir("/")
    print("all #563 live checks passed" if ok else "FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

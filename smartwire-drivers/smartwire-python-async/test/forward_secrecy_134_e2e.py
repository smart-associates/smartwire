#!/usr/bin/env python3
"""Live proof of issue #134 phase 2 over TLS (security_level 3): report
for each appliance the negotiated cipher, whether the driver warned, and
whether require_forward_secrecy=True connects or refuses.

Expected (measured 2026-12-07): NPS 7.2 negotiates TLSv1.2 AES256-SHA256
(RSA key exchange): one WARNING, and the option refuses. NPS 11.2
negotiates ECDHE-RSA-AES256-GCM-SHA384: no warning, and the option
connects. Set SMARTWIRE_TEST_EXPECT_NO_FS to the hosts that must warn.

  SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_USER=u SMARTWIRE_TEST_PASSWORD=p \\
  SMARTWIRE_TEST_EXPECT_NO_FS=a [SMARTWIRE_TEST_DB=SWTEST] [SMARTWIRE_TEST_KERBEROS=1] \\
      python3 test/forward_secrecy_134_e2e.py
"""
import asyncio
import logging
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))
import smartwire_async as sw  # noqa: E402

passed = failed = 0


def check(cond, msg):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print(f"  FAIL {msg}")


class Capture(logging.Handler):
    def __init__(self):
        super().__init__(logging.WARNING)
        self.records = []

    def emit(self, record):
        self.records.append(record.getMessage())


async def run(host, user, pwd, db, krb, expect_no_fs):
    async def connect(**kw):
        cap = Capture()
        logging.getLogger("smartwire_async").addHandler(cap)
        try:
            if krb:
                c = await sw.connect(host=host, database=db, user=user, kerberos=True, security_level=3, **kw)
            else:
                c = await sw.connect(host=host, database=db, user=user, password=pwd, security_level=3, **kw)
            return c, [m for m in cap.records if "forward secrecy" in m], None
        except sw.SmartWireError as e:
            return None, [m for m in cap.records if "forward secrecy" in m], e
        finally:
            logging.getLogger("smartwire_async").removeHandler(cap)

    c, warns, err = await connect()
    check(c is not None, f"default connects: {err}")
    if c is not None:
        check((await c.query("SELECT 1")).rows == [["1"]], "the TLS session works")
        await c.close()
    print(f"  default: warnings={warns}")
    if expect_no_fs:
        check(len(warns) == 1, "one forward-secrecy WARNING")
    else:
        check(warns == [], "no forward-secrecy WARNING")

    c, warns, err = await connect(require_forward_secrecy=True)
    print(f"  require_forward_secrecy=True: {'connected' if c else err}")
    if expect_no_fs:
        check(c is None and err is not None and "forward secrecy" in str(err), "the option refuses")
    else:
        check(c is not None, "the option connects")
        if c is not None:
            check((await c.query("SELECT 2")).rows == [["2"]], "the TLS session works")
            await c.close()


async def main():
    hosts = os.environ.get("SMARTWIRE_TEST_HOSTS", "")
    user = os.environ.get("SMARTWIRE_TEST_USER", "")
    if not hosts or not user:
        print("set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_USER (and SMARTWIRE_TEST_PASSWORD)")
        return 2
    no_fs = set(h for h in os.environ.get("SMARTWIRE_TEST_EXPECT_NO_FS", "").split(",") if h)
    pwd = os.environ.get("SMARTWIRE_TEST_PASSWORD")
    db = os.environ.get("SMARTWIRE_TEST_DB", "SWTEST")
    krb = os.environ.get("SMARTWIRE_TEST_KERBEROS") == "1"
    global passed, failed
    rc = 0
    for host in hosts.split(","):
        passed = failed = 0
        print(host)
        await run(host, user, pwd, db, krb, host in no_fs)
        print(f"{host}: {passed} passed, {failed} failed")
        rc |= failed > 0
    return rc


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))

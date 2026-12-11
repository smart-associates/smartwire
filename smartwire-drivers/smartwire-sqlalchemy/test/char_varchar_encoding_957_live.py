"""Live: ?char_varchar_encoding=<name> in the URL selects the codec (#957).

The test goes through create_engine(), the path an application uses. It
makes two tables in the test database and drops them at the end:

- I957_ENC holds '€uro Š ž œ Ÿ' in a VARCHAR. NPS stores it as LATIN9
  bytes. latin9 (the driver default) reads it unchanged; latin1 reads the
  same bytes as '¤uro ¦ ¸ ½ ¾'; utf8 refuses the bytes with an error.
- I957_UTF8 holds the UTF-8 bytes of 'café ż €', made with chr() on the
  server. utf8 reads exactly 'café ż €'.

An unknown codec name fails at engine.connect(), before a socket opens.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required),
SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python", "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
from sqlalchemy.dialects import registry  # noqa: E402
from sqlalchemy.engine import URL  # noqa: E402

registry.register("smartwire", "smartwire_sqlalchemy.smartwire", "NetezzaDialect_smartwire")

TEXT_LATIN9 = "€uro Š ž œ Ÿ"   # '€uro Š ž œ Ÿ'
TEXT_AS_LATIN1 = "¤uro ¦ ¸ ½ ¾"  # '¤uro ¦ ¸ ½ ¾'
TEXT_UTF8 = "café ż €"                      # 'café ż €'
TABLES = ("I957_ENC", "I957_UTF8")
FAILS = []


def check(label, what, ok, detail=""):
    print("%s %s %-44s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def engine(host, encoding=None, **kw):
    query = {} if encoding is None else {"char_varchar_encoding": encoding}
    return sa.create_engine(URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], host=host,
        port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"], query=query), **kw)


def read(host, encoding, table, **kw):
    e = engine(host, encoding, **kw)
    try:
        with e.connect() as c:
            return c.exec_driver_sql("select v from %s where id = 1" % table).scalar()
    finally:
        e.dispose()


def run(label, host):
    # A bad name must fail at connect, with the option name in the text.
    e = engine(host, "nosuch")
    try:
        e.connect().close()
        check(label, "unknown codec refused at connect", False, "connected")
    except sa.exc.InterfaceError as err:
        check(label, "unknown codec refused at connect",
              "char_varchar_encoding" in str(err), str(err.orig)[:60])
    finally:
        e.dispose()

    w = engine(host)
    try:
        with w.begin() as c:
            for t in TABLES:
                c.exec_driver_sql("drop table %s if exists" % t)
            c.exec_driver_sql("create table I957_ENC (id int, v varchar(40))")
            c.exec_driver_sql("create table I957_UTF8 (id int, v varchar(40))")
            c.execute(sa.text("insert into I957_ENC values (1, :v)"), {"v": TEXT_LATIN9})
            # The UTF-8 bytes of 'café ż €', one chr() for each byte.
            utf8_bytes = TEXT_UTF8.encode("utf-8")
            expr = " || ".join("chr(%d)" % b for b in utf8_bytes)
            c.exec_driver_sql("insert into I957_UTF8 select 1, %s" % expr)

        got = read(host, None, "I957_ENC")
        check(label, "I957_ENC, no URL key (latin9 default)", got == TEXT_LATIN9, ascii(got))
        got = read(host, "latin9", "I957_ENC")
        check(label, "I957_ENC, ?char_varchar_encoding=latin9", got == TEXT_LATIN9, ascii(got))
        got = read(host, "latin1", "I957_ENC")
        check(label, "I957_ENC, ?char_varchar_encoding=latin1", got == TEXT_AS_LATIN1, ascii(got))
        # AUTOCOMMIT: inside a transaction the decode error leaves an unread
        # server frame, and the rollback on exit closes the connection
        # (#972, smartwire-python). This check proves the codec choice only.
        try:
            got = read(host, "utf8", "I957_ENC", isolation_level="AUTOCOMMIT")
            check(label, "I957_ENC, utf8 refuses LATIN9 bytes", False, ascii(got))
        except sa.exc.DBAPIError as err:
            check(label, "I957_ENC, utf8 refuses LATIN9 bytes",
                  "char_varchar_encoding" in str(err), type(err.orig).__name__)
        got = read(host, "utf8", "I957_UTF8")
        check(label, "I957_UTF8, ?char_varchar_encoding=utf8", got == TEXT_UTF8, ascii(got))
    finally:
        with w.begin() as c:
            for t in TABLES:
                c.exec_driver_sql("drop table %s if exists" % t)
        w.dispose()


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts:
        print("SMARTWIRE_TEST_HOSTS is not set")
        return 2
    for i, h in enumerate(hosts, 1):
        try:
            run("host%d" % i, h)
        except Exception as err:  # noqa: BLE001
            check("host%d" % i, "run", False, "%s: %s" % (type(err).__name__, err))
    print("char_varchar_encoding_957_live: %s" % ("FAIL" if FAILS else "OK"))
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

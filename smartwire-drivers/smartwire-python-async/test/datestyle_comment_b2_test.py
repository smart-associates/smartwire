"""Offline: the SET DATESTYLE guard (#488) reads the SQL text with the code
scanner of the driver, so a comment between the words does not hide the
statement.

The driver reads DATE and TIMESTAMP text in the ISO style only, so it
refuses SET DATESTYLE before the send. The old guard was a regular
expression that allowed comments only BEFORE the word SET, and that ended
a '--' comment at LF only. 'SET /* c */ DATESTYLE TO SQL' and
'SET --c' CR 'DATESTYLE TO SQL' went to the server, which reads a comment
as a blank (and ends a '--' comment at CR): the session then had another
DateStyle, and the driver decoded dates wrongly with no error.

Plain-script convention of this project (no pytest).
Run: python3 test/datestyle_comment_b2_test.py
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
os.environ["SMARTWIRE_SESSION_MACHINE_FILE"] = ""
os.environ["SMARTWIRE_SESSION_USER_FILE"] = ""
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError("FAILED: " + msg)


REFUSED = [
    "SET /* c */ DATESTYLE TO 'SQL'",
    "SET --c\r DATESTYLE TO 'SQL'",
    "SET --c\rDATESTYLE TO 'SQL'",
    "SET --c\nDATESTYLE = 'SQL'",
    "SET /* a /* nested */ b */ DATESTYLE TO 'SQL'",
    "SET SESSION /* c */ DATESTYLE TO 'SQL'",
    "SET LOCAL --c\rDATESTYLE TO 'SQL'",
    "SET\tDATESTYLE\rTO 'SQL'",
    "select 1; SET /* c */ DATESTYLE TO 'SQL'",
    "select 1 --c\r; SET DATESTYLE TO 'SQL'",
    'SET "datestyle" TO \'SQL\'',
    # QUOTED SET NAME (review of #1126, proven live on 7.2 and 11.2): NPS
    # reads a quoted parameter name by its content, in any case.
    'SET "DATESTYLE" TO \'SQL\'',
    'SET "DateStyle" = \'SQL\'',
    'SET SESSION "datestyle" TO \'SQL\'',
    'SET LOCAL "DATESTYLE" TO \'SQL\'',
    'SET /* c */ "datestyle" TO \'SQL\'',
    'SET --c\r"DATESTYLE" TO \'SQL\'',
    'SET SESSION /* c */ "DateStyle" TO \'SQL\'',
    'select 1; SET "datestyle" TO \'SQL\'',
    # The text cannot be split (unterminated literal): refuse too much.
    "SET DATESTYLE TO 'SQL",
]
ALLOWED = [
    "select 'SET /* c */ DATESTYLE'",
    "select 1 --c SET DATESTYLE TO SQL",
    "/* SET DATESTYLE TO SQL */ select 1",
    "SHOW DATESTYLE",
    "select datestyle from t",
    "SET TIME ZONE 'UTC'",
    "SET DATESTYLEX TO 1",
    'select 1 as "x;set datestyle"',
    # "" is one quote: the name DATE"STYLE is another parameter.
    'SET "DATE""STYLE" TO 1',
    'select "datestyle" from t',
]


def t_guard():
    for q in REFUSED:
        check(sa._sets_datestyle(q) is True, "refused: %r" % q)
    for q in ALLOWED:
        check(sa._sets_datestyle(q) is False, "allowed: %r" % q)
    print("ok   the guard sees SET DATESTYLE with a comment between the words "
          "(%d texts refused, %d allowed)" % (len(REFUSED), len(ALLOWED)))


async def t_nothing_sent():
    sent = []

    class W:
        def write(self, b):
            sent.append(b)

        async def drain(self):
            pass

        def close(self):
            pass

        def is_closing(self):
            return False

        def get_extra_info(self, name, default=None):
            return default

    conn = sa.Connection(asyncio.StreamReader(), W(), "h", "d", "u")
    for q in ("SET /* c */ DATESTYLE TO 'SQL'", "SET --c\r DATESTYLE TO 'SQL'"):
        try:
            await conn.query(q)
        except SmartWireError as e:
            check("DATESTYLE" in str(e) and "#488" in str(e), str(e))
        else:
            check(False, "query() must refuse %r" % q)
    check(sent == [], "nothing was sent: %r" % sent)
    print("ok   query() refuses SET /* c */ DATESTYLE and SET --c CR DATESTYLE; "
          "nothing is sent")


def main():
    t_guard()
    asyncio.run(t_nothing_sent())
    print("all ok (%d checks)" % checks)


main()

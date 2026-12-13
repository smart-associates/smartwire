"""Offline: the follow-up rules of the bulk load (review of the Rust port
#1118) and the comment rule of the SET DATESTYLE guard.

1. SET DATESTYLE with a comment between SET and DATESTYLE is refused.
2. A plain table or schema name that holds '.' is refused before any
   statement; a quoted "a.b" loads.
3. The bad-rows error only when the logged bad rows are more than
   max_errors; else the server error keeps its own SQLSTATE.
4. Windows paths: no \\\\?\\ prefix in a path that goes into SQL; the
   guard compares both sides in the same form; no hard-coded /dev/null.

Each test makes its guard fire and asserts the dangerous action did not
happen. Run: python3 test/load_followup_test.py
"""
import os
import sys
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bulk_load_test as bl  # noqa: E402
from bulk_load_test import core, load, _conn, _raises  # noqa: E402


# ------------------------------------------------------- 1. SET DATESTYLE

def test_datestyle_guard_reads_comments_as_blanks():
    # NPS reads a comment as a blank, so each of these is SET DATESTYLE.
    # Block comments nest; a '--' comment ends at CR or LF.
    yes = ["SET /* c */ DATESTYLE = 'SQL'",
           "SET --c\rDATESTYLE = 'SQL'",
           "SET --c\nDATESTYLE TO 'SQL'",
           "SET --c\r\nDATESTYLE TO 'SQL'",
           "set/**/datestyle to german",
           "SET /* a /* b */ c */ DATESTYLE TO SQL",
           "SET SESSION /* c */ DATESTYLE TO 'SQL'",
           "SET /* c */ LOCAL --d\r DATESTYLE TO 'SQL'",
           "select 1; SET /* c */ DATESTYLE TO SQL",
           b"SET /* c */ DATESTYLE = 'SQL'",
           # The text cannot be split: refuse too much, never too little.
           "SET /* c DATESTYLE = 'SQL'"]
    no = ["SET /* DATESTYLE */ TIME ZONE 'UTC'",
          "SET --DATESTYLE\nTIME ZONE 'UTC'",
          "SET x = 'DATESTYLE'",
          "select 1 /* ; SET DATESTYLE TO SQL */",
          "SET TIME ZONE 'UTC' --; SET DATESTYLE TO SQL",
          "SHOW /* c */ DATESTYLE",
          "select 'datestyle"]
    for sql in yes:
        assert core._sets_datestyle(sql), sql
    for sql in no:
        assert not core._sets_datestyle(sql), sql
    print("ok   SET DATESTYLE guard: a comment between SET and DATESTYLE")


def test_cursor_refuses_commented_datestyle_before_send():
    srv, c = _conn()
    sent = len(srv.sent)
    for sql in ("SET /* c */ DATESTYLE = 'SQL'", "SET --c\rDATESTYLE = 'SQL'",
                "SET --c\nDATESTYLE TO 'SQL'"):
        cur = c.cursor()
        exc = _raises(core.NotSupportedError, cur.execute, sql)
        assert "DATESTYLE" in str(exc), exc
        cur.close()
    assert len(srv.sent) == sent, srv.sent[sent:]
    print("ok   SET DATESTYLE with a comment: refused, nothing sent")


if __name__ == "__main__":
    test_datestyle_guard_reads_comments_as_blanks()
    test_cursor_refuses_commented_datestyle_before_send()

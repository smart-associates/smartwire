"""Offline: the DEBUG log has no notice or error text (#495).

Before the fix, the DEBUG log wrote the full text of each server notice and
error. NZPLSQL RAISE NOTICE / RAISE EXCEPTION and conversion errors carry
row values and bound values (#343 and #392 keep those out of the log).
Each item of cursor.notices also kept a trailing newline.
Run: python3 test/log_text_495_test.py
"""
import io
import logging
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nextset_154_test as base  # noqa: E402
from nextset_154_test import core  # noqa: E402

SECRET = "SSN-123-45-6789"


class NoticeNps(base.FakeNps):
    def _run(self, s):
        if s.lower() == "call p_notice":
            self._frame(b"N", ("NOTICE:  row value %s\n\x00"
                               % SECRET).encode())
            self._tag("CALL")
            return True
        if s.lower() == "call p_raise":
            self._frame(b"E", ("ERROR:  bad value %s\n\x00"
                               % SECRET).encode())
            return False
        return super()._run(s)


def _logged_connection():
    buf = io.StringIO()
    c = base._connection(NoticeNps())
    c.log = logging.getLogger("log-text-495")
    c.log.setLevel(logging.DEBUG)
    c.log.addHandler(logging.StreamHandler(buf))
    return c, buf


def test_notice_text_not_logged_and_clean():
    c, buf = _logged_connection()
    cur = c.cursor()
    cur.execute("CALL P_NOTICE")
    assert list(cur.notices) == ["row value %s" % SECRET], cur.notices
    assert SECRET not in buf.getvalue(), buf.getvalue()
    assert "notice" in buf.getvalue().lower(), buf.getvalue()
    print("ok   notice: full text in cursor.notices, no text in the log")


def test_error_text_not_logged():
    c, buf = _logged_connection()
    cur = c.cursor()
    try:
        cur.execute("CALL P_RAISE")
    except core.ProgrammingError as exc:
        assert SECRET in str(exc), exc
    else:
        raise AssertionError("no error")
    assert SECRET not in buf.getvalue(), buf.getvalue()
    print("ok   error: full text in the exception, no text in the log")


if __name__ == "__main__":
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
            except Exception as exc:
                failed += 1
                print("FAIL %s: %r" % (name, exc))
    if failed:
        sys.exit(1)
    print("all #495 tests passed")

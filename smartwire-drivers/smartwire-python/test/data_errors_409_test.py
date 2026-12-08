"""Offline: NPS data errors raise DataError with a SQLSTATE (#409).

Before the fix 'Bad numeric input format', 'Numeric overflow', 'Invalid
Date.' and the sqrt/log argument errors gave ProgrammingError with no
SQLSTATE. The texts are the real NPS 7.2 and 11.2 texts (live probe,
#409). Runs the real _server_error and the rule table.
Run: python3 test/data_errors_409_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

CASES = [
    ("ERROR:  Bad numeric input format 'abc'\n\x00", "22P02"),
    ("ERROR:  Bad float8 input format 'abc'\n\x00", "22P02"),
    ("ERROR:  Numeric overflow.  Value does not fit in a numeric(3,0)\n\x00",
     "22003"),
    ("ERROR:  Invalid Date.\n\x00", "22007"),
    ("ERROR:  can't take sqrt of a negative number\n\x00", "2201F"),
    ("ERROR:  can't take log of zero\n\x00", "2201E"),
    # Rows that already worked keep their state.
    ("ERROR:  Bad timestamp external representation 'x'\n\x00", "22007"),
    ("ERROR:  Input '1e400' is out of range for float8\n\x00", "22003"),
]


def test_data_errors():
    for text, state in CASES:
        exc = core._server_error(text)
        assert isinstance(exc, smartwire.DataError), (text, type(exc))
        assert isinstance(exc, smartwire.ProgrammingError), type(exc)
        assert exc.sqlstate == state and exc.sqlstate_source == "rule", \
            (text, exc.sqlstate)


def test_unrelated_stays_programming_error():
    exc = core._server_error("ERROR:  relation does not exist X\n\x00")
    assert not isinstance(exc, smartwire.DataError)
    assert exc.sqlstate == "42P01"


if __name__ == "__main__":
    for name, fn in sorted(globals().items()):
        if name.startswith("test_"):
            fn()
            print("ok", name)

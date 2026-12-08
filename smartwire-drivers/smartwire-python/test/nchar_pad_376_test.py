"""Offline: NCHAR(n) from a table is padded to n code points (#376).

The server sends NCHAR(n) without the trailing blanks; fldlen is n
characters (measured on NPS 7.2 and 11.2). Before the fix the pad was done
only when text_values was False. Runs the real
Connection.Res_read_dbos_tuple. No appliance is necessary.
Run: python3 test/nchar_pad_376_test.py
"""
import io
import logging
import os
import sys
import types
from collections import deque

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402


def decode(fldtype, text, n, text_values):
    payload = text.encode("utf8")
    field = (len(payload) + 2).to_bytes(2, "little") + payload
    data = b"\x00\x00\x00" + field
    stream = io.BytesIO(core.i_pack(0) + core.i_pack(len(data)) + data)
    conn = object.__new__(core.Connection)
    conn._read = stream.read
    conn.log = logging.getLogger("nchar-376-test")
    conn._char_varchar_encoding = "latin9"
    conn._client_encoding = "utf8"
    conn._text_values = text_values
    conn.CTable_FieldAt = lambda tupdesc, d, i: field
    conn.CTable_i_fieldSize = lambda tupdesc, i: n
    conn.CTable_i_fieldType = lambda tupdesc, i: fldtype
    tupdesc = types.SimpleNamespace(numFields=1, field_physField=[0],
                                    nullsAllowed=0)
    cursor = types.SimpleNamespace(_cached_rows=deque())
    core.Connection.Res_read_dbos_tuple(conn, cursor, tupdesc)
    return cursor._cached_rows[0][0]


def test_pad_in_both_modes():
    cases = [("ab", 4, "ab  "), ("", 4, "    "), ("abcd", 4, "abcd"),
             ("日本語", 4, "日本語 "),
             # 3 code points, 5 UTF-16 units, 2 astral: pad to 4 CODE POINTS
             ("\U0001F600 \U0001D11E", 4, "\U0001F600 \U0001D11E" + " ")]
    for tv in (False, True):
        for text, n, want in cases:
            got = decode(core.NzTypeNChar, text, n, tv)
            assert got == want and len(got) == n, (tv, text, got)


def test_nvarchar_not_padded():
    for tv in (False, True):
        assert decode(core.NzTypeNVarChar, "ab", 4, tv) == "ab"


if __name__ == "__main__":
    test_pad_in_both_modes()
    test_nvarchar_not_padded()
    print("ok")

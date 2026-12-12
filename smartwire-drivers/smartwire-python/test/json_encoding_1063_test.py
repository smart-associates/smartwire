"""Offline: the decode rule of JSON, JSONB and JSONPATH values (issue #1063).

NPS 11.2 has no fixed wire encoding for these types (contract section
9.11): a value whose characters all exist in LATIN9 comes as LATIN9
bytes, every other value as UTF-8 bytes. Before the fix the table path
decoded them with char_varchar_encoding (LATIN9: 'ż' came back as two
wrong characters, with no error), and the text-row path decoded them as
strict UTF-8 (a value with 'é' raised SQLSTATE 22021).

The rule: decode as UTF-8; if the bytes are not valid UTF-8, decode as
LATIN9; never raise 22021. The connect option json_encoding ('auto',
'utf8' or 'latin9') forces one decode. NCHAR, NVARCHAR, CHAR and VARCHAR
keep their rules.

Runs the REAL driver against the scripted NPS of decode_tx_972_test. No
appliance is necessary. Run: python3 test/json_encoding_1063_test.py
"""
import collections
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from decode_tx_972_test import (DecodeNps, _conn, _expect_decode_error,  # noqa: E402
                                _assert_usable)
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

text = (core.FC_TEXT, lambda d, o, n: str(d[o:o + n], "utf8"))
JSON_TYPES = (core.NzTypeJson, core.NzTypeJsonb, core.NzTypeJsonpath)
# The text-row type OIDs, measured on NPS 11.2.1.10.
JSON_OIDS = (2652, 2653, 2654)
LATIN9_VALUE = '{"a":"é€"}'.encode("iso8859-15")      # e9 a4
UTF8_VALUE = '{"a":"é ż"}'.encode("utf8")             # c3a9 20 c5bc
AMBIGUOUS = '{"a":"Ã©"}'.encode("iso8859-15")         # c3 a9: also UTF-8


class JsonNps(DecodeNps):
    """DecodeNps plus "select jtext": one text row ('D' frame) of the
    type oid `text_oid` with the bytes `text_value`."""

    text_oid = 2652
    text_value = b""

    def _run(self, stmt):
        if stmt.strip().lower() == "select jtext":
            self._row_desc(b"j", self.text_oid)
            self._data_row(self.text_value)
            self._tag("SELECT 1")
            return True
        return DecodeNps._run(self, stmt)


def _json_conn(srv, json_encoding=None):
    c, listener = _conn(srv)
    # The fake has a small type table; every other oid is the strict
    # UTF-8 text reader, as the default of the real table.
    c.pg_types = collections.defaultdict(lambda: text, c.pg_types)
    if json_encoding is not None:
        c._json_encoding = core._check_json_encoding(json_encoding)
    return c, listener


def _dbos(fldtype, values, json_encoding=None, char="latin9"):
    srv = JsonNps()
    srv.dbos_type = fldtype
    srv.dbos_rows = tuple(values)
    c, listener = _json_conn(srv, json_encoding)
    c._char_varchar_encoding = char
    try:
        cur = c.cursor()
        cur.execute("SELECT dbos")
        return [r[0] for r in cur.fetchall()]
    finally:
        listener.close()


def _text(oid, value, json_encoding=None):
    srv = JsonNps()
    srv.text_oid, srv.text_value = oid, value
    c, listener = _json_conn(srv, json_encoding)
    try:
        cur = c.cursor()
        cur.execute("SELECT jtext")
        return cur.fetchall()[0][0]
    finally:
        listener.close()


def test_table_path_auto_reads_both_encodings():
    for fldtype in JSON_TYPES:
        got = _dbos(fldtype, (LATIN9_VALUE, UTF8_VALUE, b'{"a":1}'))
        assert got == ['{"a":"é€"}', '{"a":"é ż"}', '{"a":1}'], (fldtype, got)
    print("ok   #1063 table path, auto: LATIN9 bytes and UTF-8 bytes both "
          "read right (JSON, JSONB, JSONPATH)")


def test_table_path_does_not_follow_char_varchar_encoding():
    """The old rule decoded JSON with char_varchar_encoding: under
    'utf8' a LATIN9 value raised 22021, under 'latin9' 'ż' was garbled."""
    for char in ("latin9", "utf8", "latin1"):
        got = _dbos(core.NzTypeJson, (LATIN9_VALUE, UTF8_VALUE), char=char)
        assert got == ['{"a":"é€"}', '{"a":"é ż"}'], (char, got)
    print("ok   #1063 table path: char_varchar_encoding does not change "
          "the JSON decode")


def test_text_row_path_auto_reads_both_encodings():
    for oid in JSON_OIDS:
        assert _text(oid, LATIN9_VALUE) == '{"a":"é€"}', oid
        assert _text(oid, UTF8_VALUE) == '{"a":"é ż"}', oid
    print("ok   #1063 text-row path, auto: no 22021 for LATIN9 bytes "
          "(type oids 2652, 2653, 2654)")


def test_known_limit_latin9_bytes_that_are_valid_utf8():
    """The limit of the server (9.11): the bytes cannot show this case."""
    assert _dbos(core.NzTypeJson, (AMBIGUOUS,)) == ['{"a":"é"}']
    assert _dbos(core.NzTypeJson, (AMBIGUOUS,), "latin9") == ['{"a":"Ã©"}']
    print("ok   #1063 the documented limit: c3a9 reads as 'é' under auto; "
          "json_encoding='latin9' reads 'Ã©'")


def test_forced_latin9():
    assert _dbos(core.NzTypeJsonb, (LATIN9_VALUE,), "LATIN9") == ['{"a":"é€"}']
    assert _text(2652, UTF8_VALUE, "latin-9") == UTF8_VALUE.decode("iso8859-15")
    print("ok   #1063 json_encoding='latin9' forces LATIN9 on both paths")


def test_forced_utf8_raises_22021_and_keeps_the_transaction():
    for path in ("dbos", "text"):
        srv = JsonNps()
        srv.dbos_type = core.NzTypeJson
        srv.dbos_rows = (LATIN9_VALUE,)
        srv.text_value = LATIN9_VALUE
        c, listener = _json_conn(srv, "utf-8")
        try:
            c.cursor().execute("INSERT INTO t VALUES (1)")
            sql = "SELECT dbos" if path == "dbos" else "SELECT jtext"
            exc = _expect_decode_error(lambda: c.cursor().execute(sql),
                                       "forced utf8, %s path" % path)
            assert "json_encoding" in str(exc), exc
            _assert_usable(c, srv, listener, "forced utf8")
            c.rollback()
        finally:
            listener.close()
    assert _dbos(core.NzTypeJson, (UTF8_VALUE,), "utf8") == ['{"a":"é ż"}']
    print("ok   #1063 json_encoding='utf8': invalid bytes raise DataError "
          "22021 with the option name, the transaction stays usable")


def test_other_types_keep_their_rules():
    # NVARCHAR stays strict UTF-8.
    srv = JsonNps()
    srv.dbos_type = core.NzTypeNVarChar
    srv.dbos_rows = (LATIN9_VALUE,)
    c, listener = _json_conn(srv)
    try:
        _expect_decode_error(lambda: c.cursor().execute("SELECT dbos"),
                             "NVARCHAR")
    finally:
        listener.close()
    # VARCHAR follows char_varchar_encoding, not the JSON rule.
    assert _dbos(core.NzTypeVarChar, (UTF8_VALUE,)) == [
        UTF8_VALUE.decode("iso8859-15")]
    # A text row of another type stays strict UTF-8.
    srv = JsonNps()
    srv.text_oid, srv.text_value = 2530, LATIN9_VALUE
    c, listener = _json_conn(srv)
    try:
        _expect_decode_error(lambda: c.cursor().execute("SELECT jtext"),
                             "NVARCHAR text row")
    finally:
        listener.close()
    print("ok   #1063 NVARCHAR stays strict UTF-8, VARCHAR stays on "
          "char_varchar_encoding")


def test_option_is_checked_before_any_network_io():
    for good, want in (("auto", "auto"), ("AUTO", "auto"), ("utf8", "utf8"),
                       ("UTF-8", "utf8"), ("latin9", "latin9"),
                       ("Latin-9", "latin9"), ("iso-8859-15", "latin9"),
                       (None, "auto")):
        assert core._check_json_encoding(good) == want, good
    for bad in ("latin1", "", "cp1252", 5, b"utf8", "utf16"):
        try:
            smartwire.connect(user="u", host="203.0.113.1", port=1,
                              database="d", password="p", timeout=30,
                              json_encoding=bad)
        except core.InterfaceError as exc:
            assert "json_encoding" in str(exc), exc
            assert "no connection was opened" in str(exc), exc
        else:
            raise AssertionError("json_encoding=%r was accepted" % (bad,))
    print("ok   #1063 json_encoding: auto, utf8, latin9 in any spelling; "
          "another value is refused before a socket opens")


def test_char_varchar_encoding_spellings():
    """#944 comment: the spellings that the other drivers accept."""
    for name, want in (("latin9", "iso8859-15"), ("latin-9", "iso8859-15"),
                       ("LATIN-9", "iso8859-15"), ("iso-8859-15", "iso8859-15"),
                       ("latin1", "iso8859-1"), ("latin", "iso8859-1"),
                       ("iso-8859-1", "iso8859-1"), ("utf8", "utf-8"),
                       ("UTF-8", "utf-8"), (" Latin9 ", "iso8859-15"),
                       ("cp1252", "cp1252")):
        assert core._check_encoding(name) == want, (
            name, core._check_encoding(name))
    for bad in ("latin-99", "", None, b"latin9"):
        try:
            core._check_encoding(bad)
        except core.InterfaceError:
            pass
        else:
            raise AssertionError("%r was accepted" % (bad,))
    print("ok   #944 char_varchar_encoding accepts latin-9 and the other "
          "spellings in any case; an unknown name is refused")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:  # report every test, then fail
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d #1063 tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d #1063 tests passed" % len(tests))

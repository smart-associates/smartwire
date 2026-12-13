"""Offline: every statement scanner of the driver counts the depth of /* */.

NPS nests block comments, as PostgreSQL does (live on NPS 7.2 and 11.2):
    SELECT 1 /* a /* nested */ abort */   gives one row
    SELECT 2 /* a /* b */                 gives "Unterminated /* comment"
A scanner that ends a comment at the first */ reads the text after it as
code. It then sees a ';', a COMMIT, a SET or a '?' that the server never
sees. A scanner that refuses every nested comment (the old rule of this
driver) refuses text that NPS runs.

The scanners that this test covers: _first_keyword, _code_only (the pool
rule _changes_session), _code_positions (placeholders, statement count,
COMMIT/ROLLBACK count, transaction control, SET DATESTYLE) and the
fragment and body checks of smartwire_async.catalog.

Run: python3 test/nested_comment_b1_test.py
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError, catalog  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def raises(kind, fn, text, what):
    try:
        got = fn()
    except kind as e:
        check(text in str(e), f"{what}: the message has {text!r}: {e}")
        return
    check(False, f"{what}: no {kind.__name__}, got {got!r}")


NESTED = "SELECT 1 /* a /* nested */ abort */"
OPEN = "SELECT 2 /* a /* b */"


def test_first_keyword():
    check(sa._first_keyword("/* a /* b */ x */ COMMIT") == "COMMIT",
          "a nested comment is skipped as one comment")
    check(sa._first_keyword("/* a /* b */ COMMIT") == "",
          "a nested comment that does not end has no keyword")
    check(sa._first_keyword("/* a */ /* b /* c */ d */ SELECT 1") == "SELECT", "two comments")


def test_code_positions():
    sql = "SELECT 1 /* a /* b */ ; */ ;"
    check(sa._code_positions(sql, ";") == [len(sql) - 1],
          "a ';' inside a nested comment is no statement end")
    raises(SmartWireError, lambda: sa._code_positions(OPEN, ";"), "unterminated /* comment",
           "a nested comment that does not end")
    check(sa._code_positions("SELECT 3 /* a */ */ ;", ";") == [20],
          "a stray */ outside a comment is code, not an error")
    q = "SELECT ? /* a /* ? */ ? */ , ?"
    check(sa._placeholder_positions(q) == [q.index("?"), q.rindex("?")],
          "a '?' inside a nested comment is no placeholder")
    check(sa._render_params(q, [1, 2]) == "SELECT  1 /* a /* ? */ ? */ ,  2",
          "the values go to the two real placeholders")
    check(sa._statement_count("SELECT 1 /* a /* b */ ; */ ; SELECT 2") == 2,
          "the statement count ignores a ';' in a nested comment")


def test_tx_end_statements():
    # The text runs on the server as one SELECT: no COMMIT, no ROLLBACK.
    check(sa._tx_end_statements("COMMIT /* a /* b */ ROLLBACK */") == (1, 0),
          "a ROLLBACK word in a nested comment is no ROLLBACK")
    check(sa._tx_end_statements("/* a /* b */ x */ COMMIT") == (1, 0),
          "a COMMIT after a nested comment is a COMMIT")
    check(sa._tx_end_statements("COMMIT; /* a /* b */ ; ROLLBACK */ SELECT 1") == (1, 0),
          "a ';' and a ROLLBACK in a nested comment")
    check(sa._tx_end_statements("SELECT 1 /* a /* commit */ b */") == (0, 0), "a COMMIT in a comment")
    check(sa._has_tx_control("SELECT 1 /* a /* b */ ; COMMIT */") is False,
          "no transaction control: it is all in a comment")
    check(sa._has_tx_control("/* a /* b */ x */ BEGIN") is True, "BEGIN after a nested comment")


def test_set_datestyle():
    # The guard must still refuse SET DATESTYLE behind a nested comment.
    check(sa._sets_datestyle("/* a /* b */ c */ SET DATESTYLE TO 'SQL'") is True,
          "SET DATESTYLE after a nested comment")
    check(sa._sets_datestyle("SELECT 1; /* a /* b */ x */ SET DATESTYLE TO 'SQL'") is True,
          "SET DATESTYLE as the second statement after a nested comment")
    check(sa._sets_datestyle("SELECT 1 /* /* b */ ; SET DATESTYLE */") is False,
          "the words SET DATESTYLE only inside a nested comment: no SET DATESTYLE")


def test_session_rule():
    check(sa._code_only("SELECT /* a /* b */ c */ 1") == "SELECT   1", "_code_only drops a nested comment")
    raises(SmartWireError, lambda: sa._code_only(OPEN), "unterminated", "an open nested comment")
    check(sa._changes_session(NESTED) is False,
          "a SELECT with a nested comment is clean (NPS runs it as a SELECT)")
    check(sa._changes_session("SELECT 1 /* a /* b */ SET x TO 1 */") is False,
          "a SET inside a nested comment is no SET")
    check(sa._changes_session("/* a /* b */ x */ SET x TO 1") is True,
          "a SET after a nested comment is a change")
    check(sa._changes_session(OPEN) is True, "an open nested comment fails closed")


def test_catalog_scanner():
    text = "SELECT 1 /* a /* b */ ; */ x"
    pos = catalog._all_code_positions(text)
    check(len(pos) == 8 and all(text[i] != ";" for i in pos),
          f"the code positions skip the nested comment: {pos!r}")
    raises(SmartWireError, lambda: catalog._all_code_positions(OPEN), "unterminated /* comment",
           "an open nested comment")
    # A raw fragment: a ';' in a nested comment is inside the comment, so it is no second statement.
    check(catalog._check_fragment("f", "a /* c /* d */ ; */ b", final=False) == "a /* c /* d */ ; */ b",
          "a ';' in a nested comment is accepted")
    # The same ';' after the first */ of an ordinary comment is code and is refused.
    raises(catalog.CatalogError, lambda: catalog._check_fragment("f", "a /* c */ ; b", final=False),
           "';' outside a literal", "a ';' after an ordinary comment")
    raises(catalog.CatalogError, lambda: catalog._check_fragment("f", "a /* c /* d */ b", final=False),
           "not complete SQL text", "a nested comment that does not end")
    # A '--' comment that opens inside a nested comment is not a line comment.
    check(catalog._check_fragment("f", "a /* c /* d */ -- x */ b", final=False) is not None,
          "a '--' inside a nested comment")


if __name__ == "__main__":
    for t in (test_first_keyword, test_code_positions, test_tx_end_statements, test_set_datestyle,
              test_session_rule, test_catalog_scanner):
        t()
        print("  ok", t.__name__)
    print(f"nested_comment_b1_test: {checks} checks passed")

"""Offline: every statement scanner ends a '--' comment at the first CR or
LF, as NPS does (CATALOG-AND-LOAD.md section 5.1 rule 9; live on NPS 7.2
and 11.2: 'SELECT 1 AS a --x' CR ', 2 AS b' gives two columns).

A scanner that waits for LF alone reads the code after a bare CR as
comment. Then the server and the driver disagree about the text:
  - the DDL fragment check misses a ';' (a second statement),
  - the placeholder scan binds no '?' that the server sees, or binds a
    '?' that sits inside a literal of the server (an injection),
  - the first-keyword scan misses a COMMIT,
  - the statement splitter and the session check miss a statement.
Each test fails when its scanner goes back to LF only.

Also: smartwire_arrow's ORDER BY check (an unload refuses a top-level
ORDER BY). Its comment depth was the parenthesis depth, so a comment
inside a subquery made the subquery's ORDER BY read as top-level.

Plain-script convention of this project (no pytest).
Run: python3 test/cr_line_end_b2_test.py
"""
import asyncio
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
os.environ["SMARTWIRE_SESSION_MACHINE_FILE"] = ""
os.environ["SMARTWIRE_SESSION_USER_FILE"] = ""
import smartwire_async as sa  # noqa: E402
from smartwire_async import SmartWireError, catalog  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError("FAILED: " + msg)


def raises(kind, fn, *args):
    try:
        got = fn(*args)
    except kind as e:
        return e
    raise AssertionError("FAILED: %s%r gave %r, not %s"
                         % (fn.__name__, args, got, kind.__name__))


def t_fragment_check():
    # (a) The ';' after the CR is code: a second statement is refused.
    for bad in ("x --c\r; DROP TABLE t", "x --c\r\n; DROP TABLE t",
                "x --c\n; DROP TABLE t"):
        e = raises(catalog.CatalogError, catalog._check_fragment, "f", bad, False)
        check("';'" in str(e), "fragment %r: %s" % (bad, e))
    # A comment that runs to the end is still refused, a CR-ended one is not.
    raises(catalog.CatalogError, catalog._check_fragment, "f", "x --c", False)
    check(catalog._check_fragment("f", "x --c\r+ 1", False) == "x --c\r+ 1",
          "a CR-ended comment is a complete fragment")
    print("ok   (a) the DDL fragment check refuses 'x --c' CR '; DROP TABLE t'")


def t_placeholder_scan():
    # (b) A '?' after '--c' CR is a placeholder and is bound.
    check(sa._placeholder_positions("SELECT 1 --c\r, ?") == [15], "the ? after CR")
    check(sa._placeholder_positions("SELECT 1 --c, ?") == [], "the ? in a comment")
    check(sa._render_params("SELECT 1 --c\r, ?", [7]) == "SELECT 1 --c\r,  7",
          "the value is bound after the CR")
    # (c) The injection case. The server ends the comment at the CR and
    # then reads ", '" LF " ?" as the start of a literal that never ends.
    # The driver must see the same unterminated literal and refuse; an
    # LF-only scanner bound the value inside the server's literal.
    sql = "SELECT 1 --'\r, '\n ?"
    e = raises(SmartWireError, sa._render_params, sql, ["x' OR 1=1 --"])
    check("unterminated string literal" in str(e), str(e))
    print("ok   (b)(c) the placeholder scan binds after CR and refuses the "
          "CR injection text")


async def t_injection_sends_nothing():
    # (c) through the public API: query_params() sends nothing.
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
    try:
        await conn.query_params("SELECT 1 --'\r, '\n ?", ["x"])
    except SmartWireError as e:
        check("unterminated" in str(e), str(e))
    else:
        check(False, "query_params must refuse the CR injection text")
    check(sent == [], "nothing was sent: %r" % sent)
    print("ok   (c) query_params refuses the CR injection text, nothing sent")


def t_first_keyword_and_tx_text():
    check(sa._first_keyword("--c\rCOMMIT") == "COMMIT", "first keyword after CR")
    check(sa._first_keyword("--c\r SELECT 1") == "SELECT", "first keyword after CR")
    check(sa._first_keyword("--c COMMIT") == "", "a comment to the end")
    # The transaction text check sees a COMMIT after a CR-ended comment.
    check(sa._ends_transaction("SELECT 1 --c\r; COMMIT"), "COMMIT after CR")
    check(sa._tx_end_statements("--c\rCOMMIT") == (1, 0),
          sa._tx_end_statements("--c\rCOMMIT"))
    print("ok   the first-keyword scan and the transaction text check see "
          "COMMIT after '--c' CR")


def t_splitter_and_session_check():
    check(sa._statement_count("SELECT 1 --c\r; SELECT 2") == 2, "two statements")
    check(sa._code_positions("SELECT 1 --c\r; SELECT 2", ";") == [13], "';' at 13")
    check(sa._code_positions("SELECT 1 --c;; SELECT 2", ";") == [], "';' in comment")
    check("SET" in sa._code_only("SELECT 1 --c\rSET x"), "code after CR")
    check(sa._changes_session("SELECT 1 --c\r; SET x = 1"), "SET after CR")
    check(not sa._changes_session("SELECT 1 --c; SET x = 1"), "SET in a comment")
    print("ok   the statement splitter and the session check see the "
          "statement after '--c' CR")


def t_arrow_order_by():
    sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-arrow"))
    try:
        from smartwire_arrow import _unload
    except ImportError as exc:      # pyarrow is not installed here
        print("SKIP arrow ORDER BY check: %s" % exc)
        return
    f = _unload._has_top_level_order_by
    check(f("SELECT a FROM t --c\rORDER BY a"), "ORDER BY after CR is code")
    check(not f("SELECT a FROM t --c ORDER BY a"), "ORDER BY in a comment")
    check(not f("SELECT * FROM (SELECT a FROM t /* c */ ORDER BY a) x"),
          "a comment inside a subquery keeps the parenthesis depth")
    check(f("SELECT * FROM (SELECT a FROM t /* c */) x ORDER BY 1"),
          "the top-level ORDER BY after a subquery with a comment")
    print("ok   arrow: ORDER BY after '--c' CR is top-level; a comment keeps "
          "the parenthesis depth")


def main():
    t_fragment_check()
    t_placeholder_scan()
    asyncio.run(t_injection_sends_nothing())
    t_first_keyword_and_tx_text()
    t_splitter_and_session_check()
    t_arrow_order_by()
    print("all ok (%d checks)" % checks)


main()

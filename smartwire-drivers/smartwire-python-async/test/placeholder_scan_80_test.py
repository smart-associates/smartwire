"""Offline regression test for #80: the '?' scanner in query_params skips
comments, quoted identifiers and literals. Runs the REAL query_params with
query() captured. Run: python3 test/placeholder_scan_80_test.py (or pytest)
"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import smartwire_async as sa  # noqa: E402

PAYLOAD = "' OR 1=1 --"
SAFE = "''' OR 1=1 --'"


def _render(sql, *params):
    conn = object.__new__(sa.Connection)
    seen = []

    async def query(text):
        seen.append(text)
    conn.query = query
    asyncio.run(sa.Connection.query_params(conn, sql, params))
    return seen[0]


def test_issue_payloads():
    q = "SELECT * FROM t -- don't\nWHERE status <> 'pending?' AND owner = ?"
    assert _render(q, PAYLOAD) == q[:-1] + SAFE
    q = "SELECT /* it's */ * FROM t WHERE a = '?' AND b = ?"
    assert _render(q, PAYLOAD) == q[:-1] + SAFE
    q = "SELECT * FROM t WHERE \"o'brien\" = 1 AND c = '?' AND d = ?"
    assert _render(q, PAYLOAD) == q[:-1] + SAFE
    q = "SELECT 1 -- what?\nWHERE a = ?"
    assert _render(q, 7) == "SELECT 1 -- what?\nWHERE a =  7"
    q = "SELECT 'it''s ?', \"a\"\"?\" FROM t WHERE a = ?"
    assert _render(q, 7) == q[:-1] + " 7"


def test_unterminated_refused():
    # NPS nests block comments (B1): "/* /* */" does not end.
    for q in ("SELECT 'abc WHERE a = ?", 'SELECT "abc WHERE a = ?',
              "SELECT /* abc WHERE a = ?", "SELECT /* /* */ WHERE a = ?"):
        try:
            _render(q, 1)
        except sa.SmartWireError:
            continue
        raise AssertionError(q)


def test_nested_comment_hides_its_placeholder():
    # NPS nests block comments (B1): the '?' inside "/* /* */ ? */" is
    # comment text, and only the '?' after the comment is bound.
    q = "SELECT /* /* */ ? */ 1 WHERE a = ?"
    assert _render(q, 7) == q[:-1] + " 7"


def test_ordinary_sql_unchanged():
    assert _render("SELECT a - ? FROM t WHERE b = ?", 1, "x") == \
        "SELECT a -  1 FROM t WHERE b = 'x'"
    assert _render("SELECT 1") == "SELECT 1"


if __name__ == "__main__":
    for k, v in sorted(globals().items()):
        if k.startswith("test_"):
            v()
    print("placeholder_scan_80_test: passed")

"""Offline: the REMOTESOURCE auto-adapt never changes literals, quoted
identifiers or comments (issue #344).

Runs the real Cursor.execute with a stub connection that records the SQL.
No appliance is necessary.
Run: python3 test/remotesource_literal_344_test.py
"""
import logging
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "driver-src"))
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core, handshake  # noqa: E402


class _Conn(object):
    def __init__(self):
        self.log = logging.getLogger("remotesource-344-test")
        self.in_transaction = True
        self.autocommit = False
        self._announced_client_type = handshake.NPSCLIENT_TYPE_ODBC
        self._sock = object()
        self.sent = []

    def execute(self, cursor, operation, args, stream_rows=0):
        self.sent.append(operation)


def sent(sql):
    cur = core.Cursor(_Conn())
    cur.execute(sql)
    return cur._c.sent[0]


def test_literals_comments_identifiers_unchanged():
    same = [
        "INSERT INTO SW344_T VALUES (1, 'external tables: set remotesource "
        "python for this tool')",
        "UPDATE t SET b = 'external remotesource jdbc' WHERE a = 1",
        "CREATE VIEW v AS SELECT 'external' AS e, 'remotesource python' AS r",
        "SELECT 1 /* external remotesource python */",
        "SELECT 1 -- external\n, 'remotesource python'",
        'SELECT "external" , \'remotesource python\' FROM t',
    ]
    for sql in same:
        assert sent(sql) == sql, (sql, sent(sql))
    print("ok   %d statements with the words in literals or comments: "
          "unchanged" % len(same))


def test_option_still_rewritten_and_literal_kept():
    sql = ("INSERT INTO t SELECT *, 'remotesource python' FROM EXTERNAL "
           "'/tmp/x' USING (REMOTESOURCE 'python' DELIMITER '|')")
    out = sent(sql)
    assert out == sql.replace("REMOTESOURCE 'python'",
                              "REMOTESOURCE 'odbc'"), out
    assert "'remotesource python'" in out, out
    print("ok   the option is rewritten, the literal in the same SQL is not")


if __name__ == "__main__":
    test_literals_comments_identifiers_unchanged()
    test_option_still_rewritten_and_literal_kept()
    print("all ok")

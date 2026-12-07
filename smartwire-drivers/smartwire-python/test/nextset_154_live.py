"""Live: multi-statement SQL gives one result set per statement (#154).

Runs only when SMARTWIRE_TEST_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD or
SMARTWIRE_TEST_KERBEROS=1, SMARTWIRE_TEST_DB (default SWTEST),
SMARTWIRE_TEST_PORT (default 5480). The user must be able to create tables
in the database. The test makes only tables named SWM_154* and drops them.
Run: python3 test/nextset_154_live.py
Exit codes: 0 = every check passed on every host; 1 = a check failed;
2 = no host is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

T = "SWM_154_T"
RESULTS = {}


def _connect(host):
    args = dict(host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
                database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"),
                user=os.environ["SMARTWIRE_TEST_USER"], logLevel=40)
    if os.environ.get("SMARTWIRE_TEST_KERBEROS") == "1":
        args["kerberos"] = True
    else:
        args["password"] = os.environ["SMARTWIRE_TEST_PASSWORD"]
    return smartwire.connect(**args)


def check(host, what, ok, detail=""):
    RESULTS.setdefault(host, [0, 0])[0 if ok else 1] += 1
    print("%s %-11s %s%s" % ("ok  " if ok else "FAIL", host.split(".")[0],
                             what, "" if ok else "  [%s]" % (detail,)))


def ex(conn, sql):
    cur = conn.cursor()
    cur.execute(sql)
    return cur


def rows(cur):
    return [list(r) for r in cur.fetchall()]


def names(cur):
    return None if cur.description is None else [d[0] for d in cur.description]


def committed(obs):
    return [r[0] for r in rows(ex(obs, "SELECT a FROM %s ORDER BY a" % T))]


def raises(fn, exc_type):
    try:
        fn()
    except exc_type as exc:
        return exc
    except Exception as exc:
        return "%s: %s" % (type(exc).__name__, exc)
    return None


def run(host):
    obs = _connect(host)
    try:
        ex(obs, "DROP TABLE %s" % T)
    except core.ProgrammingError:
        pass
    ex(obs, "CREATE TABLE %s (a INTEGER) DISTRIBUTE ON (a)" % T)
    c = _connect(host)
    try:
        # 1. The issue's case.
        cur = ex(c, "SELECT 1 AS x; SELECT 'a' AS p, 'b' AS q")
        s1 = (names(cur), rows(cur))
        more = cur.nextset()
        s2 = (names(cur), rows(cur))
        check(host, "SELECT 1; SELECT 'a','b': two sets in order",
              s1 == (["X"], [[1]]) and more is True
              and s2 == (["P", "Q"], [["a", "b"]]) and cur.nextset() is None,
              (s1, more, s2))

        # 2. Update counts per statement; the dbos row path (X/Y frames).
        cur = ex(c, "INSERT INTO %s VALUES (1); INSERT INTO %s SELECT a + 1 "
                    "FROM %s; SELECT a FROM %s ORDER BY a" % (T, T, T, T))
        got = [cur.rowcount]
        cur.nextset()
        got.append(cur.rowcount)
        cur.nextset()
        got.append((names(cur), rows(cur), cur.rowcount))
        check(host, "INSERT; INSERT; SELECT: rowcount 1, 1, then rows",
              got == [1, 1, (["A"], [[1], [2]], -1)], got)

        # 3. An empty set keeps its place.
        cur = ex(c, "SELECT 1 WHERE 1=0; SELECT 2")
        a = rows(cur)
        cur.nextset()
        check(host, "SELECT ... WHERE 1=0; SELECT 2: empty set, then [2]",
              a == [] and rows(cur) == [[2]], (a,))

        # 4. Error in statement 2: raise; set 1 readable; nothing more.
        cur = c.cursor()
        err = raises(lambda: cur.execute("SELECT 7; SELECT 1/0; SELECT 8"),
                     core.ProgrammingError)
        check(host, "SELECT 7; SELECT 1/0; SELECT 8 raises",
              isinstance(err, core.ProgrammingError), err)
        check(host, "after the error: set 1 is [7], no other set",
              rows(cur) == [[7]] and cur.nextset() is None)
        check(host, "after the error: the connection is in step",
              rows(ex(c, "SELECT 42")) == [[42]])

        # 5. Autocommit: the statements before the error stay committed.
        err = raises(lambda: ex(c, "INSERT INTO %s VALUES (10); SELECT 1/0"
                                % T), core.ProgrammingError)
        check(host, "autocommit INSERT 10; SELECT 1/0: raises, row 10 "
              "committed", isinstance(err, core.ProgrammingError)
              and committed(obs) == [1, 2, 10], committed(obs))

        # 6. autocommit=False: the error fails the transaction (#146 state).
        c.autocommit = False
        cur = c.cursor()
        err = raises(lambda: cur.execute("INSERT INTO %s VALUES (20); "
                                         "SELECT 1/0" % T),
                     core.ProgrammingError)
        check(host, "tx: INSERT 20; SELECT 1/0 raises, transaction failed",
              isinstance(err, core.ProgrammingError) and c._tx_failed
              and cur.rowcount == 1, (err, c._tx_failed, cur.rowcount))
        err = raises(lambda: ex(c, "SELECT 1"), core.TransactionAbortedError)
        check(host, "tx: next statement raises TransactionAbortedError",
              isinstance(err, core.TransactionAbortedError), err)
        err = raises(c.commit, core.TransactionRolledBackError)
        check(host, "tx: commit() raises, row 20 not committed",
              isinstance(err, core.TransactionRolledBackError)
              and committed(obs) == [1, 2, 10], (err, committed(obs)))
        c.autocommit = True

        # 7. Transaction tags in the text: sets of their own, tracked.
        cur = ex(c, "BEGIN; SELECT 3; COMMIT")
        seq = [names(cur)]
        while cur.nextset():
            seq.append((names(cur), rows(cur) if cur.description else None))
        check(host, "BEGIN; SELECT 3; COMMIT: three sets, tags tracked",
              seq == [None, (["?COLUMN?"], [[3]]), (None, None)]
              and not c.in_transaction, (seq, c.in_transaction))
        ex(c, "SELECT 1; BEGIN")
        check(host, "SELECT 1; BEGIN: the BEGIN of statement 2 is tracked",
              c.in_transaction)
        c.rollback()

        # 8. Notices: all statements of the execute(); none for empty SQL.
        cur = ex(c, "SELECT 1; BEGIN; BEGIN; SELECT 2; ROLLBACK")
        n1 = list(cur.notices)
        while cur.nextset():
            pass
        ok = (len(n1) == 1 and "already a transaction in progress" in n1[0]
              and list(cur.notices) == n1 and not c.in_transaction)
        check(host, "nested BEGIN notice kept across nextset()", ok, n1)
        for sql in ("", "   "):
            cur = c.cursor()
            err = raises(lambda: cur.execute(sql), core.ProgrammingError)
            check(host, "#187 %r: ProgrammingError on the client" % sql,
                  isinstance(err, core.ProgrammingError)
                  and list(cur.notices) == [], (err, list(cur.notices)))
        cur = c.cursor()
        err = raises(lambda: cur.execute("-- comment"), Exception)
        fake = raises(cur.fetchone, core.ProgrammingError)
        check(host, "#187 comment-only: no notice, no fake row",
              err is None and list(cur.notices) == []
              and cur.description is None
              and isinstance(fake, core.ProgrammingError),
              (err, list(cur.notices), fake))
        check(host, "after empty SQL: SELECT 42 then 43 in step",
              rows(ex(c, "SELECT 42")) == [[42]]
              and rows(ex(c, "SELECT 43")) == [[43]])

        # 9. Parameters (the default ODBC session runs the describe).
        cur = c.cursor()
        cur.execute("SELECT ? AS a", (1,))
        check(host, "SELECT ? with (1,): one set [1]",
              names(cur) == ["A"] and rows(cur) == [[1]]
              and cur.nextset() is None)
        cur.execute("SELECT ? AS a; SELECT 2 AS b", (1,))
        s1 = (names(cur), rows(cur))
        more = cur.nextset()
        s2 = (names(cur), rows(cur))
        check(host, "SELECT ?; SELECT 2 with (1,): [1] then [2], no "
              "phantom row", s1 == (["A"], [[1]]) and more is True
              and s2 == (["B"], [[2]]) and cur.nextset() is None, (s1, s2))
        cur.execute("SELECT ? AS a; INSERT INTO %s VALUES (30)" % T, (1,))
        a = rows(cur)
        cur.nextset()
        check(host, "SELECT ?; INSERT: [1], rowcount 1, row 30 once",
              a == [[1]] and cur.rowcount == 1
              and committed(obs) == [1, 2, 10, 30], (a, committed(obs)))
        cur.execute("INSERT INTO %s VALUES (?); SELECT 3 AS c" % T, (40,))
        rc = cur.rowcount
        cur.nextset()
        check(host, "INSERT ?; SELECT 3: rowcount 1, then [3]",
              rc == 1 and rows(cur) == [[3]], rc)
        cur.executemany("SELECT ? AS a", [(5,), (6,)])
        check(host, "executemany SELECT ?: [6], no phantom row",
              rows(cur) == [[6]])
        cur.executemany("INSERT INTO %s VALUES (?)" % T, [(50,), (51,)])
        check(host, "executemany INSERT ?: rowcount 2, rows once",
              cur.rowcount == 2
              and committed(obs) == [1, 2, 10, 30, 40, 50, 51],
              committed(obs))
        ex(c, "DELETE FROM %s WHERE a >= 30" % T)

        # 10. Single statements unchanged.
        cur = ex(c, "SELECT a FROM %s ORDER BY a" % T)
        check(host, "single SELECT: rows, no next set",
              rows(cur) == [[1], [2], [10]] and cur.nextset() is None)
    finally:
        c.close()
        ex(obs, "DROP TABLE %s" % T)
        left = rows(ex(obs, "SELECT objname FROM _v_object_data WHERE "
                            "objname LIKE 'SWM_154%'"))
        check(host, "cleanup: no SWM_154* object left", left == [], left)
        obs.close()


def main():
    hosts = [h for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",")
             if h.strip()]
    if not hosts:
        print("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and "
              "SMARTWIRE_TEST_PASSWORD or SMARTWIRE_TEST_KERBEROS=1")
        return 2
    for host in hosts:
        try:
            run(host.strip())
        except Exception as exc:
            check(host.strip(), "run", False, "%s: %s" % (type(exc).__name__, exc))
    for host, (ok, bad) in RESULTS.items():
        print("%s: %d passed, %d failed" % (host, ok, bad))
    return 1 if any(bad for ok, bad in RESULTS.values()) else 0


if __name__ == "__main__":
    sys.exit(main())

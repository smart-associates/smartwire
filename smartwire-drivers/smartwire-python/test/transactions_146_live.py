"""Live: transactions on real appliances (issues #146 and #154).

An observer connection (autocommit) checks what is really committed.
Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_LIVE_PORT (default 5480), SMARTWIRE_LIVE_DATABASE
(default SYSTEM), SMARTWIRE_LIVE_USER, SMARTWIRE_LIVE_PASSWORD or
SMARTWIRE_LIVE_KERBEROS=1. The user must be able to create tables in the
database. The test makes only tables named SW146_* and drops them.
Run: python3 test/transactions_146_live.py
Exit codes: 0 = every check passed on every host; 1 = a check failed;
2 = no host is set.
"""
import os
import sys
import tempfile
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

T = "SW146_E2E"
DDL = "SW146_DDL"
RESULTS = {}


def _connect(host, **kw):
    args = dict(host=host, port=int(os.environ.get("SMARTWIRE_LIVE_PORT", "5480")),
                database=os.environ.get("SMARTWIRE_LIVE_DATABASE", "SYSTEM"),
                user=os.environ["SMARTWIRE_LIVE_USER"], logLevel=40)
    if os.environ.get("SMARTWIRE_LIVE_KERBEROS") == "1":
        args["kerberos"] = True
    else:
        args["password"] = os.environ["SMARTWIRE_LIVE_PASSWORD"]
    args.update(kw)
    return smartwire.connect(**args)


def check(host, what, ok, detail=""):
    RESULTS.setdefault(host, [0, 0])[0 if ok else 1] += 1
    print("%s %-11s %s%s" % ("ok  " if ok else "FAIL", host.split(".")[0],
                             what, "" if ok else "  [%s]" % (detail,)))


def ex(conn, sql, args=None):
    cur = conn.cursor()
    cur.execute(sql, args)
    return cur


def rows(obs):
    return [r[0] for r in ex(obs, "SELECT a FROM %s ORDER BY a" % T).fetchall()]


def count(conn, sql):
    return ex(conn, sql).fetchone()[0]


def expect_raise(host, what, exc_type, fn):
    try:
        fn()
    except exc_type as exc:
        check(host, what, True)
        return exc
    except Exception as exc:
        check(host, what, False, "%s: %s" % (type(exc).__name__, exc))
        return exc
    check(host, what, False, "no exception")
    return None


def run(host):
    obs = _connect(host)
    for t in (T, DDL):
        try:
            ex(obs, "DROP TABLE %s" % t)
        except core.ProgrammingError:
            pass
    ex(obs, "CREATE TABLE %s (a INTEGER) DISTRIBUTE ON (a)" % T)
    c = _connect(host)
    try:
        # 0. autocommit=True is the default and unchanged.
        check(host, "autocommit is the default", c.autocommit is True)
        ex(c, "INSERT INTO %s VALUES (1)" % T)
        check(host, "autocommit: the row is visible at once", rows(obs) == [1], rows(obs))
        c.rollback()
        check(host, "autocommit: rollback() undoes nothing", rows(obs) == [1], rows(obs))
        check(host, "autocommit: no transaction open", not c.in_transaction)

        # 1. rollback, commit, and the transactions after them (#146).
        c.autocommit = False
        ex(c, "INSERT INTO %s VALUES (2)" % T)
        check(host, "uncommitted row is invisible to another session", rows(obs) == [1], rows(obs))
        c.rollback()
        check(host, "rollback() removes the row", rows(obs) == [1], rows(obs))
        ex(c, "INSERT INTO %s VALUES (3)" % T)
        c.commit()
        check(host, "commit() makes the row visible", rows(obs) == [1, 3], rows(obs))
        check(host, "no transaction open after commit()", not c.in_transaction)
        ex(c, "INSERT INTO %s VALUES (4)" % T)
        check(host, "SECOND transaction: row invisible before commit", rows(obs) == [1, 3], rows(obs))
        c.rollback()
        check(host, "SECOND transaction: rollback() removes the row (#146)", rows(obs) == [1, 3], rows(obs))
        ex(c, "INSERT INTO %s VALUES (5)" % T)
        c.commit()
        check(host, "THIRD transaction: commit() makes the row visible", rows(obs) == [1, 3, 5], rows(obs))
        ex(c, "INSERT INTO %s VALUES (6)" % T)
        c.rollback()
        check(host, "FOURTH transaction: rollback() removes the row", rows(obs) == [1, 3, 5], rows(obs))

        # 2. Parameters (the driver's prepared-statement form).
        ex(c, "INSERT INTO %s VALUES (?)" % T, (7,))
        c.cursor().executemany("INSERT INTO %s VALUES (?)" % T, [(8,), (9,)])
        check(host, "parameter rows invisible before commit", rows(obs) == [1, 3, 5], rows(obs))
        c.rollback()
        check(host, "parameter rows roll back", rows(obs) == [1, 3, 5], rows(obs))
        cur = ex(c, "SELECT COUNT(*) FROM %s WHERE a > ?" % T, (0,))
        check(host, "SELECT with a parameter in a transaction", cur.fetchone()[0] == 3)
        c.rollback()

        # 3. A failed statement (#154).
        ex(c, "INSERT INTO %s VALUES (10)" % T)
        expect_raise(host, "the failing statement raises ProgrammingError",
                     core.ProgrammingError, lambda: ex(c, "SELECT 1/0"))
        e = expect_raise(host, "next statement raises TransactionAbortedError",
                         core.TransactionAbortedError,
                         lambda: ex(c, "INSERT INTO %s VALUES (11)" % T))
        check(host, "the error says: call rollback()", e is not None and "rollback()" in str(e), e)
        expect_raise(host, "commit() of the failed transaction raises TransactionRolledBackError",
                     core.TransactionRolledBackError, c.commit)
        check(host, "nothing of the failed transaction is committed", rows(obs) == [1, 3, 5], rows(obs))
        ex(c, "INSERT INTO %s VALUES (12)" % T)
        c.commit()
        check(host, "after the failure, the next transaction commits", rows(obs) == [1, 3, 5, 12], rows(obs))

        # 4. Recovery by rollback().
        ex(c, "INSERT INTO %s VALUES (13)" % T)
        expect_raise(host, "failing statement", core.ProgrammingError, lambda: ex(c, "SELECT 1/0"))
        c.rollback()
        ex(c, "INSERT INTO %s VALUES (14)" % T)
        c.commit()
        check(host, "rollback() recovers a failed transaction", rows(obs) == [1, 3, 5, 12, 14], rows(obs))

        # 5. The server state is the authority: bypass the client refusal
        # and send a statement into the aborted transaction.
        ex(c, "INSERT INTO %s VALUES (15)" % T)
        expect_raise(host, "failing statement", core.ProgrammingError, lambda: ex(c, "SELECT 1/0"))
        c._tx_failed = False
        e = expect_raise(host, "server tag *ABORT STATE* raises TransactionAbortedError",
                         core.TransactionAbortedError,
                         lambda: ex(c, "INSERT INTO %s VALUES (16)" % T))
        c.rollback()
        check(host, "nothing of the aborted transaction is committed",
              rows(obs) == [1, 3, 5, 12, 14], rows(obs))

        # 6. GROOM is refused in a transaction; rollback recovers.
        expect_raise(host, "GROOM in a transaction raises the server error",
                     core.ProgrammingError, lambda: ex(c, "GROOM TABLE %s" % T))
        expect_raise(host, "after the refused GROOM: TransactionAbortedError",
                     core.TransactionAbortedError, lambda: ex(c, "SELECT 1"))
        c.rollback()
        check(host, "rollback() recovers after a refused GROOM", count(c, "SELECT 1") == 1)
        c.rollback()

        # 7. DDL rolls back.
        ex(c, "CREATE TABLE %s (a INTEGER)" % DDL)
        c.rollback()
        check(host, "CREATE TABLE rolls back",
              count(obs, "SELECT COUNT(*) FROM _v_table WHERE tablename='%s'" % DDL) == 0)

        # 8. An external-table load is part of the transaction.
        fd, path = tempfile.mkstemp(suffix=".csv", prefix="sw146_")
        try:
            with os.fdopen(fd, "w") as f:
                f.write("20\n21\n")
            cur = ex(c, "INSERT INTO %s SELECT * FROM EXTERNAL '%s' (a INTEGER) "
                        "USING (REMOTESOURCE 'odbc' DELIMITER ',')" % (T, path))
            check(host, "external-table load inserts 2 rows", cur.rowcount == 2, cur.rowcount)
            check(host, "external-table rows invisible before commit",
                  rows(obs) == [1, 3, 5, 12, 14], rows(obs))
            c.rollback()
            check(host, "external-table load rolls back", rows(obs) == [1, 3, 5, 12, 14], rows(obs))
        finally:
            os.unlink(path)

        # 9. BEGIN/COMMIT/ROLLBACK as SQL text are followed.
        ex(c, "INSERT INTO %s VALUES (22)" % T)
        ex(c, "COMMIT")
        check(host, "COMMIT as SQL text commits and ends the transaction",
              rows(obs) == [1, 3, 5, 12, 14, 22] and not c.in_transaction, rows(obs))
        ex(c, "INSERT INTO %s VALUES (23)" % T)
        ex(c, "ROLLBACK WORK")
        check(host, "ROLLBACK WORK as SQL text rolls back",
              rows(obs) == [1, 3, 5, 12, 14, 22] and not c.in_transaction, rows(obs))
        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always")
            ex(c, "INSERT INTO %s VALUES (24); COMMIT; INSERT INTO %s VALUES (25)" % (T, T))
        check(host, "COMMIT in mid-text warns",
              any("rollback() cannot undo" in str(w.message) for w in caught))
        c.rollback()
        check(host, "the statement after a mid-text COMMIT ran in autocommit",
              rows(obs) == [1, 3, 5, 12, 14, 22, 24, 25], rows(obs))

        # 10. A nested BEGIN as SQL text gives a notice and keeps the transaction.
        ex(c, "INSERT INTO %s VALUES (26)" % T)
        cur = ex(c, "BEGIN")
        check(host, "nested BEGIN: notice, transaction stays open",
              c.in_transaction and any("already" in n for n in cur.notices), cur.notices)
        c.rollback()
        check(host, "nested BEGIN: rollback() removes the row",
              rows(obs) == [1, 3, 5, 12, 14, 22, 24, 25], rows(obs))

        # 11. autocommit=True commits the open transaction.
        ex(c, "INSERT INTO %s VALUES (27)" % T)
        c.autocommit = True
        check(host, "autocommit=True commits the open transaction",
              27 in rows(obs) and not c.in_transaction, rows(obs))
        ex(c, "INSERT INTO %s VALUES (28)" % T)
        check(host, "autocommit again: the row is visible at once", 28 in rows(obs), rows(obs))

        # 12. autocommit=True on a failed transaction rolls back and raises.
        c.autocommit = False
        ex(c, "INSERT INTO %s VALUES (29)" % T)
        expect_raise(host, "failing statement", core.ProgrammingError, lambda: ex(c, "SELECT 1/0"))
        expect_raise(host, "autocommit=True on a failed transaction raises",
                     core.TransactionRolledBackError, lambda: setattr(c, "autocommit", True))
        check(host, "the failed transaction is rolled back, autocommit stays False",
              29 not in rows(obs) and c.autocommit is False and not c.in_transaction)

        # 12b. COMMIT as SQL text in a failed transaction acts as commit().
        for text in ("COMMIT", "COMMIT WORK"):
            ex(c, "INSERT INTO %s VALUES (40)" % T)
            expect_raise(host, "failing statement", core.ProgrammingError, lambda: ex(c, "SELECT 1/0"))
            e = expect_raise(host, "SQL text %s in a failed transaction raises "
                             "TransactionRolledBackError" % text,
                             core.TransactionRolledBackError, lambda: ex(c, text))
            check(host, "%s: sqlstate 40000, transaction closed, nothing committed" % text,
                  e is not None and getattr(e, "sqlstate", None) == "40000"
                  and not c.in_transaction and not c._tx_failed and 40 not in rows(obs),
                  (getattr(e, "sqlstate", None), c.in_transaction, rows(obs)))
        ex(c, "INSERT INTO %s VALUES (41)" % T)
        c.commit()
        check(host, "after SQL-text COMMIT of a failed transaction, the next one commits",
              41 in rows(obs), rows(obs))

        # 12c. b"ROLLBACK" ends a failed transaction.
        ex(c, "INSERT INTO %s VALUES (42)" % T)
        expect_raise(host, "failing statement", core.ProgrammingError, lambda: ex(c, "SELECT 1/0"))
        ex(c, b"ROLLBACK")
        check(host, "b'ROLLBACK' ends the failed transaction",
              not c.in_transaction and not c._tx_failed and 42 not in rows(obs), rows(obs))

        # 13. close() with an open transaction rolls back.
        ex(c, "INSERT INTO %s VALUES (30)" % T)
        c.close()
        c = None
        check(host, "close() with an open transaction: rolled back", 30 not in rows(obs), rows(obs))

        # 14. A PYTHON session: the version probe runs before BEGIN, never
        # inside the transaction; an external-table load in the
        # transaction works and rolls back.
        from smartwire import handshake
        saved = handshake.ANNOUNCED_CLIENT_TYPE
        handshake.ANNOUNCED_CLIENT_TYPE = handshake.NPSCLIENT_TYPE_PYTHON
        try:
            c = _connect(host)
        finally:
            handshake.ANNOUNCED_CLIENT_TYPE = saved
        c.autocommit = False
        ex(c, "INSERT INTO %s VALUES (50)" % T)
        major = getattr(c, "_nps_major_version", None)
        check(host, "PYTHON session: version probed before the first BEGIN",
              isinstance(major, int) and major > 0, major)
        fd, path = tempfile.mkstemp(suffix=".csv", prefix="sw146_")
        try:
            with os.fdopen(fd, "w") as f:
                f.write("51\n")
            ex(c, "INSERT INTO %s SELECT * FROM EXTERNAL '%s' (a INTEGER) "
                  "USING (REMOTESOURCE 'python' DELIMITER ',')" % (T, path))
            check(host, "PYTHON session: external load in the transaction",
                  not c._tx_failed and c.in_transaction)
            c.rollback()
            check(host, "PYTHON session: rollback removes both rows",
                  50 not in rows(obs) and 51 not in rows(obs), rows(obs))
        finally:
            os.unlink(path)
        c.close()
        c = None

        # 15. A client-side #37 refusal of an unload file does not fail
        # the transaction: the server statement succeeded.
        root = tempfile.mkdtemp(prefix="sw146_root_")
        outside = tempfile.mkdtemp(prefix="sw146_out_")
        try:
            c = _connect(host, local_data_dir=root)
            c.autocommit = False
            ex(c, "INSERT INTO %s VALUES (60)" % T)
            expect_raise(host, "unload outside local_data_dir is refused",
                         core.ProgrammingError,
                         lambda: ex(c, "CREATE EXTERNAL TABLE '%s/x.csv' USING "
                                       "(REMOTESOURCE 'odbc' DELIMITER ',') AS "
                                       "SELECT 1 AS a" % outside))
            check(host, "the refusal does not mark the transaction failed",
                  c.in_transaction and not c._tx_failed,
                  (c.in_transaction, c._tx_failed))
            ex(c, "INSERT INTO %s VALUES (61)" % T)
            c.commit()
            check(host, "after the refusal, the transaction commits",
                  60 in rows(obs) and 61 in rows(obs), rows(obs))
            check(host, "no file is written outside local_data_dir",
                  os.listdir(outside) == [], os.listdir(outside))
            c.close()
            c = None
        finally:
            import shutil
            shutil.rmtree(root, ignore_errors=True)
            shutil.rmtree(outside, ignore_errors=True)

        # 16. The server ends an idle session with an open transaction
        # (DROP SESSION from the observer): every later call raises
        # ConnectionClosedError, never TransactionAbortedError.
        c = _connect(host)
        c.autocommit = False
        ex(c, "INSERT INTO %s VALUES (70)" % T)
        sid = ex(c, "SELECT CURRENT_SID").fetchone()[0]
        ex(obs, "DROP SESSION %d" % int(sid))
        for what, fn in (("next statement", lambda: ex(c, "INSERT INTO %s VALUES (71)" % T)),
                         ("statement after that", lambda: ex(c, "SELECT 1")),
                         ("commit()", c.commit), ("rollback()", c.rollback)):
            try:
                fn()
            except core.TransactionAbortedError as exc:
                check(host, "dropped session: %s raises a connection error" % what,
                      False, "TransactionAbortedError: %s" % exc)
            except (core.InterfaceError, OSError) as exc:
                check(host, "dropped session: %s raises a connection error" % what,
                      what == "next statement" or isinstance(exc, core.ConnectionClosedError),
                      "%s: %s" % (type(exc).__name__, exc))
            else:
                check(host, "dropped session: %s raises a connection error" % what,
                      False, "no exception")
        check(host, "dropped session: flags clear",
              not c.in_transaction and not c._tx_failed)
        check(host, "dropped session: nothing committed",
              70 not in rows(obs) and 71 not in rows(obs), rows(obs))
        c = None
    finally:
        if c is not None:
            try:
                c.close()
            except Exception:
                pass
        for t in (T, DDL):
            try:
                ex(obs, "DROP TABLE %s" % t)
            except core.ProgrammingError:
                pass
        obs.close()


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_LIVE_HOSTS", "").split(",")
             if h.strip()]
    if not hosts:
        print("SMARTWIRE_LIVE_HOSTS is not set: nothing ran")
        return 2
    for h in hosts:
        try:
            run(h)
        except Exception as exc:
            check(h, "the run ended with an exception", False,
                  "%s: %s" % (type(exc).__name__, exc))
    failed = 0
    for h, (p, f) in RESULTS.items():
        print("%s: %d passed, %d failed" % (h, p, f))
        failed += f
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

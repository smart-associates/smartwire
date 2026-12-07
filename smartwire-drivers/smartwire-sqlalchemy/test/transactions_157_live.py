"""Live: SQLAlchemy transactions on real appliances (issue #157).

A second engine (AUTOCOMMIT) reads what is really committed. Runs the
dialect from ../driver-src with the driver from
../../smartwire-python/driver-src, on SQLAlchemy 1.4 or 2.0.
Environment (the pattern of the JDBC TransactionsE2E):
  SMARTWIRE_TEST_HOSTS     comma-separated appliances
  SMARTWIRE_TEST_USER      NPS user
  SMARTWIRE_TEST_PASSWORD  password, or
  SMARTWIRE_TEST_KERBEROS  1 = use the ticket in KRB5CCNAME
  SMARTWIRE_TEST_DB        a database where the user may CREATE TABLE
                           (default SWTEST)
  SMARTWIRE_TEST_PORT      default 5480
The test makes only the table SWQ_157_TX and drops it.
Run: python3 test/transactions_157_live.py
Exit codes: 0 = every check passed on every host; 1 = a check failed;
2 = no host is set.
"""
import os
import sys
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python",
                                "driver-src"))
warnings.simplefilter("ignore")

import sqlalchemy as sa  # noqa: E402
from sqlalchemy import exc as sa_exc  # noqa: E402
from sqlalchemy.dialects import registry  # noqa: E402
from sqlalchemy.orm import Session  # noqa: E402

import smartwire  # noqa: E402

registry.register("smartwire", "smartwire_sqlalchemy.smartwire",
                  "NetezzaDialect_smartwire")
SA2 = sa.__version__.startswith("2.")
T = "SWQ_157_TX"
RESULTS = {}

try:
    from sqlalchemy.orm import declarative_base
except ImportError:  # SQLAlchemy 1.3
    from sqlalchemy.ext.declarative import declarative_base
Base = declarative_base()


class Row(Base):
    __tablename__ = T.lower()
    a = sa.Column(sa.Integer, primary_key=True)


def check(host, what, ok, detail=""):
    RESULTS.setdefault(host, [0, 0])[0 if ok else 1] += 1
    print("%s %-11s %s%s" % ("ok  " if ok else "FAIL", host.split(".")[0],
                             what, "" if ok else "  [%s]" % detail))


def engine(host, **kw):
    krb = os.environ.get("SMARTWIRE_TEST_KERBEROS") == "1"
    url = sa.engine.URL.create(
        "smartwire", username=os.environ["SMARTWIRE_TEST_USER"],
        password=None if krb else os.environ["SMARTWIRE_TEST_PASSWORD"],
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ.get("SMARTWIRE_TEST_DB", "SWTEST"))
    args = {"logLevel": 40}
    if krb:
        args["kerberos"] = True
    if not SA2:
        kw.setdefault("future", True)
    return sa.create_engine(url, connect_args=args, **kw)


def raw(conn):
    fairy = conn.connection
    return getattr(fairy, "dbapi_connection", None) or fairy.connection


def run_host(host):
    obs = engine(host, isolation_level="AUTOCOMMIT")

    def seen():
        with obs.connect() as c:
            return sorted(r[0] for r in c.exec_driver_sql(
                "SELECT a FROM %s" % T).fetchall())

    def clear():
        with obs.connect() as c:
            c.exec_driver_sql("DELETE FROM %s" % T)

    eng = engine(host, pool_size=1, max_overflow=0)
    try:
        with obs.connect() as c:
            if c.exec_driver_sql("SELECT count(*) FROM _v_table WHERE "
                                 "tablename = '%s'" % T).scalar():
                c.exec_driver_sql("DROP TABLE %s" % T)
            c.exec_driver_sql("CREATE TABLE %s (a INTEGER) "
                              "DISTRIBUTE ON (a)" % T)
            # AUTOCOMMIT on create_engine: work without commit() stays.
            c.exec_driver_sql("INSERT INTO %s VALUES (99)" % T)
            check(host, "create_engine AUTOCOMMIT: connection reports it",
                  c.get_isolation_level() == "AUTOCOMMIT",
                  c.get_isolation_level())
        check(host, "create_engine AUTOCOMMIT: insert without commit stays",
              seen() == [99], seen())
        clear()

        with eng.connect() as c:
            first = raw(c)
            check(host, "fresh checkout: no open transaction, autocommit off",
                  not first.in_transaction and not first.autocommit,
                  "in_transaction=%s autocommit=%s"
                  % (first.in_transaction, first.autocommit))
            check(host, "default isolation level is SERIALIZABLE",
                  c.get_isolation_level() == "SERIALIZABLE",
                  c.get_isolation_level())

        # 1. engine.begin(): commit, then a raise rolls back.
        with eng.begin() as c:
            c.exec_driver_sql("INSERT INTO %s VALUES (1)" % T)
        try:
            with eng.begin() as c:
                c.exec_driver_sql("INSERT INTO %s VALUES (2)" % T)
                raise RuntimeError("boom")
        except RuntimeError:
            pass
        check(host, "engine.begin: commit, then rollback on raise",
              seen() == [1], seen())
        clear()

        # 2. Session commit and rollback.
        s = Session(eng)
        s.execute(sa.text("INSERT INTO %s VALUES (3)" % T))
        s.commit()
        s.execute(sa.text("INSERT INTO %s VALUES (4)" % T))
        s.rollback()
        s.close()
        check(host, "Session: commit, then rollback", seen() == [3], seen())
        clear()

        # 3. Five transactions in a row on one pooled connection.
        same = True
        for v, act in [(1, "commit"), (2, "rollback"), (3, "commit"),
                       (4, "rollback"), (5, "commit")]:
            with eng.connect() as c:
                same = same and raw(c) is first
                c.exec_driver_sql("INSERT INTO %s VALUES (%d)" % (T, v))
                getattr(c, act)()
        check(host, "5 transactions on one pooled connection",
              seen() == [1, 3, 5] and same, "%s same=%s" % (seen(), same))
        clear()

        # 4. An error inside engine.begin(): the block raises, nothing stays.
        after = None
        try:
            with eng.begin() as c:
                c.exec_driver_sql("INSERT INTO %s VALUES (10)" % T)
                try:
                    c.exec_driver_sql("SELECT 1/0")
                except sa_exc.DBAPIError:
                    pass
                try:
                    c.exec_driver_sql("INSERT INTO %s VALUES (11)" % T)
                    after = "passed"
                except sa_exc.DBAPIError as e:
                    after = type(e.orig).__name__
            raised = None
        except sa_exc.DBAPIError as e:
            raised = type(e.orig).__name__
        check(host, "error in engine.begin: next statement raises",
              after == "TransactionAbortedError", after)
        check(host, "error in engine.begin: commit raises",
              raised == "TransactionRolledBackError", raised)
        check(host, "error in engine.begin: nothing committed",
              seen() == [], seen())

        # 5. AUTOCOMMIT execution option, then the pool resets it.
        with eng.connect() as c:
            ac = c.execution_options(isolation_level="AUTOCOMMIT")
            ac.exec_driver_sql("INSERT INTO %s VALUES (20)" % T)
            check(host, "AUTOCOMMIT option: committed while open",
                  seen() == [20], seen())
        with eng.connect() as c:
            r = raw(c)
            check(host, "AUTOCOMMIT option: pool return resets it, opens "
                  "no transaction",
                  r is first and not r.autocommit and not r.in_transaction,
                  "autocommit=%s in_transaction=%s"
                  % (r.autocommit, r.in_transaction))
            c.exec_driver_sql("INSERT INTO %s VALUES (21)" % T)
            c.rollback()
        check(host, "AUTOCOMMIT option: later rollback still works",
              seen() == [20], seen())
        clear()

        # 5b. AUTOCOMMIT, pool return, AUTOCOMMIT again (the #146 review):
        # the pool return must open no transaction for the next user.
        for v in (22, 23, 24):
            with eng.connect() as c:
                c.execution_options(isolation_level="AUTOCOMMIT") \
                    .exec_driver_sql("INSERT INTO %s VALUES (%d)" % (T, v))
        check(host, "AUTOCOMMIT x3 across pool returns: every write stays",
              seen() == [22, 23, 24], seen())
        clear()

        # 6. Pool return after a failed transaction, without rollback().
        with eng.connect() as c:
            c.exec_driver_sql("INSERT INTO %s VALUES (30)" % T)
            try:
                c.exec_driver_sql("SELECT 1/0")
            except sa_exc.DBAPIError:
                pass
            invalidated = c.invalidated
        with eng.connect() as c:
            r = raw(c)
            v = c.exec_driver_sql("SELECT 42").scalar()
            c.exec_driver_sql("INSERT INTO %s VALUES (31)" % T)
            c.commit()
        check(host, "pool return after failed tx: kept, rolled back, usable",
              r is first and not invalidated and v == 42 and seen() == [31],
              "same=%s invalidated=%s v=%s seen=%s"
              % (r is first, invalidated, v, seen()))
        clear()

        # 7. Session with an error after a flush.
        s = Session(eng)
        s.add(Row(a=40))
        s.commit()
        s.add(Row(a=41))
        s.flush()
        try:
            s.execute(sa.text("SELECT 1/0"))
        except sa_exc.DBAPIError:
            pass
        try:
            s.commit()
            committed = "commit raised nothing"
        except sa_exc.DBAPIError as e:
            committed = type(e.orig).__name__
        s.rollback()
        s.add(Row(a=42))
        s.commit()
        s.close()
        check(host, "Session flush then error: commit raises",
              committed == "TransactionRolledBackError", committed)
        check(host, "Session flush then error: rollback, next commit works",
              seen() == [40, 42], seen())
        clear()

        # 9. #186: the server ends the pooled session (DROP SESSION from the
        # observer). The next statement is a disconnect: SQLAlchemy drops the
        # connection, and the next checkout gets a new session.
        with eng.connect() as c:
            dead = raw(c)
            sid = c.exec_driver_sql("SELECT current_sid").scalar()
            c.rollback()
        with obs.connect() as c:
            c.exec_driver_sql("DROP SESSION %d" % int(sid))
        err = inval = None
        with eng.connect() as c:
            try:
                c.exec_driver_sql("SELECT 1")
            except sa_exc.DBAPIError as e:
                err, inval = type(e.orig).__name__, e.connection_invalidated
        check(host, "#186 dropped session: error is a disconnect",
              err == "ConnectionClosedError" and inval,
              "error=%s invalidated=%s" % (err, inval))
        with eng.connect() as c:
            r = raw(c)
            v = c.exec_driver_sql("SELECT 43").scalar()
            sid2 = c.exec_driver_sql("SELECT current_sid").scalar()
            c.rollback()
        check(host, "#186 dropped session: next checkout is a new session",
              r is not dead and v == 43 and sid2 != sid,
              "new=%s v=%s sid=%s->%s" % (r is not dead, v, sid, sid2))

        # 8. SQLAlchemy 1.4 legacy engine: library autocommit for DML.
        if not SA2:
            leg = engine(host, future=False, pool_size=1, max_overflow=0)
            with leg.connect() as c:
                c.execute(sa.text("INSERT INTO %s VALUES (50)" % T))
                tx = c.begin()
                c.execute(sa.text("INSERT INTO %s VALUES (51)" % T))
                tx.rollback()
                tx = c.begin()
                c.execute(sa.text("INSERT INTO %s VALUES (52)" % T))
                tx.commit()
            leg.dispose()
            check(host, "1.4 legacy engine: autocommit DML, begin/rollback",
                  seen() == [50, 52], seen())
        check(host, "the pool kept one connection",
              eng.pool.checkedin() == 1, eng.pool.status())
    finally:
        eng.dispose()
        with obs.connect() as c:
            c.exec_driver_sql("COMMIT")  # no-op unless AUTOCOMMIT failed
            if c.exec_driver_sql("SELECT count(*) FROM _v_table WHERE "
                                 "tablename = '%s'" % T).scalar():
                c.exec_driver_sql("DROP TABLE %s" % T)
                c.exec_driver_sql("COMMIT")
            left = c.exec_driver_sql(
                "SELECT count(*) FROM _v_object_data WHERE objname LIKE "
                "'SWQ_157%'").scalar()
        obs.dispose()
        check(host, "cleanup: no SWQ_157 object remains", left == 0, left)


def main():
    hosts = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS",
                                               "").split(",") if h.strip()]
    if not hosts:
        print("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and "
              "SMARTWIRE_TEST_PASSWORD or SMARTWIRE_TEST_KERBEROS=1")
        return 2
    print("sqlalchemy", sa.__version__, "smartwire", smartwire.__version__)
    for h in hosts:
        try:
            run_host(h)
        except Exception as exc:  # report the host, then go on
            check(h, "run", False, "%s: %s" % (type(exc).__name__, exc))
    bad = 0
    for h, (ok, fail) in RESULTS.items():
        print("%s: %d passed, %d failed" % (h, ok, fail))
        bad += fail
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

"""Live: the fixes #242, #243, #231, #230 and #282 on real appliances.

The lost connection during COMMIT (#242) and the COMMIT answered with
the tag ROLLBACK (#243) are proven offline with a fake server only: a
live socket is never closed under a query (#188), and NPS answers the
COMMIT of a failed transaction with the tag COMMIT. This script proves
that the normal paths still work and that the known outcomes raise.

Runs only when SMARTWIRE_LIVE_HOSTS is set (comma-separated host names).
Other variables: SMARTWIRE_LIVE_PORT (default 5480),
SMARTWIRE_LIVE_DATABASE (default SWTEST), SMARTWIRE_LIVE_USER,
SMARTWIRE_LIVE_PASSWORD. The test makes only tables named SW242_* and
drops them. Run: python3 test/batch_242_live.py
Exit codes: 0 = every check passed on every host; 1 = a check failed;
2 = no host is set.
"""
import os
import ssl
import sys
import tempfile
import warnings

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402

T = "SW242_T"
L = "SW242_LOAD"
RESULTS = {}


def _connect(host, **kw):
    args = dict(host=host,
                port=int(os.environ.get("SMARTWIRE_LIVE_PORT", "5480")),
                database=os.environ.get("SMARTWIRE_LIVE_DATABASE", "SWTEST"),
                user=os.environ["SMARTWIRE_LIVE_USER"],
                password=os.environ["SMARTWIRE_LIVE_PASSWORD"], logLevel=40)
    args.update(kw)
    return smartwire.connect(**args)


def check(host, what, ok, detail=""):
    RESULTS.setdefault(host, [0, 0])[0 if ok else 1] += 1
    print("%s %-6s %s%s" % ("ok  " if ok else "FAIL", host.split(".")[0][-6:],
                            what, "" if ok else "  [%s]" % (detail,)))


def ex(conn, sql):
    cur = conn.cursor()
    cur.execute(sql)
    return cur


def rows(obs, table=T):
    return [r[0] for r in
            ex(obs, "SELECT a FROM %s ORDER BY a" % table).fetchall()]


def expect(host, what, exc_type, fn, text=None):
    try:
        fn()
    except exc_type as exc:
        check(host, what, text is None or text in str(exc), str(exc))
        return exc
    except Exception as exc:
        check(host, what, False, "%s: %s" % (type(exc).__name__, exc))
        return exc
    check(host, what, False, "no exception")
    return None


def run_transactions(host, obs):
    ex(obs, "CREATE TABLE %s (a INT) DISTRIBUTE ON RANDOM" % T)
    c = _connect(host)
    c.autocommit = False
    # #242: the normal commit() path still commits.
    ex(c, "INSERT INTO %s VALUES (1)" % T)
    c.commit()
    check(host, "#242 commit() commits", rows(obs) == [1], rows(obs))
    # #242: a known failed transaction stays TransactionRolledBackError.
    ex(c, "INSERT INTO %s VALUES (2)" % T)
    expect(host, "#242 failed statement raises", smartwire.ProgrammingError,
           lambda: ex(c, "SELECT 1/0"))
    exc = expect(host, "#242 commit() of a failed tx: 40000 rolled back",
                 smartwire.TransactionRolledBackError, c.commit,
                 "rolled back")
    check(host, "#242 sqlstate 40000, not 08007",
          getattr(exc, "sqlstate", None) == "40000"
          and not isinstance(exc, smartwire.CommitOutcomeUnknownError),
          repr(exc))
    check(host, "#242 nothing of the failed tx committed",
          rows(obs) == [1], rows(obs))
    # #243: COMMIT, COMMIT WORK and END as SQL text commit, no false alarm.
    for n, text in ((3, "COMMIT"), (4, "commit work")):
        try:
            ex(c, "INSERT INTO %s VALUES (%d)" % (T, n))
            cur = ex(c, text)
            check(host, "#243 %r as SQL text commits" % text,
                  n in rows(obs) and not c.in_transaction,
                  (rows(obs), c._last_tx_tag, cur.notices))
        except Exception as exc:
            check(host, "#243 %r as SQL text commits" % text, False,
                  "%s: %s" % (type(exc).__name__, exc))
            try:
                c.rollback()
            except Exception:
                pass
    # END is not NPS SQL (syntax error on 7.2 and 11.2); the driver counts
    # it as COMMIT only for the cross-driver rule.
    ex(c, "INSERT INTO %s VALUES (5)" % T)
    expect(host, "#243 'END' is a syntax error on NPS",
           smartwire.ProgrammingError, lambda: ex(c, "END"), "END")
    c.rollback()
    # #243: multi-statement text with COMMIT.
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        try:
            ex(c, "INSERT INTO %s VALUES (6); COMMIT" % T)
            check(host, "#243 'INSERT; COMMIT' text commits",
                  6 in rows(obs) and not c.in_transaction, rows(obs))
        except Exception as exc:
            check(host, "#243 'INSERT; COMMIT' text commits", False, exc)
    # Review SHOULD1: NPS accepts a nested comment, which the driver's
    # splitter refuses. The text commits; no false 40000.
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        try:
            ex(c, "INSERT INTO %s VALUES (12)" % T)
            ex(c, "COMMIT; /* a /* b */ */ ROLLBACK")
            check(host, "#243 nested comment text: commits, no 40000",
                  12 in rows(obs) and not c.in_transaction, rows(obs))
        except Exception as exc:
            check(host, "#243 nested comment text: commits, no 40000",
                  False, "%s: %s" % (type(exc).__name__, exc))
    # #243: text COMMIT of a failed transaction still raises.
    ex(c, "INSERT INTO %s VALUES (7)" % T)
    expect(host, "#243 failed statement raises", smartwire.ProgrammingError,
           lambda: ex(c, "SELECT 1/0"))
    expect(host, "#243 text COMMIT of a failed tx raises 40000",
           smartwire.TransactionRolledBackError, lambda: ex(c, "COMMIT"),
           "rolled back")
    check(host, "#243 nothing of the failed tx committed",
          7 not in rows(obs), rows(obs))
    # #282: the server's own "COMMIT ignored" answer. The driver normally
    # refuses the COMMIT of a failed transaction before the send, so the
    # test hides the failure from the driver to reach the server.
    for n, name, fn in ((9, "commit()", lambda: c.commit()),
                        (10, "COMMIT text", lambda: ex(c, "COMMIT")),
                        (11, "COMMIT WORK text",
                         lambda: ex(c, "COMMIT WORK"))):
        ex(c, "INSERT INTO %s VALUES (%d)" % (T, n))
        expect(host, "#282 failed statement raises (%s)" % name,
               smartwire.ProgrammingError, lambda: ex(c, "SELECT 1/0"))
        c._tx_failed = False
        exc = expect(host, "#282 %s answered 'COMMIT ignored': 40000"
                     % name, smartwire.TransactionRolledBackError, fn,
                     "COMMIT ignored")
        check(host, "#282 %s: sqlstate 40000, tx ended" % name,
              getattr(exc, "sqlstate", None) == "40000"
              and not c.in_transaction, (repr(exc), c.in_transaction))
        check(host, "#282 %s: nothing committed" % name,
              n not in rows(obs), rows(obs))
    # #242: autocommit=True path through commit() of an open tx.
    ex(c, "INSERT INTO %s VALUES (8)" % T)
    c.autocommit = True
    check(host, "#242 autocommit=True commits the open tx",
          8 in rows(obs), rows(obs))
    c.close()


def run_security_level(host):
    for bad in (-1, True, 4, "2"):
        expect(host, "#231 securityLevel=%r refused" % (bad,),
               smartwire.ProgrammingError,
               lambda: _connect(host, securityLevel=bad), "securityLevel")
    for good in (2, 3):
        try:
            c = _connect(host, securityLevel=good)
            tls = isinstance(c._usock, ssl.SSLSocket)
            v = ex(c, "SELECT 1").fetchone()[0]
            check(host, "#231 securityLevel=%d: TLS, SELECT 1" % good,
                  tls and v == 1, (tls, v))
            c.close()
        except Exception as exc:
            check(host, "#231 securityLevel=%d connects" % good, False,
                  "%s: %s" % (type(exc).__name__, exc))


def run_load(host, obs):
    ex(obs, "CREATE TABLE %s (a INT, b VARCHAR(10)) DISTRIBUTE ON RANDOM"
       % L)
    with tempfile.TemporaryDirectory() as tmp:
        inside = os.path.join(tmp, "in")
        os.mkdir(inside)
        src = os.path.join(inside, "u1.csv")
        with open(src, "w") as f:
            f.write("1,a\n2,b\n")
        outside = os.path.join(tmp, "out.csv")
        with open(outside, "w") as f:
            f.write("3,c\n")
        c = _connect(host, local_data_dir=inside)
        sql = ("INSERT INTO %s SELECT * FROM EXTERNAL '%s' (a INT, b "
               "VARCHAR(10)) USING (REMOTESOURCE 'python' DELIMITER ',')")
        try:
            cur = ex(c, sql % (L, src))
            logs = [n for n in os.listdir(inside) if n.endswith(".nzlog")]
            check(host, "#230 load inside local_data_dir: no error",
                  True)
            check(host, "#230 the rows are loaded once",
                  rows(obs, L) == [1, 2], rows(obs, L))
            check(host, "#230 the .nzlog is written inside local_data_dir",
                  len(logs) == 1, os.listdir(inside))
            check(host, "#230 a notice names local_data_dir",
                  any("local_data_dir" in n for n in cur.notices),
                  cur.notices)
        except Exception as exc:
            check(host, "#230 load inside local_data_dir: no error", False,
                  "%s: %s; rows %s" % (type(exc).__name__, exc,
                                       rows(obs, L)))
        exc = expect(host, "#230 load outside local_data_dir raises",
                     smartwire.ProgrammingError,
                     lambda: ex(c, sql % (L, outside)))
        text = str(exc)
        check(host, "#230 the error has the refusal reason and the path",
              "external-table path refused" in text and outside in text
              and "local_data_dir" in text, text)
        check(host, "#230 the refused load added no row",
              rows(obs, L) == [1, 2], rows(obs, L))
        try:
            c.close()
        except Exception:
            pass


def run_host(host):
    obs = _connect(host)
    for t in (T, L):
        try:
            ex(obs, "DROP TABLE %s" % t)
        except smartwire.ProgrammingError:
            pass
    try:
        for name, fn in (("transactions", lambda: run_transactions(host, obs)),
                         ("securityLevel", lambda: run_security_level(host)),
                         ("load", lambda: run_load(host, obs))):
            try:
                fn()
            except Exception as exc:
                check(host, "%s block" % name, False,
                      "%s: %s" % (type(exc).__name__, exc))
    finally:
        for t in (T, L):
            try:
                ex(obs, "DROP TABLE %s" % t)
            except smartwire.ProgrammingError:
                pass
        obs.close()


if __name__ == "__main__":
    hosts = [h for h in os.environ.get("SMARTWIRE_LIVE_HOSTS", "").split(",")
             if h]
    if not hosts:
        print("SMARTWIRE_LIVE_HOSTS is not set: no live test")
        sys.exit(2)
    for h in hosts:
        run_host(h)
    bad = sum(v[1] for v in RESULTS.values())
    for h, (ok, fail) in RESULTS.items():
        print("%s: %d ok, %d failed" % (h.split(".")[0][-6:], ok, fail))
    sys.exit(1 if bad else 0)

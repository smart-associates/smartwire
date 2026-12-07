"""Live end-to-end test of the smartwire-pyida JDBC path (#139).

Hosts and credentials come from the environment, so that no lab address or
password is in the repository:

    SMARTWIRE_TEST_HOSTS         comma-separated: one NPS 7.x and one NPS 11.x
    SMARTWIRE_TEST_USER          a user that can create and drop a table
    SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB            default DEVELOPMENT
    SMARTWIRE_TEST_PORT          default 5480
    SMARTWIRE_TEST_SMARTWIRE_JAR path of smartwirejdbc.jar
    SMARTWIRE_TEST_NZJDBC_JAR    path of IBM nzjdbc3.jar
    SMARTWIRE_TEST_KERBEROS      1 = log in with the Kerberos ticket in KRB5CCNAME
                                 (USER is still required; no password; HOSTS must be the SPN
                                 host names). For the IBM jar, give the JVM a
                                 JAAS entry "EntryModuleName" and a hosts file
                                 that maps each IP to its SPN host name, e.g.
                                 JAVA_TOOL_OPTIONS="-Djava.security.auth.login.config=jaas.conf
                                 -Djavax.security.auth.useSubjectCredsOnly=false
                                 -Djdk.net.hosts.file=hosts" (the jar builds its
                                 SPN from a reverse lookup).
    SMARTWIRE_TEST_NZJDBC_HOSTS  optional subset of HOSTS for the IBM jar; the
                                 run is then INCOMPLETE
    SMARTWIRE_TEST_READONLY      1 = the user cannot create a table: skip the
                                 upload step (the run is then INCOMPLETE)
    SMARTWIRE_TEST_READ_TABLE    an existing SCHEMA.TABLE the user can read
                                 (required with SMARTWIRE_TEST_READONLY)
    SMARTWIRE_TEST_ALLOW_PARTIAL 1 = do not require both jars and both generations
    SMARTWIRE_TEST_INSTALLED     1 = import the installed wheel, not driver-src

Run: python3 test/jdbc_live_139.py

The JVM starts once per process with one class path, so both jars go on
CLASSPATH before the first connection.

Exit codes: 0 = every step passed for both jars on both generations.
1 = a step failed. 2 = a required variable is not set. 3 = INCOMPLETE.
Only 0 is a release proof.
"""
import os
import sys

if os.environ.get("SMARTWIRE_TEST_INSTALLED") != "1":
    sys.path.insert(0, os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
import pandas as pd  # noqa: E402
import smartwire_pyida  # noqa: E402
from smartwire_pyida.exceptions import IdaDataBaseError  # noqa: E402
if os.environ.get("SMARTWIRE_TEST_INSTALLED") == "1":
    assert "driver-src" not in smartwire_pyida.__file__, smartwire_pyida.__file__

HOSTS = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "DEVELOPMENT")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
JARS = {"smartwire": os.environ.get("SMARTWIRE_TEST_SMARTWIRE_JAR", ""),
        "netezza": os.environ.get("SMARTWIRE_TEST_NZJDBC_JAR", "")}
ALLOW_PARTIAL = os.environ.get("SMARTWIRE_TEST_ALLOW_PARTIAL") == "1"
KERBEROS = os.environ.get("SMARTWIRE_TEST_KERBEROS") == "1"
READONLY = os.environ.get("SMARTWIRE_TEST_READONLY") == "1"
READ_TABLE = os.environ.get("SMARTWIRE_TEST_READ_TABLE", "")
NZJDBC_HOSTS = [h.strip() for h in os.environ.get("SMARTWIRE_TEST_NZJDBC_HOSTS", "").split(",") if h.strip()]

TEXT = ["O'Brien", "1); DROP TABLE X; --", "\u20acuro", "", None]


def run(kind, host):
    url = "jdbc:%s://%s:%d/%s" % (kind, host, PORT, DB)
    if KERBEROS:
        # The NPS user name still goes in the URL; the ticket proves it.
        suffix = ("?kerberos=true&user=" if kind == "smartwire" else ";user=") + USER
        idadb = smartwire_pyida.IdaDataBase(dsn=url + suffix)
    else:
        idadb = smartwire_pyida.IdaDataBase(dsn=url, uid=USER, pwd=PASSWORD)
    table = "SWPYIDA_JDBC139_%s" % kind.upper()
    try:
        assert idadb._con_type == "jdbc", idadb._con_type
        assert idadb.ida_scalar_query("SELECT 1") == 1
        # CAST: IBM nzjdbc3.jar cannot read CHAR (bpchar) results from 7.2.
        version = idadb.ida_scalar_query("SELECT CAST(VERSION() AS VARCHAR(200))")
        if READONLY:
            # IdaDataFrame on an existing table: the JDBC branch of the
            # column lookup in frame.py, and a read into pandas.
            frame = smartwire_pyida.IdaDataFrame(idadb, READ_TABLE)
            assert len(frame.columns) > 0, "no columns"
            sch, tab = READ_TABLE.split(".")
            n = idadb.ida_scalar_query('SELECT COUNT(*) FROM "%s"."%s"' % (sch, tab))
            assert frame.shape[0] == n, "shape %r, count %r" % (frame.shape, n)
            # A read of rows into pandas through jaydebeapi. A catalog view,
            # because the only readable lab table has 64 KB rows.
            rows = idadb.ida_query("SELECT TABLENAME, OBJID FROM _V_TABLE ORDER BY OBJID LIMIT 5")
            assert len(rows) >= 1 and list(rows.columns) == ["TABLENAME", "OBJID"], rows
            idadb._con.close()
            idadb.reconnect()
            assert idadb.ida_scalar_query("SELECT 1") == 1
            return version
        idadb._reset_attributes("cache_show_tables")
        if idadb.exists_table(table):
            idadb.drop_table(table)
        frame = pd.DataFrame({"ID": list(range(len(TEXT))), "TEXT": TEXT})
        idadb.as_idadataframe(frame, table)
        got = idadb.ida_query('SELECT "ID", "TEXT" FROM %s ORDER BY "ID"' % table)
        rows = [tuple(r) for r in got.itertuples(index=False, name=None)]
        expected = list(enumerate(TEXT))
        assert len(rows) == len(expected), "%d rows back, expected %d" % (len(rows), len(expected))
        for (gi, gt), (ei, et) in zip(rows, expected):
            assert int(gi) == ei and (gt == et or (et is None and gt is None)), \
                "row %d: got %r, expected %r" % (ei, gt, et)
        idadb.drop_table(table)
        # reconnect() must open a working session with the same driver.
        idadb._con.close()
        idadb.reconnect()
        assert idadb.ida_scalar_query("SELECT 1") == 1
        return version
    finally:
        try:
            idadb._reset_attributes("cache_show_tables")
            if idadb.exists_table(table):
                idadb.drop_table(table)
        except Exception as exc:
            print("    (cleanup of %s failed: %s)" % (table, exc))
        idadb.close()


def main():
    if READONLY and "." not in READ_TABLE:
        print("SMARTWIRE_TEST_READ_TABLE=SCHEMA.TABLE is required with SMARTWIRE_TEST_READONLY=1")
        return 2
    if not HOSTS or not USER or not (KERBEROS or PASSWORD):
        print("SMARTWIRE_TEST_HOSTS, and SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD"
              " (or SMARTWIRE_TEST_KERBEROS=1) are required")
        return 2
    kinds = [k for k, jar in JARS.items() if jar]
    for k in kinds:
        if not os.path.isfile(JARS[k]):
            print("jar for %s not found: %s" % (k, JARS[k]))
            return 2
    os.environ["CLASSPATH"] = os.pathsep.join(JARS[k] for k in kinds)
    import jpype
    print("smartwire_pyida %s, JPype %s" % (smartwire_pyida.__version__, jpype.__version__))

    failed, passed, skipped = [], [], []
    for host in HOSTS:
        for kind in kinds:
            if kind == "netezza" and NZJDBC_HOSTS and host not in NZJDBC_HOSTS:
                skipped.append("%s via jdbc:netezza:" % host)
                print("SKIP %s via jdbc:netezza: (not in SMARTWIRE_TEST_NZJDBC_HOSTS)" % host)
                continue
            label = "%s via jdbc:%s:" % (host, kind)
            try:
                version = run(kind, host)
                passed.append(label)
                print("PASS %s -- %s" % (label, version))
            except Exception as exc:
                failed.append(label)
                print("FAIL %s -- %s: %s" % (label, type(exc).__name__, exc))

    # The smartwire path must refuse manual transactions before connecting.
    try:
        smartwire_pyida.IdaDataBase(dsn="jdbc:smartwire://%s:%d/%s" % (HOSTS[0], PORT, DB),
                                    uid=USER or "u", pwd=PASSWORD or "p", autocommit=False)
        failed.append("autocommit=False refused")
        print("FAIL jdbc:smartwire: with autocommit=False connected")
    except IdaDataBaseError:
        passed.append("autocommit=False refused")
        print("PASS jdbc:smartwire: with autocommit=False is refused")

    if failed:
        return 1
    if len(kinds) < 2 or len(HOSTS) < 2 or READONLY or skipped:
        print("INCOMPLETE: %d jar(s), %d host(s)%s%s" % (len(kinds), len(HOSTS),
                                                        ", upload skipped" if READONLY else "",
                                                        ", skipped: " + "; ".join(skipped) if skipped else ""))
        return 0 if ALLOW_PARTIAL else 3
    return 0


if __name__ == "__main__":
    sys.exit(main())

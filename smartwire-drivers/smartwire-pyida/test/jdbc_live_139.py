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

TEXT = ["O'Brien", "1); DROP TABLE X; --", "\u20acuro", "", None]


def run(kind, host):
    url = "jdbc:%s://%s:%d/%s" % (kind, host, PORT, DB)
    idadb = smartwire_pyida.IdaDataBase(dsn=url, uid=USER, pwd=PASSWORD)
    table = "SWPYIDA_JDBC139_%s" % kind.upper()
    try:
        assert idadb._con_type == "jdbc", idadb._con_type
        assert idadb.ida_scalar_query("SELECT 1") == 1
        version = idadb.ida_scalar_query("SELECT VERSION()")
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
    if not (HOSTS and USER and PASSWORD):
        print("SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD are required")
        return 2
    kinds = [k for k, jar in JARS.items() if jar]
    for k in kinds:
        if not os.path.isfile(JARS[k]):
            print("jar for %s not found: %s" % (k, JARS[k]))
            return 2
    os.environ["CLASSPATH"] = os.pathsep.join(JARS[k] for k in kinds)
    import jpype
    print("smartwire_pyida %s, JPype %s" % (smartwire_pyida.__version__, jpype.__version__))

    failed, passed = [], []
    for host in HOSTS:
        for kind in kinds:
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
                                    uid=USER, pwd=PASSWORD, autocommit=False)
        failed.append("autocommit=False refused")
        print("FAIL jdbc:smartwire: with autocommit=False connected")
    except IdaDataBaseError:
        passed.append("autocommit=False refused")
        print("PASS jdbc:smartwire: with autocommit=False is refused")

    if failed:
        return 1
    if len(kinds) < 2 or len(HOSTS) < 2:
        print("INCOMPLETE: %d jar(s), %d host(s)" % (len(kinds), len(HOSTS)))
        return 0 if ALLOW_PARTIAL else 3
    return 0


if __name__ == "__main__":
    sys.exit(main())

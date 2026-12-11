"""Live: the decode rule of JSON, JSONB and JSONPATH values (issue #1063).

On each host that has the JSON types (NPS 11.2; NPS 7.2 has none), with
tables I1063_PY_J (JSON), I1063_PY_B (JSONB) and I1063_PY_P (JSONPATH). The
names hold PY, because other SmartWire drivers test the same issue in the
same database:

1. A value whose characters all exist in LATIN9 and a value with a
   character outside LATIN9 both read back as the text that was stored,
   through the table path and through the text-row path (a cast with no
   table).
2. json_encoding='latin9' and 'utf8' force one decode; 'utf8' raises
   CharacterDecodeError (22021) for a LATIN9 value, and the transaction
   stays usable.
3. An NVARCHAR and a VARCHAR column keep their own rules.

Small data only; no cancel and no timeout is used. The tables are dropped
at the end.

Environment: SMARTWIRE_TEST_HOSTS (comma-separated), SMARTWIRE_TEST_USER,
SMARTWIRE_TEST_PASSWORD, SMARTWIRE_TEST_DB (required),
SMARTWIRE_TEST_PORT (default 5480).
Exit codes: 0 = pass on every host; 1 = a check failed; 2 = no host is set.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
import smartwire  # noqa: E402
from smartwire import core  # noqa: E402

FAILS = []
LATIN9 = '{"a":"é€"}'       # every character exists in LATIN9
UTF8 = '{"a":"é€ż"}'        # 'ż' does not
TABLES = (("I1063_PY_J", "JSON"), ("I1063_PY_B", "JSONB"), ("I1063_PY_P", "JSONPATH"))


def check(label, what, ok, detail=""):
    print("%s %s %-58s %s" % ("ok  " if ok else "FAIL", label, what, detail))
    if not ok:
        FAILS.append((label, what))


def connect(host, **more):
    return smartwire.connect(
        host=host, port=int(os.environ.get("SMARTWIRE_TEST_PORT", "5480")),
        database=os.environ["SMARTWIRE_TEST_DB"],
        user=os.environ["SMARTWIRE_TEST_USER"],
        password=os.environ["SMARTWIRE_TEST_PASSWORD"], **more)


def values(kind):
    if kind == "JSONPATH":
        return '$."é€"', '$."é€ż"'
    if kind == "JSONB":
        # JSONB puts a blank after the colon and refuses some characters
        # outside LATIN9 (measured for #1063): one LATIN9 value only.
        return '{"a": "é€"}', None
    return LATIN9, UTF8


def run(label, host):
    conn = connect(host)
    conn.autocommit = True
    cur = conn.cursor()
    cur.execute("SELECT version()")
    label = "%s %s" % (label, cur.fetchall()[0][0].split()[1][:4])

    def drop():
        for name, _ in TABLES + (("I1063_PY_N", ""),):
            try:
                cur.execute("DROP TABLE " + name)
            except smartwire.Error:
                pass  # the table is not there
    drop()
    try:
        try:
            cur.execute("CREATE TABLE I1063_PY_J (ID INTEGER, V JSON)")
        except smartwire.Error as exc:
            check(label, "this NPS has no JSON type: nothing to prove",
                  "JSON" in str(exc).upper(), str(exc).splitlines()[0][:80])
            return
        cur.execute("CREATE TABLE I1063_PY_B (ID INTEGER, V JSONB)")
        cur.execute("CREATE TABLE I1063_PY_P (ID INTEGER, V JSONPATH)")
        cur.execute("CREATE TABLE I1063_PY_N (ID INTEGER, N NVARCHAR(40), "
                    "C VARCHAR(40))")
        for name, kind in TABLES:
            latin9, utf8 = values(kind)
            cur.execute("INSERT INTO %s VALUES (1, ?)" % name, (latin9,))
            if utf8 is not None:
                cur.execute("INSERT INTO %s VALUES (2, ?)" % name, (utf8,))
            cur.execute("SELECT V FROM %s ORDER BY ID" % name)
            got = [r[0] for r in cur.fetchall()]
            want = [v for v in (latin9, utf8) if v is not None]
            check(label, "%s table path, auto" % kind, got == want, str(got))
            for value in want:
                cur.execute("SELECT ?::%s" % kind, (value,))
                got = cur.fetchall()[0][0]
                check(label, "%s text-row path, auto (%d characters)"
                      % (kind, len(value)), got == value, repr(got))
        cur.execute("INSERT INTO I1063_PY_N VALUES (1, ?, ?)", ("é€ż", "é€"))
        cur.execute("SELECT N, C FROM I1063_PY_N")
        check(label, "NVARCHAR and VARCHAR keep their rules",
              [tuple(r) for r in cur.fetchall()] == [("é€ż", "é€")])

        forced = connect(host, json_encoding="latin9")
        try:
            fcur = forced.cursor()
            fcur.execute("SELECT V FROM I1063_PY_J ORDER BY ID")
            got = [r[0] for r in fcur.fetchall()]
            check(label, "json_encoding='latin9' forces LATIN9",
                  got == [LATIN9, UTF8.encode("utf8").decode("iso8859-15")],
                  str(got))
            forced.rollback()
        finally:
            forced.close()

        strict = connect(host, json_encoding="utf8")
        try:
            scur = strict.cursor()
            scur.execute("SELECT V FROM I1063_PY_J WHERE ID = 2")
            check(label, "json_encoding='utf8' reads the UTF-8 value",
                  scur.fetchall()[0][0] == UTF8)
            try:
                scur.execute("SELECT V FROM I1063_PY_J WHERE ID = 1")
                scur.fetchall()
                check(label, "json_encoding='utf8' refuses LATIN9 bytes",
                      False, "no error")
            except core.CharacterDecodeError as exc:
                check(label, "json_encoding='utf8' refuses LATIN9 bytes",
                      exc.sqlstate == "22021" and "json_encoding" in str(exc),
                      str(exc)[:70])
            scur.execute("SELECT count(*) FROM I1063_PY_J")
            check(label, "the transaction stays usable after the 22021",
                  scur.fetchall()[0][0] == 2)
            strict.rollback()
        finally:
            strict.close()
    finally:
        drop()
        conn.close()


def main():
    hosts = [h.strip() for h in
             os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts or not os.environ.get("SMARTWIRE_TEST_DB"):
        print("SKIP: set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_DB")
        return 2
    for i, host in enumerate(hosts):
        try:
            run("host%d" % (i + 1), host)
        except Exception as exc:
            check("host%d" % (i + 1), "run", False,
                  "%s: %s" % (type(exc).__name__, exc))
    print("%d checks failed" % len(FAILS) if FAILS else "all checks passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())

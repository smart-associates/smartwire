"""Live end-to-end test of the smartwire-pyida corrections on real appliances.

Hosts and credentials come from the environment, so that no lab address or
password is in the repository:

    SMARTWIRE_TEST_HOSTS         comma-separated: one NPS 7.x and one NPS 11.x
    SMARTWIRE_TEST_USER          a user that can create and drop a table
    SMARTWIRE_TEST_PASSWORD
    SMARTWIRE_TEST_DB            default DEVELOPMENT
    SMARTWIRE_TEST_PORT          default 5480
    SMARTWIRE_TEST_SKIP          optional, comma-separated step names
    SMARTWIRE_TEST_ALLOW_PARTIAL 1 = do not require both generations
    SMARTWIRE_TEST_INSTALLED     1 = import the installed wheel, not driver-src

Run: python3 test/live_e2e.py

Each step creates its own table, named SWPYIDA_E2E_<step>, and drops it at
the end whether the step passed or not.

Exit codes: 0 = every step ran and passed on both generations. 1 = a step
failed. 2 = a required variable is not set. 3 = INCOMPLETE: no step failed,
but a step was skipped or a generation is absent. Only 0 is a release proof.
"""
import math
import os
import sys

# SMARTWIRE_TEST_INSTALLED=1 tests the installed wheel, not driver-src.
if os.environ.get("SMARTWIRE_TEST_INSTALLED") != "1":
    sys.path.insert(0, os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "driver-src"))
import numpy as np  # noqa: E402
import pandas as pd  # noqa: E402
import smartwire_pyida  # noqa: E402
if os.environ.get("SMARTWIRE_TEST_INSTALLED") == "1":
    assert "driver-src" not in smartwire_pyida.__file__, smartwire_pyida.__file__

USER = os.environ.get("SMARTWIRE_TEST_USER", "")
PASSWORD = os.environ.get("SMARTWIRE_TEST_PASSWORD", "")
DB = os.environ.get("SMARTWIRE_TEST_DB", "DEVELOPMENT")
PORT = int(os.environ.get("SMARTWIRE_TEST_PORT", "5480"))
SKIP = {s.strip() for s in os.environ.get("SMARTWIRE_TEST_SKIP", "").split(",")
        if s.strip()}
ALLOW_PARTIAL = os.environ.get("SMARTWIRE_TEST_ALLOW_PARTIAL") == "1"


def connect(host):
    return smartwire_pyida.IdaDataBase({"host": host, "port": PORT, "database": DB,
                                "user": USER, "password": PASSWORD},
                               autocommit=True)


def _drop(idadb, table):
    try:
        # exists_table reads a cache of the table list: refresh it, or a table
        # left by an earlier run or made by a procedure is not seen.
        idadb._reset_attributes("cache_show_tables")
        if idadb.exists_table(table):
            idadb.drop_table(table)
    except Exception as exc:
        print("    (cleanup of %s failed: %s)" % (table, exc))


def _same(got, expected):
    if isinstance(expected, float) and math.isnan(expected):
        return got is None or (isinstance(got, float) and math.isnan(got))
    if isinstance(expected, float):
        return isinstance(got, (int, float)) and (
            got == expected or abs(got - expected) <= 1e-12 * abs(expected))
    return got == expected


# Each row: (id, text, number, flag, when). The text values are the ones
# upstream corrupted or ran as SQL.
HOSTILE_TEXT = [
    "C:\\temp\\new",            # upstream: C:'temp'new
    "O'Brien",
    "it''s \\' mixed",
    "1); DROP TABLE X; --",
    "€uro Š ž œ Ÿ",             # LATIN9, the encoding of a Netezza VARCHAR
    "",
    None,
]


def step_upload(host, idadb, major):
    """as_idadataframe round trip of every value type the upload writes."""
    table = "SWPYIDA_E2E_UPLOAD"
    _drop(idadb, table)
    n = len(HOSTILE_TEXT)
    numbers = [0.1, -2.5e-300, float("inf"), float("-inf"), float("nan"),
               1e300, 42.0]
    frame = pd.DataFrame({
        "ID": list(range(n)),
        "TEXT": HOSTILE_TEXT,
        "NUM": numbers,
        "BIGNEG": [-3_000_000_000 + i for i in range(n)],
        "FLAG": [i % 2 == 0 for i in range(n)],
        "WHEN": pd.to_datetime(["2026-10-08 12:30:00"] * (n - 1) + [None]),
    })
    try:
        idadb.as_idadataframe(frame, table)
        got = idadb.ida_query('SELECT "ID", "TEXT", "NUM", "BIGNEG", "FLAG", '
                              '"WHEN" FROM %s ORDER BY "ID"' % table)
        rows = [tuple(r) for r in got.itertuples(index=False, name=None)]
        assert len(rows) == n, "%d rows back, expected %d" % (len(rows), n)
        bad = []
        for i, row in enumerate(rows):
            expected = (i, HOSTILE_TEXT[i], numbers[i], -3_000_000_000 + i,
                        1 if i % 2 == 0 else 0,
                        None if i == n - 1 else "2026-10-08 12:30:00")
            for column, g, e in zip(("ID", "TEXT", "NUM", "BIGNEG", "FLAG",
                                     "WHEN"), row, expected):
                if isinstance(e, str) or e is None:
                    ok = g == e or (e is None and g is not None and
                                    isinstance(g, float) and math.isnan(g))
                else:
                    ok = _same(g, e)
                if not ok:
                    bad.append("row %d %s: got %r, expected %r"
                               % (i, column, g, e))
        assert not bad, "; ".join(bad)
        return "%d rows: backslash, quotes, SQL text, LATIN9, inf, NaN, " \
               "BIGINT < -2^31, bool, date all round-trip" % n
    finally:
        _drop(idadb, table)


def step_chunked(host, idadb, major):
    """append() in several UNION ALL chunks keeps every row."""
    table = "SWPYIDA_E2E_CHUNKED"
    _drop(idadb, table)
    frame = pd.DataFrame({"ID": range(250),
                          "TEXT": ["row \\ %d 'q'" % i for i in range(250)]})
    try:
        idadf = idadb.as_idadataframe(frame.iloc[:1], table)
        idadb.append(idadf, frame.iloc[1:], maxnrow=40)
        got = idadb.ida_query('SELECT "ID", "TEXT" FROM %s ORDER BY "ID"'
                              % table)
        rows = [(int(i), t) for i, t in got.itertuples(index=False, name=None)]
        expected = list(zip(frame["ID"], frame["TEXT"]))
        assert rows == expected, "%d rows back; first difference: %r" % (
            len(rows), next((g, e) for g, e in zip(rows + [None] * 250,
                                                   expected) if g != e))
        return "250 rows in 7 chunks, each read back equal"
    finally:
        _drop(idadb, table)


def step_series_stats(host, idadb, major):
    """The single-column statistics return a number, as in pandas."""
    table = "SWPYIDA_E2E_STATS"
    _drop(idadb, table)
    values = [3.0, 1.0, 4.0, 1.0, 5.0, 9.0, 2.0, 6.0]
    # N has a negative mean: upstream mad measured from abs(mean).
    frame = pd.DataFrame({"X": values, "N": [-v for v in values]})
    local = pd.Series(values)
    try:
        idadf = idadb.as_idadataframe(frame, table)
        # An IdaSeries: its statistics read the one-value result by
        # position, which raised KeyError under pandas 3.
        column = idadf["X"]
        # (name, database result, pandas result). count and count_distinct
        # are not pandas methods of these names; their values are plain.
        checks = [
            ("mean", column.mean(), local.mean()),
            ("std", column.std(), local.std()),
            ("var", column.var(), local.var()),
            ("median", column.median(), local.median()),
            ("sum", column.sum(), local.sum()),
            ("count", column.count(), len(values)),
            ("count_distinct", column.count_distinct(), local.nunique()),
            ("quantile", column.quantile(0.5), None),
        ]
        bad = []
        for name, got, expected in checks:
            if isinstance(got, (pd.Series, pd.DataFrame)):
                if len(got) != 1:
                    bad.append("%s: %d values, expected one" % (name, len(got)))
                    continue
                got = got.iloc[0]
            if not np.isscalar(got):
                bad.append("%s: %r is not a number" % (name, got))
            elif expected is not None and not _same(float(got), float(expected)):
                bad.append("%s: got %r, expected %r" % (name, got, expected))
        # mad needs two numeric columns (upstream documents this).
        got = idadf[["X", "N"]].mad()
        for name, signed in (("X", local), ("N", -local)):
            expected = (signed - signed.mean()).abs().mean()
            if not _same(float(got[name]), float(expected)):
                bad.append("mad %s: got %r, expected %r"
                           % (name, got[name], expected))
        assert not bad, "; ".join(bad)
        return "mean, std, var, median, sum, count, count_distinct, " \
               "quantile of one column, mad of a negative column match pandas"
    finally:
        _drop(idadb, table)


def step_quoting(host, idadb, major):
    """Text with ' and % in a column name, a filter value and a loc index."""
    table = "SWPYIDA_E2E_QUOTING"
    _drop(idadb, table)
    names = ["O'Brien", "50%", "a%%b", "x') OR ('1'='1", "plain"]
    # A ' is legal in a Netezza column name (a " is not).
    frame = pd.DataFrame({"KEY": names, "it's": [1.0, 2.0, 3.0, 4.0, 5.0]})
    try:
        idadf = smartwire_pyida.IdaDataFrame(idadb, idadb.as_idadataframe(
            frame, table).tablename, indexer="KEY")
        assert list(idadf.columns) == ["KEY", "it's"], list(idadf.columns)
        bad = []
        for i, name in enumerate(names):
            # Filter: upstream did not double the ', and get_state() used
            # the text as a %-format.
            got = idadf[idadf["KEY"] == name].head()
            rows = [tuple(r) for r in got.itertuples(index=False, name=None)]
            if rows != [(name, float(i + 1))]:
                bad.append("filter %r: %r" % (name, rows))
            # loc with one value: upstream wrote it between quotes as it was.
            got = idadf.loc[name].head()
            rows = [tuple(r) for r in got.itertuples(index=False, name=None)]
            if rows != [(name, float(i + 1))]:
                bad.append("loc %r: %r" % (name, rows))
        # Upstream returned every row for this value (the WHERE was bypassed).
        got = idadf[idadf["KEY"] == "nobody') OR ('1'='1"].head()
        if len(got):
            bad.append("filter injection returned %d rows" % len(got))
        # loc with a list: upstream wrote the Python repr of the list.
        got = idadf.loc[["O'Brien", "50%"]].head()
        keys = sorted(got["KEY"])
        if keys != ["50%", "O'Brien"]:
            bad.append("loc list: %r" % keys)
        mean = float(idadf["it's"].mean())
        if mean != 3.0:
            bad.append("mean of column it's: %r" % mean)
        assert not bad, "; ".join(bad)
        return "%d values with ' and %% via filter, loc and loc list; an " \
               "injected OR matches nothing; column it's uploaded and " \
               "averaged" % len(names)
    finally:
        _drop(idadb, table)


def step_nza_canary(host, idadb, major):
    """A crafted id cannot end the parameter literal of an NZA call.

    With upstream code the payload's parameters reach NZA, the CALL
    succeeds and the DROP runs: this step FAILS on upstream code on NPS 7.2
    ("the canary table was dropped", 2026-10-09). With the fix the payload
    arrives at NZA as the value of a parameter. NPS 11.2 in the lab has no
    NZA, so there the step only shows that the call fails as one statement.
    """
    from smartwire_pyida.statistics import train_test_split
    canary, table = "SWPYIDA_E2E_CANARY", "SWPYIDA_E2E_SPLIT"
    for t in (canary, table, table + "_TRAIN", table + "_TEST"):
        _drop(idadb, t)
    idadb.ida_query("CREATE TABLE %s (X INT)" % canary)
    # Upstream wrote the id into the parameter literal as it was. This id
    # completes the parameters, ends the literal and the CALL, and drops the
    # canary: with upstream code the CALL succeeds and the DROP runs.
    payload = ("ID,traintable=%s_TRAIN,testtable=%s_TEST,fraction=0.5,seed=1,"
               "outtabletype=table'); DROP TABLE %s; --" % (table, table, canary))
    try:
        idadf = idadb.as_idadataframe(pd.DataFrame({"ID": range(10)}), table)
        error = None
        try:
            train_test_split(idadf, table + "_TRAIN", table + "_TEST",
                             payload, 0.5, 1)
        except Exception as exc:
            error = "%s: %s" % (type(exc).__name__, str(exc).strip()[:90])
        idadb._reset_attributes("cache_show_tables")
        assert idadb.exists_table(canary), \
            "the canary table was dropped: the id ran as SQL (%s)" % error
        if error is None:
            return "NZA accepted the id as text; canary intact"
        return "canary intact; the call failed as one statement (%s)" % error
    finally:
        for t in (canary, table, table + "_TRAIN", table + "_TEST"):
            _drop(idadb, t)


def step_reconnect(host, idadb, major):
    """After reconnect(), autocommit=False still means a transaction."""
    table = "SWPYIDA_E2E_RECONNECT"
    _drop(idadb, table)
    idadb.ida_query("CREATE TABLE %s (X INT)" % table)
    tx = smartwire_pyida.IdaDataBase({"host": host, "port": PORT, "database": DB,
                              "user": USER, "password": PASSWORD},
                             autocommit=False)
    try:
        tx._con.close()
        tx.reconnect()
        # Upstream left the new session at the driver's default: autocommit
        # on, so the INSERT below committed and rollback() undid nothing.
        tx.ida_query("INSERT INTO %s VALUES (1)" % table)
        tx.rollback()
        count = int(idadb.ida_scalar_query("SELECT COUNT(*) FROM %s" % table))
        assert count == 0, ("after reconnect and rollback the table has %d "
                            "row(s): the session was in autocommit" % count)
        return "autocommit=False kept by reconnect(): INSERT rolled back"
    finally:
        try:
            tx._con.close()
        except Exception:
            pass
        _drop(idadb, table)


STEPS = [("upload", step_upload), ("chunked", step_chunked),
         ("series_stats", step_series_stats), ("quoting", step_quoting),
         ("nza_canary", step_nza_canary), ("reconnect", step_reconnect)]


def run(host):
    try:
        idadb = connect(host)
    except Exception as exc:
        print("[%s] [FAIL] connect: %s: %s" % (host, type(exc).__name__, exc))
        return 1, 0, None
    version = str(idadb.ida_scalar_query(
        "SELECT SYSTEM_SOFTWARE_VERSION FROM _V_SYSTEM_INFO"))
    digits = "".join(ch if ch.isdigit() else " " for ch in version).split()
    major = int(digits[0])
    print("[%s] NPS %s (major %d), pandas %s, smartwire_pyida %s from %s" % (
        host, version, major, pd.__version__, smartwire_pyida.__version__,
        os.path.dirname(smartwire_pyida.__file__)))
    failed = skipped = 0
    for name, step in STEPS:
        if name in SKIP:
            skipped += 1
            print("[%s] [SKIP] %s (SMARTWIRE_TEST_SKIP)" % (host, name))
            continue
        try:
            print("[%s] [OK]   %s: %s" % (host, name, step(host, idadb, major)))
        except Exception as exc:
            failed += 1
            print("[%s] [FAIL] %s: %s: %s" % (host, name,
                                               type(exc).__name__, exc))
    try:
        idadb._con.close()
    except Exception:
        pass
    return failed, skipped, major


def main():
    hosts = [h.strip() for h in
             os.environ.get("SMARTWIRE_TEST_HOSTS", "").split(",") if h.strip()]
    if not hosts or not USER or not PASSWORD:
        print("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and "
              "SMARTWIRE_TEST_PASSWORD")
        return 2
    results = [run(h) for h in hosts]
    failed = sum(r[0] for r in results)
    skipped = sum(r[1] for r in results)
    majors = {r[2] for r in results if r[2] is not None}
    both = any(m < 11 for m in majors) and any(m >= 11 for m in majors)
    if failed:
        print("live_e2e: %d step(s) FAILED" % failed)
        return 1
    reasons = []
    if skipped:
        reasons.append("%d step(s) skipped" % skipped)
    if not both:
        reasons.append("need one NPS 7.x and one NPS 11.x host, got majors %s"
                       % sorted(majors))
    if reasons:
        note = " (one generation by request)" if ALLOW_PARTIAL else ""
        print("live_e2e: INCOMPLETE%s: %s" % (note, "; ".join(reasons)))
        return 3
    print("live_e2e: PASS on both generations")
    return 0


if __name__ == "__main__":
    sys.exit(main())

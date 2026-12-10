"""Offline: #842. executemany of a large plain INSERT batch under
autocommit loads the sets through an external table from a temporary
client file: one statement in the #835 batch transaction, one COMMIT.
A bad row rolls back every set and the DataError names each failed set
(from the .nzlog "Found bad records" list). A value the text form cannot
carry, a column list that is not the whole table, a batch below the
threshold, or executemany_bulk_rows=0 keeps the per-set path.

Runs the REAL cursor against the scripted server of nextset_154_test.py;
the server reads the data file and writes the .nzlog as NPS does.
Run: python3 test/executemany_bulk_842_test.py
"""
import glob
import os
import re
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nextset_154_test as base  # noqa: E402
from nextset_154_test import core  # noqa: E402
from executemany_671_test import BadValueNps, SQL  # noqa: E402

N = 25


class BulkNps(BadValueNps):
    """Adds the table probe and the external-table INSERT of table t (one
    INT column i). A row with the value 13 is a bad row."""

    def __init__(self):
        super().__init__()
        self.files = []

    def _run(self, s):
        low = s.lower()
        if low == "select * from t limit 0":
            return self._select("select 0 as i where 1=0")
        if getattr(self, "fail_bulk", False) and "external" in low:
            self._frame(b"E", b"ERROR:  numeric overflow\n\x00")
            if self.in_tx:
                self.aborted = True
            return False
        m = re.match(r"insert into t select \* from external '([^']*)' "
                     r"sameas t using \(.*logdir '([^']*)'\)$", s, re.I | re.S)
        if m:
            if self.in_tx and self.aborted:
                self._tag("*ABORT STATE*")
                return True
            with open(m.group(1)) as f:
                lines = f.read().splitlines()
            self.files.append(lines)
            bad = [k + 1 for k, ln in enumerate(lines) if ln == "13"]
            good = [int(ln) for ln in lines if ln != "13"]
            (self.pending if self.in_tx else self.committed).extend(good)
            if bad:
                log = os.path.join(m.group(2), "T.U.DB.nzlog")
                with open(log, "w") as f:
                    f.write("Found bad records\n\nbad #: input row #...\n----\n")
                    for i, row in enumerate(bad, 1):
                        f.write('%d: %d(2) [1, INT4] bad integer, "13"[\\n]\n'
                                % (i, row))
            self._tag("INSERT 0 %d" % len(good))
            return True
        return super()._run(s)


def _tx_words(srv):
    return [s.strip().lower() for s in srv.sent
            if s.strip().lower() in ("begin", "commit", "rollback")]


def _bulk_sent(srv):
    return [s for s in srv.sent if "EXTERNAL" in s]


def _leftovers():
    return glob.glob(os.path.join(tempfile.gettempdir(), "smartwire-bulk-*"))


def test_bulk_path_one_statement():
    before = _leftovers()
    srv = BulkNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.executemany(SQL, [(k + 100,) for k in range(N)])
    assert len(_bulk_sent(srv)) == 1, srv.sent
    assert not [s for s in srv.sent if s.lower().startswith("insert into t values")]
    assert srv.committed == [k + 100 for k in range(N)], srv.committed
    assert _tx_words(srv) == ["begin", "commit"], _tx_words(srv)
    assert cur.rowcount == N and c.autocommit and not c.in_transaction
    assert _leftovers() == before, "the temporary directory is left"
    print("ok   %d sets: one external-table INSERT, one COMMIT" % N)


def test_bad_rows_named_and_all_rolled_back():
    srv = BulkNps()
    c = base._connection(srv)
    cur = c.cursor()
    sets = [(k + 100,) for k in range(N)]
    sets[4] = (13,)
    sets[20] = (13,)
    try:
        cur.executemany(SQL, sets)
    except core.DataError as exc:
        assert exc.executemany_failed_sets == [5, 21], exc.executemany_failed_sets
        assert exc.executemany_failed_set == 5
        text = str(exc)
        assert "set 5" in text and "set 21" in text, text
        assert "rolled back" in text and "none is committed" in text, text
        assert exc.executemany_rowcount == 0 and cur.rowcount == 0
    else:
        raise AssertionError("bad rows did not raise")
    assert srv.committed == [], srv.committed
    assert _tx_words(srv)[-1] == "rollback", _tx_words(srv)
    assert c.autocommit and not c.in_transaction
    cur.execute(SQL, (7,))
    assert srv.committed == [7], srv.committed
    print("ok   bad sets 5 and 21: named, all sets rolled back, in step")


def test_per_set_paths():
    cases = [
        ("below the threshold", [(k + 100,) for k in range(N)], 30, SQL),
        ("option 0", [(k + 100,) for k in range(N)], 0, SQL),
        ("non-ASCII text in set 1", [("é",)] + [(k,) for k in range(N - 1)],
         20, SQL),
        ("bytes in set 1", [(b"x",)] + [(k,) for k in range(N - 1)], 20, SQL),
        ("a column list", [(k + 100,) for k in range(N)], 20,
         "INSERT INTO t (j) VALUES (?)"),
        ("a literal in VALUES", [(k + 100,) for k in range(N)], 20,
         "INSERT INTO t VALUES (?, 1)"),
        # Review: only the placeholder of the active paramstyle (qmark).
        ("a %s placeholder", [(k + 100,) for k in range(N)], 20,
         "INSERT INTO t VALUES (%s)"),
        ("a quoted column", [(k + 100,) for k in range(N)], 20,
         'INSERT INTO t ("i") VALUES (?)'),
        ("a dict set", [{"a": k} for k in range(N)], 20, SQL),
    ]
    for name, sets, threshold, sql in cases:
        srv = BulkNps()
        c = base._connection(srv)
        c.executemany_bulk_rows = threshold
        cur = c.cursor()
        try:
            cur.executemany(sql, sets)
        except core.Error:
            pass  # the fake server knows only t(i); the path is the point
        assert not _bulk_sent(srv), (name, srv.sent)
    print("ok   per-set path: threshold, option 0, non-ASCII, bytes, column "
          "list, literal, dict")


class MixedCaseNps(BulkNps):
    """The table column is the quoted mixed-case name "Ii"."""

    def _frame(self, kind, body):
        if kind == b"T":
            body = body.replace(b"I\x00", b"Ii\x00", 1)
        return super()._frame(kind, body)


def test_column_names_fold_as_the_server():
    # Review: NPS folds an unquoted name to upper case. "(i)" names the
    # column I: bulk path. A quoted mixed-case column "Ii" is not the
    # unquoted name ii (the per-set path fails on it too): no bulk path.
    srv = BulkNps()
    c = base._connection(srv)
    c.cursor().executemany("INSERT INTO t (i) VALUES (?)",
                           [(k + 100,) for k in range(N)])
    assert len(_bulk_sent(srv)) == 1, srv.sent
    srv = MixedCaseNps()
    c = base._connection(srv)
    try:
        c.cursor().executemany("INSERT INTO t (ii) VALUES (?)",
                               [(k + 100,) for k in range(N)])
    except core.Error:
        pass
    assert not _bulk_sent(srv), srv.sent
    print("ok   column names: unquoted folds to upper; quoted mixed case "
          "does not match")


def test_not_bulk_set_mid_stream():
    # Review: the sets stream into the file. The first set the text form
    # cannot carry ends the file; it and the later sets run one by one.
    srv = BulkNps()
    c = base._connection(srv)
    cur = c.cursor()
    sets = [(k + 100,) for k in range(N)]
    sets[22] = ("\u00e9",)

    def gen():
        for s in sets:
            yield s
    try:
        cur.executemany(SQL, gen())
    except core.Error:
        pass  # the fake table t(i) refuses the text; the path is the point
    assert len(_bulk_sent(srv)) == 1 and len(srv.files[0]) == 22, srv.files
    srv = BulkNps()
    c = base._connection(srv)
    cur = c.cursor()
    sets[22] = (122,)
    sets[23] = (b"x",)
    try:
        cur.executemany(SQL, iter(sets))
    except core.Error as exc:
        assert getattr(exc, "executemany_failed_set", None) == 24, exc
    assert len(srv.files[0]) == 23, srv.files
    print("ok   a set the bulk path cannot take: sets before it in bulk, "
          "it and later sets one by one, set number right")


def test_file_setup_error_keeps_per_set_path():
    # Review: local_data_dir missing: WARNING, the per-set path, no error.
    srv = BulkNps()
    c = base._connection(srv)
    c._local_data_dir = os.path.join(tempfile.gettempdir(),
                                     "smartwire-842-no-such-dir", "x")
    msgs = []
    c.log.warning = lambda m, *a: msgs.append(m % a)
    cur = c.cursor()
    cur.executemany(SQL, [(k + 100,) for k in range(N)])
    assert not _bulk_sent(srv), srv.sent
    assert srv.committed == [k + 100 for k in range(N)], srv.committed
    assert cur.rowcount == N and any("one by one" in m for m in msgs), msgs
    print("ok   local_data_dir missing: WARNING, the per-set path loads all")


def test_text_form():
    t = core._bulk_text
    assert t(None) == "\\N"
    assert t("\\N") == "\\\\N", "the text \\N must not read as NULL"
    assert t("a|b\nc\rd\\") == "a\\|b\\\nc\\\rd\\\\"
    assert t(True) == "1" and t(False) == "0"
    import datetime
    import decimal
    assert t(decimal.Decimal("1.50")) == "1.50"
    # Measured: NPS refuses "1e-07" for a NUMERIC column of an external
    # table; the positional form loads.
    assert t(1e-07) == "0.0000001" and t(2.5) == "2.5", t(1e-07)
    assert t(-1.5e20) == "-150000000000000000000", t(-1.5e20)
    assert t(datetime.datetime(2024, 1, 2, 3, 4, 5, 6)) == "2024-01-02 03:04:05.000006"
    class Ts(datetime.datetime):
        nanosecond = 7   # as pandas.Timestamp: isoformat writes 9 digits
    for bad in (Ts(2024, 1, 1), float("nan"), 1e-40, 1e300, decimal.Decimal("Infinity"), "\x00", "é",
                datetime.datetime(2024, 1, 1, tzinfo=datetime.timezone.utc)):
        try:
            t(bad)
        except core._NotBulk:
            pass
        else:
            raise AssertionError("%r took the bulk path" % (bad,))
    print("ok   text form: NULL, escapes, types; refused values")


def test_option_checked():
    for bad in (-1, "x", True):
        try:
            core.Connection._init(object.__new__(core.Connection), "u", "h",
                                  None, 5480, "d", "p", None, 0, None, None,
                                  1000, "ISO", -1, True, "latin9",
                                  executemany_bulk_rows=bad)
        except core.InterfaceError as exc:
            assert "executemany_bulk_rows" in str(exc), exc
        except Exception as exc:
            raise AssertionError("%r: %r" % (bad, exc))
        else:
            raise AssertionError("%r accepted" % (bad,))
    print("ok   executemany_bulk_rows: -1, 'x', True refused")


def test_statement_error_reruns_per_set():
    # A bulk statement error names no set: roll back, run the sets one by
    # one; the per-set error then names the exact set.
    srv = BulkNps()
    srv.fail_bulk = True
    c = base._connection(srv)
    cur = c.cursor()
    sets = [(k + 100,) for k in range(N)]
    cur.executemany(SQL, sets)
    assert srv.committed == [k + 100 for k in range(N)], srv.committed
    assert _tx_words(srv) == ["begin", "rollback", "begin", "commit"], _tx_words(srv)
    srv = BulkNps()
    srv.fail_bulk = True
    c = base._connection(srv)
    cur = c.cursor()
    sets[7] = (13,)
    try:
        cur.executemany(SQL, sets)
    except core.Error as exc:
        assert exc.executemany_failed_set == 8, exc
    else:
        raise AssertionError("no error")
    assert srv.committed == [], srv.committed
    # Review: a batch larger than _BULK_RERUN_MAX keeps no copy of its
    # sets (a generator of millions of sets streams). Its statement error
    # cannot run again and says that no set is known.
    old = core._BULK_RERUN_MAX
    core._BULK_RERUN_MAX = 5
    try:
        srv = BulkNps()
        srv.fail_bulk = True
        c = base._connection(srv)
        try:
            c.cursor().executemany(SQL, ((k + 100,) for k in range(N)))
        except core.Error as exc:
            assert "too large to run again" in str(exc), exc
        else:
            raise AssertionError("no error")
        assert srv.committed == [] and _tx_words(srv)[-1] == "rollback"
    finally:
        core._BULK_RERUN_MAX = old
    print("ok   bulk statement error: rolled back, per-set run, exact set; "
          "no copy past _BULK_RERUN_MAX")


def test_column_types():
    t = core._bulk_text
    for v, col in ((1.5, (23, None)), ("1", (23, None)), (True, (23, None)),
                   (1, (16, None)), (__import__("datetime").datetime(2024, 1, 1),
                                     (1082, None)),
                   (__import__("decimal").Decimal("1.255"), (1700, 2)),
                   (1.25, (1700, None)), (b"x", (1043, None)),
                   ("x", (1186, None))):
        try:
            t(v, col)
        except core._NotBulk:
            pass
        else:
            raise AssertionError("%r for %r took the bulk path" % (v, col))
    assert t(__import__("decimal").Decimal("1.25"), (1700, 2)) == "1.25"
    assert t(1.5, (1700, 2)) == "1.5" and t(7, (1700, 0)) == "7"
    # The measured typmods of NUMERIC(10,2): 655374 (NPS 7.2), 655378 (11.2).
    cols = core._bulk_columns([{"type_oid": 1700, "type_modifier": 655374}], False)
    assert cols == [(1700, 2)], cols
    cols = core._bulk_columns([{"type_oid": 1700, "type_modifier": 655378}], True)
    assert cols == [(1700, 2)], cols
    assert core._bulk_columns([{"type_oid": 1700, "type_modifier": 655378}],
                              None) == [(1700, None)]
    print("ok   column types: mismatches and NUMERIC scale keep the per-set path")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        try:
            t()
        except Exception as exc:
            failed += 1
            print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__, exc))
    if failed:
        print("%d of %d #842 tests FAILED" % (failed, len(tests)))
        sys.exit(1)
    print("all %d #842 tests passed" % len(tests))

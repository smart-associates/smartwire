"""Offline: rules 8, 11 and 13-19 of CATALOG-AND-LOAD.md section 7.5.

8 privacy of a letters-only reject reason; 11 rule keys (five checks, active
rows only); 13 and 17 same-file compare with inode 0; 14, 16 and 19 the
drains with 'e', 'x' and a late 'l'; 15 value check; 18 a failed load in
the caller's transaction. Each test makes its guard fire.
Run: python3 test/load_rules_8_19_test.py
"""
import logging
import os
import struct
import sys
import types
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import bulk_load_test as bl  # noqa: E402
from bulk_load_test import core, load, _conn, _raises  # noqa: E402
import load_followup_test as lf  # noqa: E402
import cancel_188_test as c188  # noqa: E402
import hostile_frames_739_test as h  # noqa: E402


# --------------------------------------------------------------- rule 8

def test_letters_only_reason_is_in_no_message():
    srv, c = _conn()
    srv.add_table("ADMIN", "FU_R8", [("ID", "INTEGER")])
    warn = lf._Warnings()
    warn.setLevel(logging.INFO)
    c.log = logging.getLogger("rules-8-19-privacy")
    c.log.propagate = False
    c.log.setLevel(logging.DEBUG)
    c.log.addHandler(warn)
    reason = "Bad numeric value Smith in column 3"
    orig = bl.check_value

    def letters(sql_type, raw):
        v, why = orig(sql_type, raw)
        return v, (why and reason)
    try:
        with mock.patch.object(bl, "check_value", letters):
            res = load.load_rows(c, "FU_R8", [(1,), ("x",)], max_errors=1)
            exc = _raises(load.BadRowsError, load.load_rows, c, "FU_R8",
                          [(1,), ("x",)])
    finally:
        c.log.removeHandler(warn)
    assert reason in res.bad_rows[0]["reason"]
    assert reason in exc.bad_rows[0]["reason"]
    assert warn.texts and not any("Smith" in t for t in warn.texts), warn.texts
    assert "Smith" not in str(exc), exc
    print("ok   rule 8: a letters-only reason is in no WARNING or exception")


# -------------------------------------------------------------- rule 11

def _refused(change, want):
    tmp, path = lf._doc_with(change)
    try:
        exc = _raises(load.LoadRulesError, load.document, path)
    finally:
        bl.shutil.rmtree(tmp)
    assert want in str(exc), (want, str(exc))


def test_rule_keys_five_checks_and_inactive_rows():
    def stat(doc):
        doc["type_rules"][0]["limits"][0]["stat"] = "min_valu"

    def tmpl(doc):
        doc["type_rules"][0]["template"] = "NUMERIC({precison},0)"

    def opt(doc):
        doc["using_options"][0]["value"] = "{log_dir}"
    _refused(stat, "min_valu")
    _refused(tmpl, "precison")
    _refused(opt, "log_dir")
    _refused(lf._row("value_refusals", "ignore_case", "yes"), "ignore_case")
    _refused(lf._set("escape_rules", "escape", "ab"), "escape")
    # A row that is switched off may name a value that is not implemented.
    def off(doc):
        doc["type_rules"][0]["limits"][0]["stat"] = "min_valu"
        doc["type_rules"][0]["is_active"] = False
        doc["column_encodings"][0]["encoding"] = "ebcdic"
        doc["column_encodings"][0]["is_active"] = False
    tmp, path = lf._doc_with(off)
    try:
        load.document(path)
    finally:
        bl.shutil.rmtree(tmp)
    print("ok   rule 11: five checks refuse a bad copy; inactive rows pass")


# ------------------------------------------------------- rules 13 and 17

def _st(dev, ino):
    return types.SimpleNamespace(st_dev=dev, st_ino=ino)


def test_same_file_needs_a_real_inode():
    assert core._same_file(_st(1, 5), _st(1, 5)) is True
    assert core._same_file(_st(1, 0), _st(1, 0)) is False
    assert core._same_file(_st(1, 5), _st(2, 5)) is False
    assert core._same_file(_st(1, 5), _st(1, 6)) is False
    # An unload file whose name now gives inode 0 for every file is never
    # removed (rule 17: the driver does not trust what it cannot prove).
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        name = os.path.join(d, "u.txt")
        fh = open(name, "wb")
        st = os.fstat(fh.fileno())
        conn = _conn()[1]
        conn._unload_created = [(name, fh, st, None)]
        zero = types.SimpleNamespace(st_mode=st.st_mode, st_dev=st.st_dev,
                                     st_ino=0)
        warn = lf._Warnings()
        conn.log = logging.getLogger("rules-8-19-inode")
        conn.log.propagate = False
        conn.log.addHandler(warn)
        with mock.patch.object(os, "stat", return_value=zero):
            conn._remove_failed_unloads(RuntimeError("x"))
        conn.log.removeHandler(warn)
        assert any("cannot prove same file: inode 0" in t
                   for t in warn.texts), warn.texts
        assert os.path.exists(name), "a file of inode 0 was removed"
    print("ok   rules 13/17: inode 0 never proves the same file")


# ------------------------------------------------ rules 14, 16 and 19

def _e_frame(logdir=b"/w", cname=b"T", data=b"LOG"):
    return (b"e" + b"\0" * 4 + struct.pack("!i", len(logdir) + 1) + logdir
            + b"\0" + cname + b"\0" + struct.pack("!i", 1)
            + struct.pack("!i", len(data)) + data + struct.pack("!i", 0))


X_FRAME = b"x" + b"\0" * 4 + struct.pack("!i", 7)
L_FRAME = (b"l" + b"\0" * 4 + b"\0" * 4 + b"/tmp/f\0" + struct.pack("!i", 1)
           + struct.pack("!i", 2) + struct.pack("!i", 65536))


class _FramesNps(c188.SlowNps):
    """After the cancel the server sends `frames`, the error and 'Z'. The
    bytes that the driver writes while it drains go to `eaten`."""
    frames = b""

    def __init__(self, lst):
        c188.SlowNps.__init__(self, lst)
        self.eaten = []

    def _wait_for_cancel(self, srv, n):
        if self.running and not self.out:
            self.listener.applied.wait(3)
            self.drain_started = bool(self.frames)
            self.out += self.frames
            self._fail(self.cancel_text)
            self.running = False
            self.out += b"Z\x00\x00\x00\x00\x00\x00\x00\x00"

    def write(self, buf):
        if self.frames and not self.running and self.eaten is not None \
                and self.drain_started:
            self.eaten.append(bytes(buf))
            return
        c188.SlowNps.write(self, buf)

    drain_started = False


def _drain_case(frames, exc):
    lst = c188.CancelListener()
    srv = _FramesNps(lst)
    srv.frames = frames
    c = c188._conn(srv, lst)
    c188._interrupt_first_type_read(srv, exc)
    try:
        c.cursor().execute("CALL sw188_loop()")
    except (Exception, KeyboardInterrupt):
        pass
    assert c._sock is not None, "the drain closed the connection"
    srv.frames, srv.drain_started = b"", False
    assert c188._select(c, 42) == [[42]]
    lst.close()
    return srv


def test_drain_reads_e_x_and_l_after_a_cancel_or_a_die_style_timeout():
    # A die-style timeout: an exception raised by the timer, not cancel().
    for exc in (RuntimeError("timer died"), KeyboardInterrupt()):
        _drain_case(_e_frame() + X_FRAME, exc)
    srv = _drain_case(L_FRAME, RuntimeError("timer died"))
    sent = b"".join(srv.eaten)
    assert sent.endswith(core._EXTAB_ERROR_FRAME), sent
    assert struct.pack("!i", 1) in sent[:4], sent
    print("ok   rules 14/19: the drain reads e, x and a late l to Z, "
          "answers l with the error frame")


def test_drain_after_e_error_reads_e_and_x():
    err = h.fr(b"E", b"ERROR:  load failed\n\0")
    good = h.P + h.ONE + h.fr(b"D", b"\x80" + h.val(b"r2")) + \
        h.tag(b"SELECT") + h.Z
    for mid in (_e_frame(), X_FRAME[:5] + struct.pack("!i", 9)):
        out, conn = h.run([err + mid + h.Z, good],
                          sqls=("insert 1", "select 2"))
        assert "load failed" in out[0][1], out
        assert out[1] == ("ok", (["r2"],)), out
        assert conn._sock is not None
    print("ok   rule 16: E, e, Z and E, x, Z drain to Z, connection usable")


# --------------------------------------------------------------- rule 15

def test_value_checks_for_each_kind():
    srv, c = _conn()
    srv.add_table("ADMIN", "FU_R15", [("R", "REAL")])
    # '1,5' for a REAL is a data error of the server, never 1.
    exc = _raises(load.BadRowsError, load.load_rows, c, "FU_R15", [("1,5",)])
    assert exc.bad_rows[0]["row"] == 1
    assert srv.data[("ADMIN", "FU_R15")] == []
    tmp, path = bl._csv('r\n"1,5"\n')
    try:
        _raises(load.BadRowsError, load.load_csv, c, "FU_R15", path)
    finally:
        bl.shutil.rmtree(tmp)
    assert srv.data[("ADMIN", "FU_R15")] == []
    # A timestamp with a sub-microsecond fraction is refused, never cut.
    import datetime

    class Ts(datetime.datetime):
        nanosecond = 123
    ts = Ts(2024, 1, 2, 3, 4, 5, 6)
    srv.add_table("ADMIN", "FU_R15T", [("T", "TIMESTAMP")])
    exc = _raises(core.DataError, load.load_rows, c, "FU_R15T", [(ts,)])
    assert "nanoseconds" in str(exc), exc
    assert srv.data[("ADMIN", "FU_R15T")] == []
    print("ok   rule 15: 1,5 for a float is an error; sub-microsecond refused")


# --------------------------------------------------------------- rule 18

def test_failed_load_in_caller_tx_allows_only_rollback():
    def count(srv):
        srv.extra_count = 1

    def not_read(srv):
        srv.read_file = False

    def elsewhere(srv):
        srv.log_dir_override = os.path.realpath(other)
    import tempfile
    with tempfile.TemporaryDirectory() as other:
        cases = [("count above rows sent", count, [(1,), (2,)], 0),
                 ("file never read", not_read, [(1,)], 0),
                 ("log outside the work dir", elsewhere, [(1,), ("x",)], 1)]
        for what, setup, rows, max_errors in cases:
            srv, c = _conn(autocommit=False)
            srv.add_table("ADMIN", "FU_R18", [("I", "INTEGER")])
            setup(srv)
            _raises(core.Error, load.load_rows, c, "FU_R18", rows,
                    max_errors=max_errors)
            sent = len(srv.sent)
            _raises(core.Error, c.commit)
            assert not [q for q in srv.sent[sent:]
                        if q.split()[0].lower() == "commit"], (what, srv.sent)
            c.rollback()
            assert not c.in_transaction and not c._tx_failed, what
    print("ok   rule 18: a failed load in the caller's tx: COMMIT throws, "
          "ROLLBACK works")


if __name__ == "__main__":
    test_letters_only_reason_is_in_no_message()
    test_rule_keys_five_checks_and_inactive_rows()
    test_same_file_needs_a_real_inode()
    test_drain_reads_e_x_and_l_after_a_cancel_or_a_die_style_timeout()
    test_drain_after_e_error_reads_e_and_x()
    test_value_checks_for_each_kind()
    test_failed_load_in_caller_tx_allows_only_rollback()

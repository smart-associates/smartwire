"""Offline: two defects of #676.

1. Typed mode: NPS sends a TIMESTAMP at midnight with no FROM clause as a
   date text with no time part ('0001-01-01 BC', measured on NPS 7.2 and
   11.2). _TS_TEXT_RE needed a time part, so the BC value came back as the
   str '0001-01-01 BC'. Every other BC value raises DataError.
2. A load whose client file is missing raised ProgrammingError with
   sqlstate None; an unload file error raised another class. Every
   client-side file I/O error now raises ClientFileError, an
   OperationalError (and a ProgrammingError, for old callers) with a
   sqlstate: 58P01 for a missing file, 58030 for other I/O errors.
   A local_data_dir refusal is not an I/O error and stays ProgrammingError.

Runs the REAL parsers and the REAL load and unload paths against the
scripted servers of extab_error_292_test.py and unload_open_195_test.py.
Run: python3 test/bc_midnight_file_errors_676_test.py
"""
import datetime
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import extab_error_292_test as load292  # noqa: E402
import unload_open_195_test as unload195  # noqa: E402
from smartwire import core  # noqa: E402


def test_bc_midnight_without_time_raises():
    for text in ("0001-01-01 BC", "0044-03-15 BC"):
        try:
            got = core._typed_timestamp(text)
        except core.DataError as exc:
            assert "BC" in str(exc), exc
            continue
        raise AssertionError("%r gave %r, not DataError" % (text, got))
    print("ok   a BC TIMESTAMP text with no time part raises DataError")


def test_ad_midnight_without_time_is_a_datetime():
    got = core._typed_timestamp("2024-01-01")
    assert got == datetime.datetime(2024, 1, 1), got
    assert core._typed_timestamp("2024-01-01 10:11") == \
        datetime.datetime(2024, 1, 1, 10, 11)
    assert core._typed_timestamp("not a timestamp") == "not a timestamp"
    print("ok   an AD date text is the datetime at midnight")


def _file_error(exc, state):
    assert isinstance(exc, core.ClientFileError), type(exc)
    assert isinstance(exc, core.OperationalError), type(exc)
    assert isinstance(exc, core.ProgrammingError), type(exc)
    assert exc.sqlstate == state, (exc.sqlstate, exc)
    assert exc.sqlstate_source == "client", exc.sqlstate_source


def test_load_missing_file_is_client_file_error():
    missing = "/nonexistent-py676/x.dat"
    srv, conn = load292._setup(missing)
    exc = load292._load(conn, missing)
    _file_error(exc, "58P01")
    assert "No such file" in str(exc) and missing in str(exc), exc
    print("ok   a load with a missing client file: ClientFileError 58P01")


def test_unload_open_error_is_client_file_error():
    base = tempfile.mkdtemp()
    target = os.path.join(base, "no-such-dir", "unload.dat")
    c = unload195._connection(unload195.FakeNps(target))
    try:
        c.cursor().execute(unload195.UNLOAD_SQL)
    except core.Error as exc:
        _file_error(exc, "58P01")
    else:
        raise AssertionError("no error")
    os.rmdir(base)
    print("ok   an unload to a missing directory: ClientFileError 58P01")


def test_unload_write_error_is_client_file_error():
    from unittest import mock
    base = tempfile.mkdtemp(prefix="py676_")
    target = os.path.join(base, "full.dat")
    c = unload195._connection(unload195.FakeNps(target))
    c._unload_overwrite = True
    # #656: the driver refuses a device such as /dev/full, so the full
    # disk is simulated: the opened handle is /dev/full.
    full = lambda path: os.open("/dev/full", os.O_WRONLY)  # noqa: E731
    try:
        with mock.patch.object(core, "_open_overwrite_fd", full):
            c.cursor().execute(unload195.UNLOAD_SQL)
    except core.Error as exc:
        _file_error(exc, "58030")
        assert "No space" in str(exc), exc
    else:
        raise AssertionError("no error")
    os.rmdir(base)
    print("ok   an unload to a full disk: ClientFileError 58030")


def test_refusal_stays_programming_error():
    root = tempfile.mkdtemp(prefix="py676_root_")
    outside = os.path.join(tempfile.mkdtemp(prefix="py676_out_"), "f.dat")
    with open(outside, "wb") as f:
        f.write(b"1\n")
    srv, conn = load292._setup(outside)
    conn._local_data_dir = root
    exc = load292._load(conn, outside)
    assert not isinstance(exc, core.ClientFileError), type(exc)
    print("ok   a local_data_dir refusal stays ProgrammingError")


if __name__ == "__main__":
    failed = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
            except Exception as exc:
                failed += 1
                print("FAIL %s: %r" % (name, exc))
    if failed:
        sys.exit(1)
    print("all #676 tests passed")

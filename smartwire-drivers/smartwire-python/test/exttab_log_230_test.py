"""Offline: external-table log files and refusal texts with local_data_dir
(issue #230).

1. A correct load from a file inside local_data_dir raised "path refused"
   AFTER the server committed the rows: the server asked for its log file
   in its default log directory (/tmp), outside local_data_dir. A caller
   who saw the error loaded the rows twice. Now the driver writes a log,
   bad-row or statistics file that the server names outside local_data_dir
   to the same file name inside local_data_dir. When that file cannot be
   written either (for example a symlink), the driver skips it. Both cases
   give a WARNING and a cursor notice, never an error: the log file does
   not change the outcome of the load.
2. A load from a path outside local_data_dir gave only the server text
   "Transaction rolled back by client". The refusal reason was dropped.
   Now the error has both.
3. A missing load file named only the relative name that the server sent.
   Now the error names the client path too.

Run: python3 test/exttab_log_230_test.py
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "driver-src"))
sys.path.insert(0, HERE)
os.environ.pop("NZPY_CLIENT_TYPE", None)
from smartwire import core  # noqa: E402
import local_data_dir_test as ldd  # noqa: E402

i32 = core.i_pack


def _e_frame(directory, name, data, log_type=1):
    d = directory.encode() + b"\x00"
    return (b"e" + ldd.MARK + i32(len(d)) + d + name.encode() + b"\x00"
            + i32(log_type) + i32(len(data)) + data + i32(0))


def _error_frame(text):
    d = ("ERROR:  " + text + "\x00").encode()
    return b"E" + ldd.MARK + i32(len(d)) + d


def _run(conn):
    """Returns (exception or None, cursor)."""
    cur = core.Cursor.__new__(core.Cursor)
    cur.notices = []
    try:
        conn.execute(cur, "insert into t select * from external 'x'", None)
    except core.ProgrammingError as exc:
        return exc, cur
    return None, cur


def test_log_outside_root_goes_inside_without_error(tmp):
    root = os.path.join(tmp, "root")
    logdir = os.path.join(tmp, "srvtmp")
    os.mkdir(logdir)
    for log_type, ext in ((1, ".nzlog"), (2, ".nzbad"), (3, ".nzstats")):
        conn, _, stream = ldd._conn(
            _e_frame(logdir, "T.ADMIN.DB", b"LOG%d" % log_type, log_type)
            + ldd.READY, root)
        exc, cur = _run(conn)
        assert exc is None, "%s: the load ended with an error after the " \
            "server finished it: %s" % (ext, exc)
        inside = os.path.join(root, "T.ADMIN.DB" + ext)
        with open(inside, "rb") as f:
            assert f.read() == b"LOG%d" % log_type, ext
        assert not os.path.exists(os.path.join(logdir, "T.ADMIN.DB" + ext))
        assert stream.read() == b"", "the driver did not read to 'Z'"
        text = " ".join(cur.notices)
        assert "local_data_dir" in text and inside in text, cur.notices
        assert os.path.join(logdir, "T.ADMIN.DB" + ext) in text, cur.notices
    print("ok   .nzlog/.nzbad/.nzstats outside local_data_dir: written "
          "inside it, no error, a notice names both paths")


def test_log_refused_inside_too_is_skipped_without_error(tmp):
    root = os.path.join(tmp, "root")
    outside = os.path.join(tmp, "victim.dat")
    with open(outside, "wb") as f:
        f.write(b"ORIGINAL")
    os.symlink(outside, os.path.join(root, "srvlog.nzlog"))
    for logdir in (root, tmp):
        conn, _, stream = ldd._conn(
            _e_frame(logdir, "srvlog", b"LOGDATA") + ldd.READY, root)
        exc, cur = _run(conn)
        assert exc is None, exc
        with open(outside, "rb") as f:
            assert f.read() == b"ORIGINAL", "the file outside was written"
        assert stream.read() == b""
        text = " ".join(cur.notices)
        # #656: the link is never followed; the log gets a fresh name.
        assert "srvlog.nzlog.2" in text, cur.notices
        os.remove(os.path.join(root, "srvlog.nzlog.2"))
    print("ok   a log file that is refused inside local_data_dir too: "
          "skipped, no error, the outside file is untouched")


def test_log_open_error_is_skipped_without_error(tmp):
    """An OSError of the log open (here: a directory with the file name)
    skips the file; the stream is still read to 'Z'."""
    root = os.path.join(tmp, "root")
    os.mkdir(os.path.join(root, "srvlog.nzlog"))
    conn, _, stream = ldd._conn(
        _e_frame(tmp, "srvlog", b"LOGDATA") + ldd.READY, root)
    # #656: an existing name gets a fresh name; one try makes it an error.
    tries, core._LOG_NAME_TRIES = core._LOG_NAME_TRIES, 1
    try:
        exc, cur = _run(conn)
    finally:
        core._LOG_NAME_TRIES = tries
    assert exc is None, exc
    assert stream.read() == b"", "the driver did not read to 'Z'"
    assert "not written" in " ".join(cur.notices), cur.notices
    print("ok   a log open error: skipped, no error, stream in step")


def test_log_refusal_keeps_an_earlier_load_refusal(tmp):
    """Guard: a load refusal before the log frame still raises."""
    root = os.path.join(tmp, "root")
    outside = os.path.join(tmp, "data.csv")
    with open(outside, "wb") as f:
        f.write(b"1,a\n")
    conn, _, _ = ldd._conn(
        ldd._l_frame(outside) + _e_frame(tmp, "srvlog", b"LOGDATA")
        + ldd.READY, root)
    exc, _ = _run(conn)
    assert exc is not None and "outside" in str(exc), exc
    print("ok   a load refusal before the log frame still raises")


def test_load_refusal_text_survives_the_server_error(tmp):
    root = os.path.join(tmp, "root")
    outside = os.path.join(tmp, "data.csv")
    with open(outside, "wb") as f:
        f.write(b"1,a\n")
    conn, _, _ = ldd._conn(
        ldd._l_frame(outside)
        + _error_frame("Transaction rolled back by client") + ldd.READY,
        root)
    exc, _ = _run(conn)
    assert exc is not None
    text = str(exc)
    assert "Transaction rolled back by client" in text, text
    assert "external-table path refused" in text, text
    assert outside in text and "local_data_dir" in text, text
    print("ok   load outside local_data_dir: the error has the server text "
          "and the refusal reason")


def test_missing_load_file_names_the_client_path(tmp):
    cwd = os.getcwd()
    os.chdir(tmp)
    try:
        conn, _, _ = ldd._conn(
            ldd._l_frame("nope_230.csv")
            + _error_frame("External table load failed") + ldd.READY, None)
        exc, _ = _run(conn)
    finally:
        os.chdir(cwd)
    assert exc is not None
    text = str(exc)
    assert os.path.join(tmp, "nope_230.csv") in text, text
    print("ok   a missing load file: the error names the client path")


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items())
             if k.startswith("test_") and callable(v)]
    failed = 0
    for t in tests:
        with tempfile.TemporaryDirectory() as tmp:
            tmp = os.path.realpath(tmp)
            os.mkdir(os.path.join(tmp, "root"))
            try:
                t(tmp)
            except Exception as exc:  # report every test, then fail
                failed += 1
                print("FAIL %s: %s: %s" % (t.__name__, type(exc).__name__,
                                           exc))
    if failed:
        print("%d of %d external-table log tests FAILED"
              % (failed, len(tests)))
        sys.exit(1)
    print("all %d external-table log tests passed" % len(tests))

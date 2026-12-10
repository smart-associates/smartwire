"""Offline: #862. A failed unload left a 0-byte or partial file.

The #656 rule (no overwrite) then refused the retry of the same unload. Now
the driver removes the file that it created by an exclusive create in this
statement when the statement fails, but only when the name still points at
the same file (st_dev and st_ino). Overwrite mode keeps the file. Drives
the REAL Connection.query against a loopback fake server.
Run: python3 test/unload_failed_cleanup_862_test.py
"""
import asyncio
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, ".."))
import smartwire_async  # noqa: E402
from exttab_symlink_test import MARK, READY, _query, _u_frame, i32  # noqa: E402

TEXT = b"ERROR:  External Table : count of bad input rows reached maxerrors limit\0"
ERROR = b"E" + MARK + i32(len(TEXT)) + TEXT


def _failing(path):
    return _u_frame(path, b"1|a\n") + ERROR + READY


async def test_failed_unload_removed_then_retry():
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        target = os.path.join(root, "out.txt")
        for use_root in (None, root):
            err, _ = await _query(_failing(target), use_root)
            assert err and "maxerrors" in err, err
            assert not os.path.lexists(target), "the failed unload left the file"
            err, _ = await _query(_u_frame(target, b"ROW\n") + READY, use_root)
            assert err is None, "the retry failed: %s" % err
            with open(target, "rb") as f:
                assert f.read() == b"ROW\n"
            os.remove(target)
    print("ok   failed unload: file removed, retry succeeds (with and without local_data_dir)")


async def test_swapped_name_not_removed():
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        target = os.path.join(root, "out.txt")
        real = smartwire_async.Connection._remove_failed_unloads

        def swap_first(self, exc):
            os.rename(target, target + ".moved")
            with open(target, "wb") as f:
                f.write(b"other\n")
            return real(self, exc)

        smartwire_async.Connection._remove_failed_unloads = swap_first
        try:
            err, _ = await _query(_failing(target), None)
        finally:
            smartwire_async.Connection._remove_failed_unloads = real
        assert err and "maxerrors" in err, err
        with open(target, "rb") as f:
            assert f.read() == b"other\n", "the swapped file was changed"
        assert os.path.exists(target + ".moved")
    print("ok   swapped name: the other file stays")


async def test_overwrite_and_success_keep_file():
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        target = os.path.join(root, "out.txt")
        with open(target, "wb") as f:
            f.write(b"old\n")
        err, _ = await _query(_failing(target), None, True)
        assert err and os.path.exists(target), "overwrite mode removed the file"
        os.remove(target)
        err, _ = await _query(_u_frame(target, b"ROW\n") + READY, None)
        assert err is None and os.path.exists(target), err
    print("ok   unload_overwrite=True and success: the file stays")


async def test_failed_removal_in_error():
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        target = os.path.join(root, "out.txt")
        real = smartwire_async._unload_unlink

        def refuse(p, *a, **k):
            raise PermissionError(13, "Permission denied", p)

        smartwire_async._unload_unlink = refuse
        try:
            err, _ = await _query(_failing(target), None)
        finally:
            smartwire_async._unload_unlink = real
        assert err and "maxerrors" in err, err
        assert "could not remove" in err and target in err, err
    print("ok   failed removal: the server error stays, the error names it")


async def test_later_statement_error_keeps_earlier_file():
    # #862 review: an error of a LATER statement must not remove the file
    # that an EARLIER statement unloaded well.
    with tempfile.TemporaryDirectory() as tmp:
        target = os.path.join(os.path.realpath(tmp), "out.txt")
        tag = b"INSERT 0 1\0"
        script = (_u_frame(target, b"1|a\n") + b"C" + MARK + i32(len(tag)) + tag
                  + b"E" + MARK + i32(len(b"ERROR:  division by zero\0"))
                  + b"ERROR:  division by zero\0" + READY)
        err, _ = await _query(script, None)
        assert err and "division by zero" in err, err
        with open(target, "rb") as f:
            assert f.read() == b"1|a\n", "the good unload file was removed"
    print("ok   later statement fails: the earlier good file stays")


async def test_swapped_directory_not_followed():
    # #862 review: the removal uses the parent fd from the create.
    with tempfile.TemporaryDirectory() as tmp:
        d = os.path.join(os.path.realpath(tmp), "d")
        os.mkdir(d)
        target = os.path.join(d, "out.txt")
        real = smartwire_async.Connection._remove_failed_unloads

        def swap_dir(self, exc):
            os.rename(d, d + ".moved")
            os.mkdir(d)
            with open(target, "wb") as f:
                f.write(b"other\n")
            return real(self, exc)

        smartwire_async.Connection._remove_failed_unloads = swap_dir
        try:
            err, _ = await _query(_failing(target), None)
        finally:
            smartwire_async.Connection._remove_failed_unloads = real
        with open(target, "rb") as f:
            assert f.read() == b"other\n", "the file in the new directory changed"
        assert not os.path.exists(os.path.join(d + ".moved", "out.txt")), \
            "the created file in the moved directory was not removed"
    print("ok   swapped directory: the removal uses the parent fd")


async def main():
    failed = 0
    for t in (test_failed_unload_removed_then_retry, test_swapped_name_not_removed,
              test_overwrite_and_success_keep_file, test_failed_removal_in_error,
              test_later_statement_error_keeps_earlier_file,
              test_swapped_directory_not_followed):
        try:
            await t()
        except Exception as exc:
            failed += 1
            print("FAIL %s: %r" % (t.__name__, exc))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    asyncio.run(main())

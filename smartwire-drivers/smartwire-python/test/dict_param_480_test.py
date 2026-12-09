"""Offline: a dict parameter is refused (#480).

Before the fix, render() put str(dict) into the SQL text: the server stored
the Python repr "{'a': 1}", which is not JSON and not what the caller meant.
Now execute() raises NotSupportedError and sends nothing.
Run: python3 test/dict_param_480_test.py
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nextset_154_test as base  # noqa: E402
from nextset_154_test import core  # noqa: E402


def test_dict_parameter_refused():
    for value in ({"a": 1}, {}):
        srv = base.FakeNps()
        c = base._connection(srv)
        cur = c.cursor()
        try:
            cur.execute("INSERT INTO t VALUES (?)", (value,))
        except core.NotSupportedError as exc:
            assert "dict" in str(exc) and "json.dumps" in str(exc), exc
        else:
            raise AssertionError("dict %r was bound" % (value,))
        assert srv.sent == [], srv.sent
    print("ok   a dict parameter raises NotSupportedError; nothing is sent")


def test_str_parameter_still_binds():
    srv = base.FakeNps()
    c = base._connection(srv)
    cur = c.cursor()
    cur.execute("SELECT ?", ('{"a": 1}',))
    assert any("'{\"a\": 1}'" in s for s in srv.sent), srv.sent
    print("ok   JSON text as str still binds")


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
    print("all #480 tests passed")

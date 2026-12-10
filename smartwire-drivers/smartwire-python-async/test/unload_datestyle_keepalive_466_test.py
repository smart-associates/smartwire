"""Offline: #466 unload replaces the file and a relative name resolves
against local_data_dir; #488 SET DATESTYLE refused before the send; #450
tcp_keepalive values. Run: python test/unload_datestyle_keepalive_466_test.py
"""
import asyncio
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, ".."))
import smartwire_async  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402
from exttab_symlink_test import READY, _query, _u_frame  # noqa: E402


async def test_unload():
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.realpath(tmp)
        target = os.path.join(root, "out.txt")
        for use_root in (root, None):
            with open(target, "wb") as f:
                f.write(b"OLD-ROW\n" * 5)
            for _ in range(2):
                # #656: the replace needs unload_overwrite=True.
                err, _ = await _query(_u_frame(target, b"ROW\n") + READY, use_root, True)
                assert err is None, err
            with open(target, "rb") as f:
                got = f.read()
            assert got == b"ROW\n", (use_root, got)
        err, _ = await _query(_u_frame("rel466.txt", b"ROW\n") + READY, root)
        assert err is None, err
        assert os.path.exists(os.path.join(root, "rel466.txt"))
        assert not os.path.exists("rel466.txt")
    print("ok   #466 unload replaces the file; relative name under local_data_dir")


async def test_datestyle():
    yes = ["SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'",
           "  /* c */ Set  DateStyle = ISO", "select 1; SET DATESTYLE TO SQL",
           "SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german"]
    no = ["select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1",
          "SET TIME ZONE 'UTC'", "select datestyle from t",
          'select 1 as "x;set datestyle"', "SHOW DATESTYLE"]
    for q in yes:
        assert smartwire_async._sets_datestyle(q), q
    for q in no:
        assert not smartwire_async._sets_datestyle(q), q
    sent = bytearray()

    class W:
        def write(self, b):
            sent.extend(b)

        async def drain(self):
            pass

        def close(self):
            pass

        def get_extra_info(self, name, default=None):
            return default

    conn = Connection(asyncio.StreamReader(), W(), "h", "SYSTEM", "u")
    try:
        await conn.query("SET DATESTYLE TO 'GERMAN'")
    except SmartWireError as e:
        assert "DATESTYLE" in str(e) and "#488" in str(e), e
    else:
        raise AssertionError("not refused")
    assert not sent, sent
    print("ok   #488 SET DATESTYLE refused, nothing sent")


async def test_keepalive():
    f = smartwire_async._keepalive_flag
    for v in ("no", "NO", "off", "false", "0", False):
        assert f(v) is False, v
    for v in ("yes", "On", "TRUE", "1", True):
        assert f(v) is True, v
    for v in ("maybe", "2", "", 2, None):
        try:
            await smartwire_async.connect(host="127.0.0.1", port=1, database="d",
                                          user="u", password="p", tcp_keepalive=v)
        except SmartWireError as e:
            assert "tcp_keepalive" in str(e), e
        else:
            raise AssertionError(v)
    print("ok   #450 tcp_keepalive values")


async def main():
    await test_unload()
    await test_datestyle()
    await test_keepalive()


if __name__ == "__main__":
    asyncio.run(main())

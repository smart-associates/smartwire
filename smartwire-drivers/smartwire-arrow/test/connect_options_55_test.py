"""Offline regression test for #55: the arrow wrapper passes ssl_verify,
ssl_root_cert and local_data_dir through to smartwire_async.connect.
smartwire_async.connect is replaced by a recorder; no appliance.
Run (from smartwire-arrow): python3 test/connect_options_55_test.py
"""
import asyncio
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
import smartwire_async  # noqa: E402

SEEN = []


class _Stop(Exception):
    pass


async def _record(**kw):
    SEEN.append(kw)
    raise _Stop()


smartwire_async.connect = _record
CFG = dict(host="h", database="d", user="u", password="p", security_level=2,
           ssl_verify="full", ssl_root_cert="/pin.pem", local_data_dir="/data")
WANT = {"ssl_verify": "full", "ssl_root_cert": "/pin.pem", "local_data_dir": "/data",
        # #453: the connector parses text; it must ask for the text form.
        "text_values": True}


def check(label, coro):
    SEEN.clear()
    try:
        asyncio.run(coro)
    except _Stop:
        pass
    assert SEEN, label + ": connect not called"
    for k, v in WANT.items():
        assert SEEN[-1].get(k) == v, "%s: %s=%r, want %r" % (label, k, SEEN[-1].get(k), v)
    print("ok   %s: ssl_verify, ssl_root_cert, local_data_dir passed to connect" % label)


import smartwire_arrow  # noqa: E402
kw = {k: v for k, v in CFG.items()}
check("fetch_arrow_async", smartwire_arrow.fetch_arrow_async(sql="select 1", **kw))
SEEN.clear()
try:
    smartwire_arrow.fetch_arrow(sql="select 1", **kw)
except _Stop:
    pass
assert SEEN and all(SEEN[-1].get(k) == v for k, v in WANT.items()), SEEN
print("ok   fetch_arrow: options passed to connect")

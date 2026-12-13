"""Timing of the row decode (#1112), not asserted by CI. A fake server sends
150000 rows of 9 column types; run: N=150000 PROF=1 python3 test/decode_bench_1112.py"""
import asyncio, os, struct, sys, time, datetime, cProfile, pstats
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from smartwire_async import Connection
import smartwire_async as sa

def frame(ch, body=None):
    out = ch.encode() + b"\xff\xff\xff\xff"
    if body is not None:
        out += struct.pack(">i", len(body)) + body
    return out

COLS = [("id", sa._T_INT, 4), ("big", sa._T_INT8, 8), ("num", sa._T_NUMERIC, (18 << 8) | 4),
        ("dbl", sa._T_DOUBLE, 8), ("vc", sa._T_VARCHAR, 40), ("nvc", sa._T_NVARCHAR, 40),
        ("dt", sa._T_DATE, 4), ("ts", sa._T_TIMESTAMP, 8), ("b", sa._T_BOOL, 1)]
OIDS = [23, 20, 1700, 701, 1043, 2530, 1082, 1114, 16]

def descriptor(cols):
    fixed_off = {}; off = 4
    for i, (n, t, s) in enumerate(cols):
        if t in (sa._T_VARCHAR, sa._T_NVARCHAR): continue
        fixed_off[i] = off
        off += {sa._T_INT: 4, sa._T_INT8: 8, sa._T_NUMERIC: 8, sa._T_DOUBLE: 8, sa._T_DATE: 4, sa._T_TIMESTAMP: 8, sa._T_BOOL: 1}[t]
    fixed_size = off + (off % 2)
    hdr = struct.pack(">9i", 0, 1, 0, 0, 0, 0, fixed_size, 0, len(cols))
    out = hdr; vi = 0
    for i, (n, t, s) in enumerate(cols):
        if i in fixed_off:
            out += struct.pack(">9i", t, s, 0, fixed_off[i], i, 0, 0, 1, 0)
        else:
            out += struct.pack(">9i", t, s, 0, vi, i, 0, 0, 0, 0); vi += 1
    return out, fixed_size

def row(i, fixed_size):
    rec = bytearray(fixed_size)
    struct.pack_into("<i", rec, 4, i); struct.pack_into("<q", rec, 8, i * 1000003)
    acc = 123456789012345 + i
    struct.pack_into("<I", rec, 16, acc >> 32); struct.pack_into("<I", rec, 20, acc & 0xFFFFFFFF)
    struct.pack_into("<d", rec, 24, i * 1.5 + 0.25)
    struct.pack_into("<i", rec, 32, 9000 + i % 4000)
    struct.pack_into("<q", rec, 36, (9000 + i % 4000) * 86400000000 + 3723456789)
    rec[44] = i & 1
    for s in (("name%d xyz" % i).encode("latin-1"), ("nüm%d" % i).encode()):
        ln = len(s) + 2
        rec += struct.pack("<H", ln) + s + (b"\0" if ln % 2 else b"")
    return struct.pack(">i", len(rec)) + bytes(rec)

N = int(os.environ.get("N", "150000"))
async def main():
    desc, fs = descriptor(COLS)
    rows = [frame("Y", row(i, fs)) for i in range(1000)]
    blob = b"".join(rows[i % 1000] for i in range(N))
    t = struct.pack(">h", len(COLS)) + b"".join(
        n.encode() + b"\0" + struct.pack(">ihib", OIDS[i], 4, -1, 0) for i, (n, _, _) in enumerate(COLS))
    data = frame("T", t) + frame("X", desc) + blob + frame("C", b"SELECT %d\0" % N) + frame("Z", b"")
    async def serve(r, w):
        try:
            while True:
                await r.readexactly(5); await r.readuntil(b"\0")
                w.write(data); await w.drain()
        except Exception: pass
        finally: w.close()
    srv = await asyncio.start_server(serve, "127.0.0.1", 0)
    port = srv.sockets[0].getsockname()[1]
    rd, wr = await asyncio.open_connection("127.0.0.1", port)
    c = Connection(rd, wr, "h", "d", "u")
    prof = cProfile.Profile() if os.environ.get("PROF") else None
    t0 = time.perf_counter(); c0 = time.process_time()
    if prof: prof.enable()
    if os.environ.get("STREAM"):          # the path of c.stream(): batches of rows
        rows = []
        async with c.stream("SELECT * FROM t") as st:
            async for r in st:
                rows.append(r)
        class res: pass
        res.rows = rows
    else:
        res = await c.query("SELECT * FROM t")
    if prof: prof.disable()
    wall = time.perf_counter() - t0; cpu = time.process_time() - c0
    print(f"rows={len(res.rows)} wall={wall:.2f}s cpu={cpu:.2f}s first={res.rows[0]}")
    if prof: pstats.Stats(prof).sort_stats("tottime").print_stats(14)
    await c.close(); srv.close()
asyncio.run(main())

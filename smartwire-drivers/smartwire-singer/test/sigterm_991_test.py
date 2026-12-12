"""Offline test for #991: a SIGTERM to tap-smartwire or target-smartwire
cancels the running statement and drains its answer before the socket
closes. NPS 7.2 restarts when a socket closes in the middle of an answer
(#188), and the default SIGTERM action ends the process at once.

A fake NPS server (test/_fake_nps.py) records the order of the events.
The connector runs in a child process. POSIX only (SIGTERM).
Run (from smartwire-drivers): python3 smartwire-singer/test/sigterm_991_test.py
"""
import asyncio
import json
import os
import signal
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from _fake_nps import FakeNps, order_ok, runner_script  # noqa: E402

PATHS = [os.path.join(HERE, ".."), os.path.join(HERE, "..", "..", "smartwire-python-async")]
failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + str(detail)))
    if not cond:
        failures += 1


async def start(nps, call, tmp):
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    script = os.path.join(tmp, "runner.py")
    with open(script, "w") as fh:
        fh.write(runner_script(PATHS, port, call))
    proc = await asyncio.create_subprocess_exec(
        sys.executable, script, stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    return server, proc


async def finish(server, proc, nps):
    try:
        out, err = await asyncio.wait_for(proc.communicate(), 20)
    except asyncio.TimeoutError:
        proc.kill()
        out, err = await proc.communicate()
        err += b"\n<test: the process did not end within 20 s>"
    # Let the server task see the end of the socket.
    for _ in range(100):
        if ("eof",) in nps.events:
            break
        await asyncio.sleep(0.02)
    server.close()
    return proc.returncode, out.decode(errors="replace"), err.decode(errors="replace")


async def tap_mid_stream(tmp):
    """SIGTERM while the tap streams rows: cancel, drain, then close."""
    nps = FakeNps()
    cfg = os.path.join(tmp, "tap.json")
    with open(cfg, "w") as fh:
        json.dump({"host": "h", "database": "d", "user": "u", "password": "p",
                   "streams": [{"stream": "s", "sql": "PACED 1000000"}]}, fh)
    server, proc = await start(nps, "from smartwire_singer import tap\n"
                                    "sys.exit(tap.main(['--config', %r]))" % cfg, tmp)
    records = 0
    while records < 300:
        line = await asyncio.wait_for(proc.stdout.readline(), 20)
        if not line:
            break
        if json.loads(line).get("type") == "RECORD":
            records += 1
    proc.send_signal(signal.SIGTERM)
    # Keep the pipe empty, so that the tap never blocks on a write.
    rc, out, err = await finish(server, proc, nps)
    check("tap: rows were streaming before the SIGTERM", records >= 300, records)
    check("tap: cancel sent and the answer drained before the close", order_ok(nps.events),
          nps.events[-5:])
    check("tap: exit code 143 and a clear message", rc == 143 and "SIGTERM" in err,
          (rc, err[-400:]))


async def target_mid_query(tmp):
    """SIGTERM while the target waits for a statement: cancel, drain,
    ROLLBACK, then close."""
    nps = FakeNps()
    cfg = os.path.join(tmp, "target.json")
    with open(cfg, "w") as fh:
        json.dump({"host": "h", "database": "d", "user": "u", "password": "p",
                   "local_data_dir": tmp}, fh)
    server, proc = await start(nps, "from smartwire_singer import target\n"
                                    "sys.exit(target.main(['--config', %r]))" % cfg, tmp)
    proc.stdin.write((json.dumps({"type": "SCHEMA", "stream": "S", "key_properties": [],
                                  "schema": {"properties": {"ID": {"type": "integer"}}}})
                      + "\n").encode())
    await proc.stdin.drain()
    for _ in range(500):
        if any(e[0] == "sql" and "_v_table" in e[1] for e in nps.events):
            break
        await asyncio.sleep(0.02)
    await asyncio.sleep(0.2)
    proc.send_signal(signal.SIGTERM)
    rc, out, err = await finish(server, proc, nps)
    names = [e[1] if e[0] == "sql" else e[0] for e in nps.events]
    check("target: cancel sent and the answer drained before the close", order_ok(nps.events),
          nps.events)
    check("target: ROLLBACK after the drain, before the close",
          "ROLLBACK" in names and names.index("ROLLBACK") > names.index("answered")
          and names.index("ROLLBACK") < names.index("eof"), names)
    check("target: exit code 143", rc == 143 and "SIGTERM" in err, (rc, err[-400:]))


async def target_idle_on_stdin(tmp):
    """SIGTERM while the target waits for input, with no statement in
    flight: the target ends at once (no cancel needed)."""
    nps = FakeNps()
    cfg = os.path.join(tmp, "target.json")
    with open(cfg, "w") as fh:
        json.dump({"host": "h", "database": "d", "user": "u", "password": "p",
                   "local_data_dir": tmp}, fh)
    server, proc = await start(nps, "from smartwire_singer import target\n"
                                    "sys.exit(target.main(['--config', %r]))" % cfg, tmp)
    await asyncio.wait_for(nps.connected.wait(), 20)
    await asyncio.sleep(0.5)
    proc.send_signal(signal.SIGTERM)
    rc, out, err = await finish(server, proc, nps)
    check("target idle: ends on SIGTERM with stdin still open", rc == 143 and "SIGTERM" in err,
          (rc, err[-400:]))
    check("target idle: no cancel, the socket closed", nps.events[-1:] == [("eof",)]
          and not any(e[0] == "cancel" for e in nps.events), nps.events)


async def main():
    with tempfile.TemporaryDirectory() as tmp:
        await tap_mid_stream(tmp)
        await target_mid_query(tmp)
        await target_idle_on_stdin(tmp)


if os.name != "posix":
    print("skip: SIGTERM needs POSIX")
    sys.exit(0)
asyncio.run(main())
print("%d failure(s)" % failures)
sys.exit(1 if failures else 0)

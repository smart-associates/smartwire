"""Offline test for #992: a SIGTERM to the Airbyte connector cancels the
running statement and drains its answer before the socket closes. NPS
7.2 restarts when a socket closes in the middle of an answer (#188). The
image runs python as PID 1, which gets no default SIGTERM action: the
platform then kills the container after its grace time.

A fake NPS server (test/_fake_nps.py) records the order of the events.
The connector runs in a child process. POSIX only (SIGTERM).
Run (from smartwire-drivers): python3 smartwire-airbyte/test/sigterm_992_test.py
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
CFG = {"host": "h", "database": "d", "user": "u", "password": "p"}
failures = 0


def check(label, cond, detail=""):
    global failures
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + str(detail)))
    if not cond:
        failures += 1


def put(tmp, name, obj):
    path = os.path.join(tmp, name)
    with open(path, "w") as fh:
        json.dump(obj, fh)
    return path


async def start(nps, argv, tmp):
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    script = os.path.join(tmp, "runner.py")
    with open(script, "w") as fh:
        fh.write(runner_script(PATHS, port, "from smartwire_airbyte import connector\n"
                                            "sys.exit(connector.main(%r))" % (argv,)))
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
    for _ in range(100):
        if ("eof",) in nps.events:
            break
        await asyncio.sleep(0.02)
    server.close()
    return proc.returncode, out.decode(errors="replace"), err.decode(errors="replace")


def trace(out):
    msgs = [json.loads(line) for line in out.splitlines() if line.strip().startswith("{")]
    t = [m for m in msgs if m.get("type") == "TRACE"]
    return t[-1]["trace"]["error"]["message"] if t else ""


async def read_mid_stream(tmp):
    nps = FakeNps()
    cfg = put(tmp, "src.json", {**CFG, "streams": [{"name": "s1", "sql": "PACED 1000000"}]})
    cat = put(tmp, "cat.json", {"streams": [{"stream": {"name": "s1"},
                                             "sync_mode": "full_refresh"}]})
    server, proc = await start(nps, ["read", "--config", cfg, "--catalog", cat], tmp)
    records, tail = 0, []
    while records < 300:
        line = await asyncio.wait_for(proc.stdout.readline(), 20)
        if not line:
            break
        if json.loads(line).get("type") == "RECORD":
            records += 1
    proc.send_signal(signal.SIGTERM)
    rc, out, err = await finish(server, proc, nps)
    check("read: rows were streaming before the SIGTERM", records >= 300, records)
    check("read: cancel sent and the answer drained before the close", order_ok(nps.events),
          nps.events[-5:])
    check("read: TRACE error names SIGTERM, exit code 1, no STATE",
          rc == 1 and "SIGTERM" in trace(out) and '"STATE"' not in out, (rc, trace(out), err[-300:]))


async def write_mid_query(tmp):
    nps = FakeNps()
    cfg = put(tmp, "dst.json", {**CFG, "local_data_dir": tmp})
    cat = put(tmp, "dcat.json", {"streams": [{"stream": {"name": "s1", "json_schema": {
        "properties": {"ID": {"type": "integer"}}}}, "destination_sync_mode": "append"}]})
    server, proc = await start(nps, ["write", "--config", cfg, "--catalog", cat], tmp)
    for _ in range(500):
        if any(e[0] == "sql" and "_v_table" in e[1] for e in nps.events):
            break
        await asyncio.sleep(0.02)
    await asyncio.sleep(0.2)
    proc.send_signal(signal.SIGTERM)
    rc, out, err = await finish(server, proc, nps)
    names = [e[1] if e[0] == "sql" else e[0] for e in nps.events]
    check("write: cancel sent and the answer drained before the close", order_ok(nps.events),
          nps.events)
    check("write: ROLLBACK after the drain, before the close",
          "ROLLBACK" in names and names.index("answered") < names.index("ROLLBACK")
          < names.index("eof"), names)
    check("write: TRACE error names SIGTERM, exit code 1", rc == 1 and "SIGTERM" in trace(out),
          (rc, trace(out), err[-300:]))


async def write_idle_on_stdin(tmp):
    nps = FakeNps()
    cfg = put(tmp, "dst.json", {**CFG, "local_data_dir": tmp})
    cat = put(tmp, "ecat.json", {"streams": []})
    server, proc = await start(nps, ["write", "--config", cfg, "--catalog", cat], tmp)
    for _ in range(500):
        if ("sql", "BEGIN") in nps.events:
            break
        await asyncio.sleep(0.02)
    await asyncio.sleep(0.3)
    proc.send_signal(signal.SIGTERM)
    rc, out, err = await finish(server, proc, nps)
    names = [e[1] if e[0] == "sql" else e[0] for e in nps.events]
    check("write idle: ends on SIGTERM with stdin still open", rc == 1 and "SIGTERM" in trace(out),
          (rc, trace(out), err[-300:]))
    check("write idle: ROLLBACK, no cancel, then the close",
          names[-2:] == ["ROLLBACK", "eof"] and "cancel" not in names,
          names)


async def main():
    with tempfile.TemporaryDirectory() as tmp:
        await read_mid_stream(tmp)
        await write_mid_query(tmp)
        await write_idle_on_stdin(tmp)


if os.name != "posix":
    print("skip: SIGTERM needs POSIX")
    sys.exit(0)
asyncio.run(main())
print("%d failure(s)" % failures)
sys.exit(1 if failures else 0)

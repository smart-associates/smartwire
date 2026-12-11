"""A fake NPS server and a runner for the SIGTERM tests (#992; the same file as in smartwire-singer).

FakeNps speaks the part of the protocol that smartwire_async uses after
the login: a simple query, rows, the end of a statement, and the NPS
CancelRequest (16 bytes on a new connection). It records the events in
order, so a test sees whether the client sent the cancel and read the
answer to its end BEFORE it closed the socket (NPS 7.2 restarts when a
socket closes in the middle of an answer, #188).

The connector runs in a child process (SIGTERM goes to a process).
runner_script() gives a script that replaces smartwire_async.connect with
a connection to this server and then calls the connector's main().

SQL that the fake knows (the first word decides):
  PACED n     rows of one int8 column, 100 rows each 10 ms, until a cancel
  STALL...    no answer until a cancel ("Query was cancelled.")
  SELECT 1 FROM _v_table ...  the same as STALL
  BEGIN, ROLLBACK, COMMIT     their tags
"""
import asyncio
import struct

PID, KEY = 992, 4242


def frame(ch, body):
    return ch.encode() + b"\xff\xff\xff\xff" + struct.pack(">i", len(body)) + body


DESC = frame("T", struct.pack(">h", 1) + b"X\0" + struct.pack(">ihib", 20, 8, -1, 0))


def row(i):
    v = str(i).encode()
    return frame("D", b"\x80" + struct.pack(">i", len(v) + 4) + v)


def z():
    return frame("Z", b"")


def cancelled():
    return frame("E", b"ERROR:  Query was cancelled.\n\0") + z()


class FakeNps:
    def __init__(self):
        self.events = []
        self.cancel = asyncio.Event()
        self.connected = asyncio.Event()
        self.sql_seen = asyncio.Event()

    async def serve(self, reader, writer):
        self.connected.set()
        try:
            first = await reader.readexactly(1)
            if first == b"\0":                       # CancelRequest
                _, _, pid, key = struct.unpack(">iiii", first + await reader.readexactly(15))
                self.events.append(("cancel", pid, key))
                if (pid, key) == (PID, KEY):
                    self.cancel.set()
                return
            await reader.readexactly(4)
            while True:
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.events.append(("sql", sql))
                self.sql_seen.set()
                self.cancel.clear()
                word, _, arg = sql.partition(" ")
                if word in ("BEGIN", "ROLLBACK", "COMMIT"):
                    writer.write(frame("C", word.encode() + b"\0") + z())
                elif word == "PACED":
                    writer.write(DESC)
                    n = int(arg)
                    for lo in range(0, n, 100):
                        if self.cancel.is_set():
                            break
                        writer.write(b"".join(row(i) for i in range(lo, min(lo + 100, n))))
                        await writer.drain()
                        await asyncio.sleep(0.01)
                    if self.cancel.is_set():
                        writer.write(cancelled())
                        self.events.append(("answered", "cancelled"))
                    else:
                        writer.write(frame("C", b"SELECT\0") + z())
                        self.events.append(("answered", "all rows"))
                elif word == "STALL" or sql.startswith("SELECT 1 FROM _v_table"):
                    await asyncio.wait_for(self.cancel.wait(), 30)
                    writer.write(cancelled())
                    self.events.append(("answered", "cancelled"))
                else:
                    writer.write(frame("C", b"SELECT\0") + z())
                    self.events.append(("answered", "other"))
                await writer.drain()
                await reader.readexactly(5)
        except (asyncio.IncompleteReadError, ConnectionError, asyncio.TimeoutError):
            self.events.append(("eof",))
        finally:
            writer.close()


RUNNER = r'''
import asyncio, os, sys
sys.path[:0] = {paths!r}
import smartwire_async
from smartwire_async import Connection

async def fake_connect(**kw):
    reader, writer = await asyncio.open_connection("127.0.0.1", {port})
    conn = Connection(reader, writer, "127.0.0.1", "TESTDB", "u")
    conn._text_values = True
    conn.port = {port}
    conn._backend_key = ({pid}, {key})
    return conn

smartwire_async.connect = fake_connect
{call}
'''


def runner_script(paths, port, call):
    return RUNNER.format(paths=list(paths), port=port, pid=PID, key=KEY, call=call)


def order_ok(events):
    """True when the client sent the cancel, the server answered, and only
    then the socket closed."""
    names = [e[0] for e in events]
    if "cancel" not in names or "eof" not in names:
        return False
    i_cancel = names.index("cancel")
    answered = [i for i, e in enumerate(events) if e == ("answered", "cancelled")]
    return bool(answered) and i_cancel < answered[0] < names.index("eof")

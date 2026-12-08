"""Regression tests for issue #246 (commit outcome).

1. A lost connection during the COMMIT round trip raised "COMMIT failed,
   the transaction is rolled back" (sqlstate 40000). The server may have
   committed before the link went down, so the outcome is unknown: the
   driver must raise CommitOutcomeUnknownError (sqlstate 08007) and must
   never send ROLLBACK on the dead socket.
2. commit() accepted an answer with the tag ROLLBACK as success.
3. COMMIT sent as SQL text and answered with the tag ROLLBACK read as
   success.

NPS 7.2 and 11.2 answer the COMMIT of a failed transaction with the tag
COMMIT (live fact, issue #243). No short query makes NPS send the tag
ROLLBACK, so a fake server on a loopback socket proves case 2 and 3.

Plain-script convention of this project (no pytest).
Run: python3 test/commit_outcome_246_test.py
"""
import asyncio
import os
import re
import socket
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import smartwire_async  # noqa: E402
from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


def frame(ch: str, body: bytes = None) -> bytes:
    out = ch.encode() + b"\xff\xff\xff\xff"
    if body is not None:
        out += struct.pack(">i", len(body)) + body
    return out


def z() -> bytes:
    return frame("Z", b"")


def tag(t: str) -> bytes:
    return frame("C", t.encode() + b"\0")


def error(text: str) -> bytes:
    return frame("E", ("ERROR:  " + text + "\n").encode() + b"\0")


class FakeNps:
    """Answers each statement with its own tag. `commit_mode` sets the
    answer to a statement whose first word is COMMIT or END:
      "ok"        tag COMMIT
      "rollback"  tag ROLLBACK (a server-side abort)
      "eof"       close the socket, no answer
      "reset"     reset the socket (RST), no answer
      "tag_eof"   tag COMMIT, then close before 'Z'
      "error"     a server error answer
      "ignored"   the NPS answer for an aborted transaction: the notice
                  "COMMIT ignored" and the tag COMMIT (#282)
      "ignored_eof" the notice "COMMIT ignored" and the tag COMMIT, then
                  close before 'Z' (review B1)"""

    def __init__(self, commit_mode="ok"):
        self.sent = []
        self.commit_mode = commit_mode

    def stmt(self, s: str):
        u = re.sub(r"/\*.*?\*/", " ", s).strip().upper()
        w = u.split()[0] if u else ""
        if w in ("COMMIT", "END"):
            m = self.commit_mode
            if m == "ok":
                return tag("COMMIT"), None
            if m == "rollback":
                return tag("ROLLBACK"), None
            if m == "ignored_eof":
                n = b"NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n\0"
                return frame("N", n) + tag("COMMIT"), "eof"
            if m == "ignored":
                n = b"NOTICE:  transaction is aborted, COMMIT ignored; now accepting queries\n\0"
                return frame("N", n) + tag("COMMIT"), None
            if m == "error":
                return error("commit failed on the server"), "stop"
            if m == "tag_eof":
                return tag("COMMIT"), "eof"
            return b"", m
        if w in ("BEGIN", "ROLLBACK"):
            return tag(w), None
        if w == "INSERT":
            return tag("INSERT 0 1"), None
        if w == "SELECT":
            return tag("SELECT"), None
        raise AssertionError(f"fake server: no answer for {s!r}")

    async def serve(self, reader, writer):
        try:
            while True:
                head = await reader.readexactly(5)
                assert head == b"P\xff\xff\xff\xff", head
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.sent.append(sql)
                out, end = b"", None
                # A SELECT is one statement here: its literals may hold ';'.
                parts = [sql] if sql.upper().startswith("SELECT") else sql.split(";")
                for s in parts:
                    if not s.strip():
                        continue
                    fr, end = self.stmt(s)
                    out += fr
                    if end:
                        break
                if end in ("eof", "reset"):
                    writer.write(out)
                    await writer.drain()
                    if end == "reset":
                        sock = writer.get_extra_info("socket")
                        sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER,
                                        struct.pack("ii", 1, 0))
                    break
                writer.write(out + z())
                await writer.drain()
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


async def with_conn(fn, mode="ok"):
    nps = FakeNps(mode)
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "test-host", "SWTEST", "test-user")
    try:
        await asyncio.wait_for(fn(conn, nps), 10)
    finally:
        await conn.close()
        server.close()
        await server.wait_closed()


async def expect(coro, sqlstate, what):
    try:
        await coro
    except SmartWireError as e:
        check(e.sqlstate == sqlstate, f"{what}: sqlstate {sqlstate}, got {e.sqlstate!r}: {e}")
        return e
    except Exception as e:  # a raw OSError must not reach the caller
        check(False, f"{what}: SmartWireError expected, got {e!r}")
    check(False, f"{what}: must raise (sqlstate {sqlstate}), it returned success")


# ---- 1. lost connection during COMMIT ----------------------------------------

def lost_link(mode):
    async def t(conn, nps):
        await conn.begin()
        await conn.query("INSERT INTO t VALUES (1)")
        e = await expect(conn.commit(), "08007", f"commit() with {mode}")
        check(isinstance(e, smartwire_async.CommitOutcomeUnknownError),
              f"{mode}: CommitOutcomeUnknownError, got {type(e).__name__}")
        check("unknown" in str(e) and "rolled back" not in str(e),
              f"{mode}: the text says unknown, never rolled back: {e}")
        check(nps.sent[-1] == "COMMIT", f"{mode}: no ROLLBACK on a dead socket: {nps.sent}")
        check(not conn.in_transaction, f"{mode}: the transaction state is ended")
        await expect(conn.query("SELECT 1"), None, f"{mode}: the connection is closed")
        # S4: a retry of commit() on the closed connection is never 40000.
        await expect(conn.commit(), None, f"{mode}: commit() retry on the closed connection")
    return t


async def t_tag_then_eof(conn, nps):
    # The tag COMMIT arrived before the link went down: committed.
    await conn.begin()
    await conn.commit()
    check(nps.sent == ["BEGIN", "COMMIT"], f"COMMIT tag then EOF: committed, nothing more sent: {nps.sent}")
    check(not conn.in_transaction, "COMMIT tag then EOF: no transaction")


async def t_server_error(conn, nps):
    # A server error answer on a live link: the server did not commit.
    await conn.begin()
    e = await expect(conn.commit(), "40000", "commit() with a server error answer")
    check(nps.sent == ["BEGIN", "COMMIT", "ROLLBACK"], f"server error: ROLLBACK sent: {nps.sent}")
    check(not isinstance(e, smartwire_async.CommitOutcomeUnknownError), "server error: not 08007")


async def t_commit_after_lost_link(conn, nps):
    # The link went down before commit(). commit() must not return success
    # (before the fix it returned: the lost link had ended the state).
    await conn.begin()
    conn._abandon()
    e = await expect(conn.commit(), None, "commit() on a connection lost mid-transaction")
    check("closed" in str(e), f"the text says the connection is closed: {e}")
    check(nps.sent == ["BEGIN"], f"nothing sent on the closed connection: {nps.sent}")


# ---- 2. commit() answered with ROLLBACK ----------------------------------------

async def t_api_rollback_tag(conn, nps):
    await conn.begin()
    await conn.query("INSERT INTO t VALUES (1)")
    e = await expect(conn.commit(), "40000", "commit() answered with ROLLBACK")
    check("ROLLBACK" in str(e), f"the text names the ROLLBACK answer: {e}")
    check(not conn.in_transaction, "ROLLBACK tag ends the transaction")
    check(nps.sent[-1] == "COMMIT", f"nothing sent after the ROLLBACK tag: {nps.sent}")


async def t_api_ok(conn, nps):
    await conn.begin()
    await conn.commit()
    check(not conn.in_transaction, "a normal COMMIT commits")


# ---- 3. COMMIT as SQL text ---------------------------------------------------

async def t_text_rollback_tag(conn, nps):
    for sql in ("COMMIT", "commit work", "  /* c */ Commit;", "END",
                "BEGIN; INSERT INTO t VALUES (1); COMMIT"):
        if not sql.startswith("BEGIN"):
            await conn.query("BEGIN")
        await expect(conn.query_all(sql), "40000", f"text {sql!r} answered with ROLLBACK")
        check(not conn.in_transaction, f"{sql!r}: the transaction is ended")
    # The same text as a ROLLBACK statement is a normal rollback.
    await conn.query("BEGIN")
    await conn.query("ROLLBACK")
    # A COMMIT word inside a literal, an identifier or a comment is no
    # COMMIT statement.
    await conn.query("SELECT 'commit; end'")
    await conn.query("SELECT \"commit\" -- commit\n")


async def t_text_ok(conn, nps):
    await conn.query("BEGIN")
    r = await conn.query("COMMIT")
    check(r.command_tag == "COMMIT", "text COMMIT answered with COMMIT")
    await conn.query("BEGIN")
    rs = await conn.query_all("INSERT INTO t VALUES (1); COMMIT")
    check([x.command_tag for x in rs] == ["INSERT 0 1", "COMMIT"], f"multi-statement COMMIT: {rs}")


async def t_text_eof(conn, nps):
    await conn.query("BEGIN")
    e = await expect(conn.query("COMMIT"), "08007", "text COMMIT with a lost link")
    check(isinstance(e, smartwire_async.CommitOutcomeUnknownError), "text COMMIT: 08007 class")
    check(nps.sent[-1] == "COMMIT", f"text COMMIT: no ROLLBACK on a dead socket: {nps.sent}")


# ---- 4. #282: the notice "COMMIT ignored" with the tag COMMIT ----------------

async def t_commit_ignored(conn, nps):
    # The driver did not see the failure (a server-side abort). The server
    # answers with the notice and the tag COMMIT, and has rolled back.
    await conn.begin()
    await expect(conn.commit(), "40000", "commit() answered with COMMIT ignored")
    check(not conn.in_transaction, "COMMIT ignored ends the transaction")
    for sql in ("COMMIT", "COMMIT WORK", "commit work"):
        await conn.query("BEGIN")
        await expect(conn.query(sql), "40000", f"text {sql!r} answered with COMMIT ignored")
        check(not conn.in_transaction, f"{sql!r}: COMMIT ignored ends the transaction")


# ---- 5. review fixes of PR #283 ----------------------------------------------

async def t_ignored_eof_api(conn, nps):
    # B1: the notice and the tag COMMIT arrived, then the link failed
    # before 'Z'. The server rolled back: never "committed".
    await conn.begin()
    await expect(conn.commit(), "40000", "commit(): COMMIT ignored, then EOF before 'Z'")


async def t_ignored_eof_text(conn, nps):
    await conn.query("BEGIN")
    await expect(conn.query("COMMIT"), "40000", "text COMMIT: COMMIT ignored, then EOF before 'Z'")


async def t_text_tag_eof_single(conn, nps):
    # S1: one text COMMIT whose tag COMMIT arrived, then a lost link: the
    # server committed. Return with a WARNING, as commit() does.
    await conn.query("BEGIN")
    r = await conn.query("COMMIT")
    check(r.command_tag == "COMMIT", f"text COMMIT tag then EOF returns the COMMIT result: {r}")


async def t_text_tag_eof_multi(conn, nps):
    # S1: multi-statement text keeps the raise (later statements may not
    # have run), and it is not 40000 (the tag was COMMIT).
    await conn.query("BEGIN")
    e = await expect(conn.query_all("INSERT INTO t VALUES (1); COMMIT"), None,
                     "multi-statement text COMMIT, tag COMMIT then EOF")
    check("closed" in str(e), f"the plain link error: {e}")


async def t_busy_retry(conn, nps):
    # S4: a commit() that sends nothing (the connection is busy) must not
    # read the tags of an earlier call. Old tags with COMMIT made it
    # return as committed.
    await conn.begin()
    conn._tx_end_tags["COMMIT"] = 1     # the tags of an earlier call
    conn._busy = True
    try:
        e = await expect(conn.commit(), None, "commit() on a busy connection")
        check("busy" in str(e), f"the busy error, as is: {e}")
    finally:
        conn._busy = False
    check(nps.sent == ["BEGIN"], f"nothing sent: {nps.sent}")


def t_splitter():
    # S2: when the text cannot be split (NPS accepts a nested comment, the
    # splitter refuses it), every ROLLBACK word counts, so that a ROLLBACK
    # tag never reads as a COMMIT answered with ROLLBACK.
    f = smartwire_async._tx_end_statements
    check(f("END; /* a /* b */ */ ROLLBACK") == (1, 1), f"nested comment: {f('END; /* a /* b */ */ ROLLBACK')}")
    check(f("COMMIT; ROLLBACK /* x /* y */ */") == (1, 1), "nested comment at the end")
    check(f("COMMIT; ROLLBACK; commit work; END") == (3, 1), "split text counts each statement")
    check(f("SELECT 'commit; rollback'") == (0, 0), "words in a literal do not count")
    check(f("INSERT INTO t VALUES (1)") == (0, 0), "no COMMIT word: fast path")


async def main():
    t_splitter()
    await with_conn(lost_link("eof"), "eof")
    await with_conn(lost_link("reset"), "reset")
    await with_conn(t_tag_then_eof, "tag_eof")
    await with_conn(t_server_error, "error")
    await with_conn(t_commit_after_lost_link)
    await with_conn(t_api_rollback_tag, "rollback")
    await with_conn(t_api_ok)
    await with_conn(t_text_rollback_tag, "rollback")
    await with_conn(t_text_ok)
    await with_conn(t_text_eof, "eof")
    await with_conn(t_commit_ignored, "ignored")
    await with_conn(t_ignored_eof_api, "ignored_eof")
    await with_conn(t_ignored_eof_text, "ignored_eof")
    await with_conn(t_text_tag_eof_single, "tag_eof")
    await with_conn(t_text_tag_eof_multi, "tag_eof")
    await with_conn(t_busy_retry)
    print(f"commit_outcome_246_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())

"""Regression tests for issue #156 (query protocol defects).

1. Empty or blank SQL desynced the connection: the driver returned at the
   EmptyQueryResponse 'I' and left the ReadyForQuery 'Z' in the stream.
2. Server notices (EXPLAIN plans, SHOW answers) were read and dropped.
3. After an error inside a transaction, later statements and COMMIT read
   as success (NPS answers them with the tag "*ABORT STATE*" or "COMMIT").
4. Multi-statement SQL merged its result sets into one malformed Result.

A fake NPS server on a loopback socket answers with the frames that the
lab appliances (NPS 7.2 and 11.2) sent on 2026-12-07, byte for byte in
format. The fake server keeps the transaction state the way NPS does, so
the tests can check what the driver sent and what it did NOT send.

Plain-script convention of this project (no pytest).
Run: python3 test/query_protocol_156_test.py
"""
import asyncio
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from smartwire_async import Connection, SmartWireError  # noqa: E402

checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        raise AssertionError(f"FAILED: {msg}")


# ---- wire frames, as the appliances send them --------------------------------

def frame(ch: str, body: bytes = None) -> bytes:
    out = ch.encode() + b"\xff\xff\xff\xff"
    if body is not None:
        out += struct.pack(">i", len(body)) + body
    return out


def z() -> bytes:
    return frame("Z", b"")


def tag(t: str) -> bytes:
    return frame("C", t.encode() + b"\0")


def notice(text: str) -> bytes:
    return frame("N", ("NOTICE:  " + text + "\n").encode() + b"\0")


def error(text: str) -> bytes:
    return frame("E", ("ERROR:  " + text + "\n").encode() + b"\0")


def select(name: str, value: str) -> bytes:
    """One column (oid 23), one row: P "blank", T, D, C SELECT (as NPS)."""
    t = struct.pack(">h", 1) + name.encode() + b"\0" + struct.pack(">ihib", 23, 4, -1, 0)
    v = value.encode()
    d = b"\x80" + struct.pack(">i", len(v) + 4) + v
    return frame("P", b"blank\0") + frame("T", t) + frame("D", d) + tag("SELECT")


class FakeNps:
    """Answers each simple query like NPS. Keeps in_tx and aborted state."""

    def __init__(self):
        self.sent = []          # every SQL text the driver sent
        self.in_tx = False
        self.aborted = False
        self.extra_notices = 0  # notices to send before the next SELECT
        self.slow = set()       # first SQL words whose answer comes in 2 parts

    def special(self, sql: str):
        """Answers that break the driver's parser (class F of the brief)."""
        if sql == "BADUTF":       # a 'D' value that is not UTF-8
            t = struct.pack(">h", 1) + b"c\0" + struct.pack(">ihib", 23, 4, -1, 0)
            d = b"\x80" + struct.pack(">i", 6) + b"\xff\xfe"
            return frame("T", t) + frame("D", d) + tag("SELECT") + z()
        if sql == "YBEFOREX":     # a dbos tuple with no descriptor
            return frame("Y", b"\0" * 8) + tag("SELECT") + z()
        if sql == "ERRNOTICE":    # a notice after the error, before 'Z'
            return error("boom") + notice("after the error") + z()
        if sql == "BIGNOTICES":   # 5 notices of 300 000 characters each
            return b"".join(notice(chr(ord("a") + i) * 300000) for i in range(5)) + tag("SELECT") + z()
        if sql in ("UNLOADOUT", "UNLOADOUTERR"):
            # An external-table unload to a path outside local_data_dir: the
            # driver records a containment refusal (GH #5) and keeps the wire.
            path = b"/etc/swy_156_outside.dat"
            u = (b"u\xff\xff\xff\xff" + b"\0" * 26 + struct.pack(">i", len(path)) + path
                 + b"U\xff\xff\xff\xff" + b"\xff\xff\xff\xff" + struct.pack(">ii", 1, 4) + b"DATA"
                 + struct.pack(">i", 3))
            if sql == "UNLOADOUTERR":
                return u + error("unload failed on the server") + z()
            return u + tag("INSERT 0 1") + z()
        if sql in ("SLOW", "HANGUP"):
            return select("x", "SLOW") + z()
        return None

    def stmt(self, s: str) -> (bytes, bool):
        """One statement. Returns (frames, stop) where stop means an error."""
        u = s.strip().upper()
        if self.aborted and not u.startswith("ROLLBACK"):
            if u.startswith("COMMIT"):
                self.aborted = self.in_tx = False
                return notice("transaction is aborted, COMMIT ignored; now accepting queries") + tag("COMMIT"), False
            return notice("current transaction is aborted, queries ignored until end of transaction block") \
                + tag("*ABORT STATE*"), False
        if u.startswith("BEGIN"):
            pre = notice("BEGIN: already a transaction in progress") if self.in_tx else b""
            self.in_tx = True
            return pre + tag("BEGIN"), False
        if u.startswith("COMMIT") or u.startswith("ROLLBACK"):
            self.in_tx = self.aborted = False
            return tag(u.split()[0]), False
        if u == "SELECT 1/0":
            if self.in_tx:
                self.aborted = True
            return error("Divide by 0"), True
        if u.startswith("INSERT"):
            return tag("INSERT 0 1"), False
        if u.startswith("EXPLAIN"):
            return notice("QUERY PLAN:\n\n\n\nQUERY PLANTEXT:\n\nResult (cost=0.0..0.0 rows=0 width=0 conf=0)\n\n\n") \
                + tag("EXPLAIN"), False
        if u.startswith("SHOW"):
            return notice("Output style is ISO, substyle is US") + tag("SHOW VARIABLE"), False
        if u.startswith("NOTICES"):         # test hook: many notices in one statement
            n = int(u.split()[1])
            return b"".join(notice(f"n{i}") for i in range(n)) + tag("SELECT"), False
        if u.startswith("ABORTED"):         # test hook: the server says *ABORT STATE*
            self.in_tx = self.aborted = True
            return tag("*ABORT STATE*"), False
        if u.startswith("SELECT "):
            word = u.split()[1]
            name = u.split(" AS ")[1].lower() if " AS " in u else "?column?"
            return select(name, word), False
        raise AssertionError(f"fake server: no answer for {s!r}")

    def answer(self, sql: str) -> bytes:
        if sql.strip() == "":
            return frame("I", b"\0") + z()   # EmptyQueryResponse HAS a length (1, body NUL)
        body = sql
        # strip whole-line comments
        body = "\n".join(line for line in body.split("\n") if not line.strip().startswith("--"))
        out = b""
        for s in body.split(";"):
            if not s.strip():
                continue
            fr, stop = self.stmt(s)
            out += fr
            if stop:
                break
        return out + z()

    async def serve(self, reader, writer):
        try:
            while True:
                head = await reader.readexactly(5)
                assert head == b"P\xff\xff\xff\xff", head
                sql = (await reader.readuntil(b"\0"))[:-1].decode()
                self.sent.append(sql)
                data = self.special(sql)
                if data is None:
                    data = self.answer(sql)
                if sql.split(" ")[0] in self.slow:
                    # Send the answer in two parts with a pause: a cancel or a
                    # timeout in the pause stops the driver mid-message.
                    writer.write(data[:20])
                    await writer.drain()
                    await asyncio.sleep(0.3)
                    data = data[20:]
                if sql == "HANGUP":       # the server dies mid-message
                    writer.write(data[:12])
                    await writer.drain()
                    break
                writer.write(data)
                await writer.drain()
                if sql.startswith("UNLOADOUT"):
                    await reader.readexactly(4)   # the driver's unload ack
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            writer.close()


async def with_conn(fn):
    nps = FakeNps()
    server = await asyncio.start_server(nps.serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    reader, writer = await asyncio.open_connection("127.0.0.1", port)
    conn = Connection(reader, writer, "test-host", "SWTEST", "test-user")
    conn._text_values = True   # #453: these tests check the protocol, not types
    try:
        await asyncio.wait_for(fn(conn, nps), 10)
    finally:
        await conn.close()
        server.close()
        await server.wait_closed()


async def one(conn, sql):
    return (await conn.query(sql)).rows


# ---- 1. empty, blank and comment-only SQL ------------------------------------

async def t_empty(conn, nps):
    for sql in ("", "   ", "\n\t"):
        try:
            await conn.query(sql)
            check(False, f"query({sql!r}) must raise")
        except SmartWireError as e:
            check("empty" in str(e), f"clear message for {sql!r}: {e}")
    check(nps.sent == [], f"empty SQL must not be sent: {nps.sent}")
    check(await one(conn, "SELECT 42") == [["42"]], "SELECT 42 after empty SQL")
    check(await one(conn, "SELECT 43") == [["43"]], "SELECT 43 after empty SQL")


async def t_empty_query_response(conn, nps):
    # The server answers ';' style text with 'I' (length 1, NUL) then 'Z'.
    # Send it through the low-level path, as SQL text that is only a ';'
    # cannot be told from real SQL on the client.
    nps.answer_orig = nps.answer
    nps.answer = lambda sql: (frame("I", b"\0") + z()) if sql == ";" else nps.answer_orig(sql)
    r = await conn.query(";")
    check(r.rows == [] and r.columns == [] and r.update_count == -1, f"';' gives an empty Result: {r}")
    check(await one(conn, "SELECT 42") == [["42"]], "SELECT 42 after 'I'")
    check(await one(conn, "SELECT 43") == [["43"]], "SELECT 43 after 'I'")


async def t_comment_only(conn, nps):
    r = await conn.query("-- c")
    check(r.rows == [] and r.columns == [], "comment-only SQL gives an empty Result")
    check(await one(conn, "SELECT 42") == [["42"]], "SELECT 42 after a comment")
    check(await one(conn, "SELECT 43") == [["43"]], "SELECT 43 after a comment")


# ---- 2. notices --------------------------------------------------------------

async def t_notices(conn, nps):
    r = await conn.query("EXPLAIN SELECT 1")
    check(len(r.notices) == 1 and r.notices[0].startswith("QUERY PLAN:"), f"EXPLAIN plan text: {r.notices}")
    check("Result (cost=" in r.notices[0], "EXPLAIN plan body kept")
    check(conn.notices == r.notices, "conn.notices holds the notices of the last call")
    r = await conn.query("SHOW DATESTYLE")
    check(r.notices == ["Output style is ISO, substyle is US"], f"SHOW answer: {r.notices}")
    r = await conn.query("SELECT 1")
    check(r.notices == [] and conn.notices == [], "a new call clears conn.notices")
    r = await conn.query("NOTICES 150")
    check(len(r.notices) == 100 and r.notices[0] == "n50" and r.notices[-1] == "n149",
          f"at most 100 notices, the oldest dropped: {len(r.notices)} {r.notices[:1]}")
    check(len(conn.notices) == 100, "conn.notices is capped too")


# ---- 3. transactions ---------------------------------------------------------

async def t_tx_sql_text(conn, nps):
    await conn.query("BEGIN")
    check(conn.in_transaction, "BEGIN tag opens the transaction")
    await conn.query("INSERT INTO SWY_T VALUES (10)")
    try:
        await conn.query("SELECT 1/0")
        check(False, "SELECT 1/0 must raise")
    except SmartWireError as e:
        check("Divide by 0" in str(e), str(e))
    nsent = len(nps.sent)
    try:
        await conn.query("INSERT INTO SWY_T VALUES (11)")
        check(False, "INSERT in a failed transaction must raise")
    except SmartWireError as e:
        check(e.sqlstate == "25P02", f"sqlstate 25P02: {e.sqlstate} {e}")
    check(len(nps.sent) == nsent, "the INSERT is not sent")
    try:
        await conn.query("COMMIT")
        check(False, "COMMIT of a failed transaction must raise")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"sqlstate 40000: {e.sqlstate} {e}")
    check(nps.sent[-1] == "ROLLBACK", f"COMMIT of a failed transaction sends ROLLBACK: {nps.sent[-1]}")
    check("COMMIT" not in nps.sent, "COMMIT is never sent")
    check(not conn.in_transaction and not nps.in_tx, "the transaction is ended")
    check(await one(conn, "SELECT 42") == [["42"]], "the connection works after the failed transaction")
    # ROLLBACK as SQL text is allowed in a failed transaction
    await conn.query("BEGIN WORK")
    try:
        await conn.query("SELECT 1/0")
    except SmartWireError:
        pass
    await conn.query("ROLLBACK WORK")
    check(not conn.in_transaction, "ROLLBACK WORK ends the failed transaction")
    check(await one(conn, "SELECT 44") == [["44"]], "in step after ROLLBACK WORK")


async def t_abort_state_tag(conn, nps):
    # A *ABORT STATE* tag that the driver did not expect must raise.
    try:
        await conn.query("ABORTED x")
        check(False, "*ABORT STATE* must raise")
    except SmartWireError as e:
        check(e.sqlstate == "25P02", f"25P02 on *ABORT STATE*: {e.sqlstate}")
    check(conn.in_transaction, "the driver knows that a transaction is open")
    await conn.rollback()
    check(nps.sent[-1] == "ROLLBACK" and not nps.in_tx, "rollback() sends ROLLBACK")
    # A COMMIT that the server ignored (it rolled back) must raise, even
    # when the driver did not know that the transaction had failed.
    nps.in_tx = nps.aborted = True
    try:
        await conn.query("COMMIT")
        check(False, "an ignored COMMIT must raise")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"40000 on an ignored COMMIT: {e.sqlstate}")
    check(not conn.in_transaction, "the ignored COMMIT ended the transaction")


async def t_tx_api_repeatable(conn, nps):
    for i in range(3):
        await conn.begin()
        check(conn.in_transaction and nps.in_tx, f"begin() #{i + 1} opens a real transaction")
        await conn.query(f"INSERT INTO SWY_T VALUES ({i})")
        await conn.commit()
        check(not conn.in_transaction and not nps.in_tx, f"commit() #{i + 1} ends it")
    check(nps.sent.count("BEGIN") == 3 and nps.sent.count("COMMIT") == 3, f"3 real transactions: {nps.sent}")
    try:
        await conn.begin()
        await conn.begin()
        check(False, "begin() inside a transaction must raise")
    except SmartWireError:
        pass
    await conn.rollback()
    check(not nps.in_tx, "rollback() ends it")
    # commit() of a failed transaction rolls back and raises
    await conn.begin()
    try:
        await conn.query("SELECT 1/0")
    except SmartWireError:
        pass
    try:
        await conn.commit()
        check(False, "commit() of a failed transaction must raise")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"40000: {e.sqlstate}")
    check(nps.sent[-1] == "ROLLBACK" and not nps.in_tx, "commit() of a failed transaction sends ROLLBACK")
    # commit() and rollback() with no open transaction do nothing
    n = len(nps.sent)
    await conn.commit()
    await conn.rollback()
    check(len(nps.sent) == n, "commit()/rollback() with no transaction send nothing")


async def t_tx_context_manager(conn, nps):
    async with conn.transaction():
        await conn.query("INSERT INTO SWY_T VALUES (1)")
    check(nps.sent[-1] == "COMMIT" and not conn.in_transaction, "success commits")
    try:
        async with conn.transaction():
            await conn.query("INSERT INTO SWY_T VALUES (2)")
            raise ValueError("app error")
    except ValueError:
        pass
    check(nps.sent[-1] == "ROLLBACK" and not conn.in_transaction, "an exception rolls back")
    try:
        async with conn.transaction():
            await conn.query("SELECT 1/0")
    except SmartWireError as e:
        check("Divide by 0" in str(e), "the server error propagates")
    check(nps.sent[-1] == "ROLLBACK" and not nps.in_tx, "a server error rolls back")
    try:
        async with conn.transaction():
            try:
                await conn.query("SELECT 1/0")
            except SmartWireError:
                pass   # the caller swallows the error: the block must still not commit
        check(False, "the block of a failed transaction must raise at the end")
    except SmartWireError as e:
        check(e.sqlstate == "40000", f"40000 at block end: {e.sqlstate}")
    check("COMMIT" != nps.sent[-1] and not nps.in_tx, "a failed transaction is never committed")


# ---- 4. multi-statement SQL --------------------------------------------------

async def t_multi(conn, nps):
    rs = await conn.query_all("SELECT 1 AS x; SELECT 2 AS y")
    check(len(rs) == 2, f"two results: {rs}")
    check(rs[0].columns == [("x", 23)] and rs[0].rows == [["1"]], f"result 1: {rs[0]}")
    check(rs[1].columns == [("y", 23)] and rs[1].rows == [["2"]], f"result 2: {rs[1]}")
    rs = await conn.query_all("INSERT INTO a VALUES (1); SELECT 5")
    check(rs[0].update_count == 1 and rs[0].command_tag == "INSERT 0 1" and rs[1].rows == [["5"]], f"{rs}")
    try:
        await conn.query("SELECT 1 AS x; SELECT 2 AS y")
        check(False, "query() of multi-statement SQL must raise")
    except SmartWireError as e:
        check("query_all" in str(e), f"points to query_all: {e}")
        check(len(e.results) == 2, "the results stay readable on the exception")
    check(await one(conn, "SELECT 42") == [["42"]], "in step after multi-statement SQL")
    try:
        await conn.query_all("SELECT 1; SELECT 1/0; SELECT 3")
        check(False, "an error in statement 2 must raise")
    except SmartWireError as e:
        check("Divide by 0" in str(e), str(e))
        check(len(e.results) == 1 and e.results[0].rows == [["1"]], f"earlier results readable: {e.results}")
    check(await one(conn, "SELECT 43") == [["43"]], "in step after the error")
    # one statement with trailing ';' is one result
    check(len(await conn.query_all("SELECT 7;")) == 1, "trailing ';' is one statement")
    # BEGIN inside multi-statement SQL is tracked
    try:
        await conn.query_all("BEGIN; SELECT 1/0")
    except SmartWireError:
        pass
    check(conn.in_transaction, "BEGIN before an error is tracked")
    try:
        await conn.query("SELECT 1")
        check(False, "failed transaction from multi-statement SQL")
    except SmartWireError as e:
        check(e.sqlstate == "25P02", e.sqlstate)
    await conn.query("ROLLBACK")
    check(not conn.in_transaction, "ROLLBACK ends it")


# ---- class F: never leave the connection out of step -------------------------
# After the send, the stream is in step only when the driver has read the 'Z'.
# Any other end of the call must close the connection. The next call then
# raises "connection closed", and never reads the answer of another query.

async def expect_closed(conn, what):
    check(conn._closed, f"{what}: the connection is closed")
    check(not conn.in_transaction and not conn.transaction_failed, f"{what}: transaction flags cleared")
    try:
        r = await conn.query("SELECT 42")
        check(False, f"{what}: the next query must not return data: {r}")
    except SmartWireError as e:
        check("closed" in str(e), f"{what}: next query says closed: {e}")


async def expect_in_step(conn, what):
    # #188: a cancel or a timeout drains the answer to 'Z' (this fake server
    # has no BackendKeyData, so no cancel request) and keeps the connection.
    check(await one(conn, "SELECT 42") == [["42"]], f"{what}: the next query gets its own answer")
    check(not conn._closed, f"{what}: the connection stays open")


async def t_cancel_mid_row(conn, nps):
    nps.slow.add("SLOW")
    try:
        await asyncio.wait_for(conn.query("SLOW"), 0.1)
        check(False, "the timeout must fire")
    except asyncio.TimeoutError:
        pass
    await expect_in_step(conn, "cancel mid-row")


async def t_cancel_in_tx(conn, nps):
    nps.slow.add("SLOW")
    await conn.begin()
    try:
        await asyncio.wait_for(conn.query("SLOW"), 0.1)
    except asyncio.TimeoutError:
        pass
    await expect_in_step(conn, "cancel in a transaction")
    check(conn.in_transaction and nps.in_tx, "the statement completed in the drain; the transaction stays open")
    await conn.rollback()


async def t_cancel_begin(conn, nps):
    nps.slow.add("BEGIN")

    async def body():
        async with conn.transaction():
            await conn.query("INSERT INTO SWY_T VALUES (1)")
    try:
        await asyncio.wait_for(body(), 0.1)
    except asyncio.TimeoutError:
        pass
    await expect_in_step(conn, "cancel during begin")
    check("INSERT INTO SWY_T VALUES (1)" not in nps.sent, "the block did not run")
    check(nps.sent[-2] == "ROLLBACK" and not nps.in_tx and not conn.in_transaction,
          f"the BEGIN that completed in the drain is rolled back: {nps.sent}")


async def t_cancel_commit(conn, nps):
    nps.slow.add("COMMIT")
    await conn.begin()
    await conn.query("INSERT INTO SWY_T VALUES (1)")
    try:
        await asyncio.wait_for(conn.commit(), 0.1)
    except asyncio.TimeoutError:
        pass
    await expect_in_step(conn, "cancel during commit")
    check(not conn.in_transaction and not nps.in_tx, "the COMMIT completed in the drain")


async def t_bad_utf8(conn, nps):
    # #997: a 'D' value that is not UTF-8 is a data error, not a protocol
    # error. The driver reads the answer to 'Z', raises 22021 and keeps the
    # connection (before: a raw UnicodeDecodeError closed it).
    try:
        await conn.query("BADUTF")
        check(False, "a row that is not UTF-8 must raise")
    except SmartWireError as e:
        check(e.sqlstate == "22021", f"sqlstate 22021: {e.sqlstate} {e}")
    await expect_in_step(conn, "bad UTF-8")


async def t_y_before_x(conn, nps):
    try:
        await conn.query("YBEFOREX")
        check(False, "'Y' before 'X' must raise")
    except SmartWireError:
        pass
    await expect_closed(conn, "'Y' before 'X'")


async def t_hangup(conn, nps):
    try:
        await conn.query("HANGUP")
        check(False, "a server that dies mid-message must raise")
    except SmartWireError as e:
        check("closed" in str(e), str(e))
    await expect_closed(conn, "hang-up")


async def t_concurrent(conn, nps):
    nps.slow.add("SLOW")
    a = asyncio.create_task(conn.query("SLOW"))
    await asyncio.sleep(0.05)
    try:
        await conn.query("SELECT 9")
        check(False, "a second call while one runs must raise")
    except SmartWireError as e:
        check("busy" in str(e), f"says busy: {e}")
    check(nps.sent == ["SLOW"], f"the second call sent nothing: {nps.sent}")
    check((await a).rows == [["SLOW"]], "the first call gets its own answer")
    check(await one(conn, "SELECT 11") == [["11"]], "the next call gets its own answer")


async def t_notices_reset_on_refusal(conn, nps):
    await conn.query("SHOW DATESTYLE")
    check(conn.notices != [], "notices of SHOW")
    try:
        await conn.query("  ")
    except SmartWireError:
        pass
    check(conn.notices == [], f"a refused call resets conn.notices: {conn.notices}")


async def t_notices_after_error(conn, nps):
    try:
        await conn.query("ERRNOTICE")
        check(False, "ERRNOTICE raises")
    except SmartWireError as e:
        check("boom" in str(e), str(e))
    check(conn.notices == ["after the error"], f"a notice after the error is kept: {conn.notices}")
    check(await one(conn, "SELECT 42") == [["42"]], "in step after ERRNOTICE")


async def t_notice_byte_cap(conn, nps):
    r = await conn.query("BIGNOTICES")
    total = sum(len(n) for n in r.notices)
    check(total <= 1 << 20, f"at most 1 MiB of notice text per statement: {total}")
    check(r.notices[-1] == "e" * 300000 and [n[0] for n in r.notices] == ["c", "d", "e"], f"the oldest dropped: {[n[0] for n in r.notices]}")
    check(sum(len(n) for n in conn.notices) <= 1 << 20, "conn.notices is capped too")


# ---- re-review of PR #167 -------------------------------------------------------

async def t_refusal_then_error(conn, nps):
    conn._local_data_dir = os.path.dirname(os.path.abspath(__file__))
    try:
        await conn.query("UNLOADOUTERR")
        check(False, "UNLOADOUTERR must raise")
    except SmartWireError as e:
        check("unload failed on the server" in str(e), f"the server error: {e}")
        check("local_data_dir" in str(e), f"the refusal is part of this error: {e}")
    check(await one(conn, "SELECT 42") == [["42"]], "the next statement does not get the old refusal")


async def t_refusal_in_tx(conn, nps):
    conn._local_data_dir = os.path.dirname(os.path.abspath(__file__))
    await conn.begin()
    try:
        await conn.query("UNLOADOUT")
        check(False, "a containment refusal must raise")
    except SmartWireError as e:
        check("local_data_dir" in str(e), str(e))
    check(conn.in_transaction and not conn.transaction_failed,
          "a refusal at 'Z' does not fail the transaction: the server statement succeeded")
    await conn.commit()
    check(nps.sent[-1] == "COMMIT" and not nps.in_tx, "the transaction commits")


async def t_close_clears_state(conn, nps):
    await conn.begin()
    await conn.close()
    check(conn._closed, "close() marks the connection closed")
    check(not conn.in_transaction and not conn.transaction_failed, "close() clears the transaction flags")
    try:
        await conn.query("SELECT 1")
        check(False, "a query after close() must raise")
    except SmartWireError as e:
        check("closed" in str(e), str(e))


async def t_closed_resets_notices(conn, nps):
    await conn.query("SHOW DATESTYLE")
    check(conn.notices != [], "notices of SHOW")
    await conn.close()
    try:
        await conn.query("SELECT 1")
    except SmartWireError:
        pass
    check(conn.notices == [], f"the 'connection closed' refusal resets conn.notices: {conn.notices}")


async def main():
    tests = [t_refusal_then_error, t_refusal_in_tx, t_close_clears_state, t_closed_resets_notices,
             t_empty, t_empty_query_response, t_comment_only, t_notices, t_tx_sql_text,
             t_abort_state_tag, t_tx_api_repeatable, t_tx_context_manager, t_multi,
             t_cancel_mid_row, t_cancel_in_tx, t_cancel_begin, t_cancel_commit, t_bad_utf8,
             t_y_before_x, t_hangup, t_concurrent, t_notices_reset_on_refusal,
             t_notices_after_error, t_notice_byte_cap]
    only = sys.argv[1:]
    failed = 0
    for t in tests:
        if only and t.__name__ not in only:
            continue
        try:
            await with_conn(t)
            print(f"ok {t.__name__}")
        except Exception as e:   # report every test, then fail
            failed += 1
            print(f"FAIL {t.__name__}: {type(e).__name__}: {e}")
    if failed:
        raise SystemExit(f"[FAIL] query_protocol_156_test: {failed} test(s) failed")
    print(f"[OK] query_protocol_156_test: {checks} checks passed")


if __name__ == "__main__":
    asyncio.run(main())

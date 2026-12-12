// Issue #1071 (session-settings.md 9.10.1): no cancel after the complete
// answer, the bounds of a held cancel, and the late 'E' of a cancel that
// crossed a complete answer inside a transaction.

import { strict as assert } from "node:assert";
import { afterEach, describe, it } from "node:test";
import { connect, SmartWireError, type Connection } from "../src/index";
import { timing } from "../src/connection";
import { C, D, E, FakeNps, T, Z, msg, target, until, type FakeSession } from "./fakenps";

const quiet = { warn: (): void => undefined };
const saved = { ...timing };
afterEach(() => Object.assign(timing, saved));

const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));
const INT4 = 23;
const CANCELLED = "ERROR:  Query was cancelled.";

interface Ctx { f: FakeNps; c: Connection }

async function open(onQuery: (sql: string, s: FakeSession, f: FakeNps) => void | Promise<void>, connOpts: Record<string, unknown> = {}): Promise<Ctx> {
  const f: FakeNps = new FakeNps({ onQuery: (sql, s) => onQuery(sql, s, f) });
  await f.start();
  const c = await connect({ ...target(f), logger: quiet, ...connOpts });
  return { f, c };
}

async function done(ctx: Ctx): Promise<void> {
  await ctx.c.close();
  await ctx.f.stop();
}

/** A transaction-aware answer for BEGIN, COMMIT and ROLLBACK; undefined for other SQL. */
function txAnswer(sql: string): Buffer | undefined {
  if (/^(BEGIN|COMMIT|ROLLBACK)$/.test(sql)) return Buffer.concat([C(sql), Z()]);
  return undefined;
}

describe("a held cancel (9.10.1)", () => {
  it("an answer that arrives inside the probe makes the cancel void: nothing is sent", async () => {
    timing.probeMs = 300;
    const ctx = await open((sql, s) => {
      if (sql === "LATE") setTimeout(() => s.write(Buffer.concat([C("INSERT 0 1"), Z()])), 80);
      else s.write(Buffer.concat([C("SELECT 0"), Z()]));
    });
    try {
      // The timeout fires at 20 ms; the complete answer comes at 80 ms,
      // before the probe ends. A cancel now would reach an idle session.
      const r = await ctx.c.query("LATE", undefined, { timeout: 20 });
      assert.equal(r.rowCount, 1);
      await sleep(400);
      assert.equal(ctx.f.cancels.length, 0, "no cancel request for a complete answer");
      assert.equal(ctx.c.cancelsSent, 0);
      await ctx.c.query("SELECT 1");
    } finally {
      await done(ctx);
    }
  });

  it("an abort while the complete answer waits in the buffer of a paused stream sends no cancel", async () => {
    const ctx = await open((sql, s) => {
      if (sql !== "ROWS") return s.write(Buffer.concat([C("SELECT 0"), Z()]));
      const rows = Array.from({ length: 50 }, (_, i) => D([String(i)]));
      s.write(Buffer.concat([T([{ name: "N", oid: INT4 }]), ...rows, C("SELECT 50"), Z()]));
    });
    try {
      const ac = new AbortController();
      const s = ctx.c.stream("ROWS", undefined, { fetchSize: 1, signal: ac.signal });
      assert.equal((await s.next()).done, false);
      await sleep(50); // the whole answer is in the driver buffer; the reader waits for the caller
      ac.abort();
      await assert.rejects(s.next(), (e: SmartWireError) => e.sqlstate === "57014");
      await sleep(50);
      assert.equal(ctx.f.cancels.length, 0, "the answer was complete: no cancel request");
      await ctx.c.query("SELECT 1");
    } finally {
      await done(ctx);
    }
  });

  /** A server that sends rows for ever, every 2 ms, until a cancel arrives. */
  async function endless(rowBytes: number): Promise<Ctx> {
    let timer: NodeJS.Timeout | undefined;
    const ctx = await open((sql, s, f) => {
      if (sql !== "ENDLESS") return s.write(Buffer.concat([C("SELECT 0"), Z()]));
      s.sock.setNoDelay(true);
      s.write(T([{ name: "V", oid: 1043 }]));
      timer = setInterval(() => s.write(D(["x".repeat(rowBytes)])), 2);
      f.onCancel = () => {
        clearInterval(timer);
        s.write(Buffer.concat([E(CANCELLED), Z()]));
      };
    });
    return ctx;
  }

  it("a server that keeps sending gets the cancel after holdReadMs of reading", async () => {
    timing.probeMs = 20;
    timing.holdReadMs = 150;
    const ctx = await endless(10);
    try {
      const t0 = Date.now();
      await assert.rejects(ctx.c.query("ENDLESS", undefined, { timeout: 30 }), (e: SmartWireError) => e.sqlstate === "57014");
      const took = Date.now() - t0;
      assert.ok(took >= 150 && took < 5000, `the cancel must go out at the read bound (took ${took} ms)`);
      assert.equal(ctx.f.cancels.length, 1);
      await ctx.c.query("SELECT 1");
    } finally {
      await done(ctx);
    }
  });

  it("a server that keeps sending gets the cancel after holdBytes", async () => {
    timing.probeMs = 20;
    timing.holdReadMs = 60_000;
    timing.holdBytes = 20_000;
    const ctx = await endless(1000);
    try {
      const t0 = Date.now();
      await assert.rejects(ctx.c.query("ENDLESS", undefined, { timeout: 30 }), (e: SmartWireError) => e.sqlstate === "57014");
      assert.ok(Date.now() - t0 < 5000);
      assert.equal(ctx.f.cancels.length, 1);
    } finally {
      await done(ctx);
    }
  });

  /** A server that sends one byte of an endless notice every 3 ms: the reader never gets a whole message. */
  function trickle(s: FakeSession, f: FakeNps): void {
    // No Nagle delay: each byte must leave at once, or the probe finds a gap.
    s.sock.setNoDelay(true);
    const head = msg("N", Buffer.alloc(0));
    head.writeInt32BE(1 << 20, 5);
    s.write(head);
    const timer = setInterval(() => { if (!s.closed) s.write(Buffer.from("x")); }, 3);
    s.sock.once("close", () => clearInterval(timer));
    f.onCancel = () => clearInterval(timer);
  }

  it("the wall-clock bound sends the held cancel when the reader makes no progress", async () => {
    timing.probeMs = 30;
    timing.holdCapMs = 200;
    timing.drain = 1;
    const ctx = await open((sql, s, f) => {
      if (sql === "TRICKLE") trickle(s, f);
      else s.write(Buffer.concat([C("SELECT 0"), Z()]));
    });
    try {
      const t0 = Date.now();
      const q = ctx.c.query("TRICKLE", undefined, { timeout: 30 });
      q.catch(() => undefined);
      await until(() => ctx.f.cancels.length >= 1, 4000);
      const took = Date.now() - t0;
      assert.ok(took >= 200, `the cancel was held for the wall-clock bound (took ${took} ms)`);
      await assert.rejects(q, (e: SmartWireError) => e.sqlstate === "57014");
    } finally {
      await done(ctx);
    }
  });

  it("a drain that closes the socket sends the held cancel first", async () => {
    timing.probeMs = 30;
    const order: string[] = [];
    const ctx = await open((sql, s, f) => {
      if (sql !== "ROWS") return s.write(Buffer.concat([C("SELECT 0"), Z()]));
      s.write(Buffer.concat([T([{ name: "N", oid: INT4 }]), D(["1"])]));
      trickle(s, f);
      const stop = f.onCancel as () => void;
      f.onCancel = () => { order.push("cancel"); stop(); };
      s.sock.once("close", () => order.push("close"));
    }, { drainTimeout: 150 });
    try {
      const ac = new AbortController();
      const s = ctx.c.stream("ROWS", undefined, { signal: ac.signal });
      assert.equal((await s.next()).done, false);
      ac.abort(); // held: bytes keep coming, so no probe misses
      await assert.rejects(s.close(), (e: SmartWireError) => e.sqlstate === "08006");
      await until(() => order.includes("close"));
      assert.deepEqual(order, ["cancel", "close"], "the held cancel goes out before the socket closes");
      assert.equal(ctx.c.isClosed, true);
    } finally {
      await done(ctx);
    }
  });
});

describe("the late 'E' of a cancel that crossed a complete answer (9.10.1)", () => {
  /**
   * "WORK": the server answers only when the cancel arrives, with the
   * COMPLETE answer, and after lateAfter ms with the late 'E' and 'Z'
   * (what NPS 11.2 does when the cancel reaches an idle transaction).
   * hold: keep the late 'E' until the next query arrives.
   */
  async function lateServer(o: { lateAfter?: number; holdForNext?: boolean; nextAnswer?: (sql: string) => Buffer | undefined }): Promise<Ctx> {
    let pendingLate = false;
    return open((sql, s, f) => {
      if (sql === "WORK") {
        f.onCancel = () => {
          f.onCancel = undefined;
          s.write(Buffer.concat([C("INSERT 0 1"), Z()]));
          if (o.holdForNext) pendingLate = true;
          else setTimeout(() => s.write(Buffer.concat([E(CANCELLED), Z()])), o.lateAfter ?? 20);
        };
        return;
      }
      const parts: Buffer[] = [];
      if (pendingLate) {
        pendingLate = false;
        parts.push(E(CANCELLED), Z());
      }
      const own = o.nextAnswer?.(sql);
      if (own !== undefined) parts.push(own);
      else if (own === undefined && o.nextAnswer !== undefined && sql === "NOTHING") { /* the cancel hit this statement */ }
      else parts.push(txAnswer(sql) ?? Buffer.concat([T([{ name: "V", oid: 1043 }]), D([sql]), C("SELECT 1"), Z()]));
      s.write(Buffer.concat(parts));
    });
  }

  it("in a transaction: the driver reads the late 'E', fails the transaction, raises the timeout, keeps the connection", async () => {
    const ctx = await lateServer({});
    try {
      await ctx.c.begin();
      await assert.rejects(ctx.c.query("WORK", undefined, { timeout: 40 }), (e: SmartWireError) => {
        assert.equal(e.sqlstate, "57014");
        assert.match(e.message, /query timeout/);
        assert.match(e.message, /after the end/);
        return true;
      });
      assert.equal(ctx.c.isClosed, false);
      assert.equal(ctx.c.transactionFailed, true);
      const sent = ctx.f.sessions[0].queries.length;
      await assert.rejects(ctx.c.query("SELECT A"), (e: SmartWireError) => e.sqlstate === "25P02");
      assert.equal(ctx.f.sessions[0].queries.length, sent, "nothing goes out in the failed transaction");
      // COMMIT after the late abort is rolled back, never committed.
      await assert.rejects(ctx.c.commit(), (e: SmartWireError) => e.sqlstate === "40000");
      assert.equal(ctx.f.sessions[0].queries.at(-1), "ROLLBACK");
      assert.deepEqual((await ctx.c.query("SELECT B", undefined, { rowMode: "array" })).rows, [["SELECT B"]]);
    } finally {
      await done(ctx);
    }
  });

  it("cancel(): the late 'E' raises 57014", async () => {
    const ctx = await lateServer({});
    try {
      await ctx.c.begin();
      const q = ctx.c.query("WORK");
      q.catch(() => undefined);
      await until(() => ctx.f.sessions[0].queries.includes("WORK"));
      await ctx.c.cancel();
      await assert.rejects(q, (e: SmartWireError) => e.sqlstate === "57014" && /cancelled \(user\)/.test(e.message));
      assert.equal(ctx.c.transactionFailed, true);
      await ctx.c.rollback();
    } finally {
      await done(ctx);
    }
  });

  it("outside a transaction the driver does not wait: the statement ends well", async () => {
    const ctx = await open((sql, s, f) => {
      if (sql !== "WORK") return s.write(Buffer.concat([C("SELECT 0"), Z()]));
      f.onCancel = () => s.write(Buffer.concat([C("INSERT 0 1"), Z()]));
    });
    try {
      timing.lateErrorMs = 2000;
      const t0 = Date.now();
      assert.equal((await ctx.c.query("WORK", undefined, { timeout: 40 })).rowCount, 1);
      assert.ok(Date.now() - t0 < 1500);
    } finally {
      await done(ctx);
    }
  });

  it("the next statement reads a late 'E' that came after the wait, before it sends anything", async () => {
    timing.lateErrorMs = 10;
    const ctx = await lateServer({ lateAfter: 80 });
    try {
      await ctx.c.begin();
      assert.equal((await ctx.c.query("WORK", undefined, { timeout: 40 })).rowCount, 1);
      await sleep(150);
      const sent = ctx.f.sessions[0].queries.length;
      await assert.rejects(ctx.c.query("SELECT A"), (e: SmartWireError) => e.sqlstate === "25P02");
      assert.equal(ctx.f.sessions[0].queries.length, sent);
      assert.equal(ctx.c.isClosed, false);
      await ctx.c.rollback();
      assert.deepEqual((await ctx.c.query("SELECT B", undefined, { rowMode: "array" })).rows, [["SELECT B"]]);
    } finally {
      await done(ctx);
    }
  });

  it("COMMIT that crosses the late 'E' is reported as rolled back (40000), and later statements read their own answers", async () => {
    timing.lateErrorMs = 10;
    const ctx = await lateServer({
      holdForNext: true,
      // The transaction is aborted on the server: COMMIT is answered with ROLLBACK.
      nextAnswer: (sql) => (sql === "COMMIT" ? Buffer.concat([C("ROLLBACK"), Z()]) : undefined),
    });
    try {
      await ctx.c.begin();
      assert.equal((await ctx.c.query("WORK", undefined, { timeout: 40 })).rowCount, 1);
      await assert.rejects(ctx.c.commit(), (e: SmartWireError) => e.sqlstate === "40000");
      assert.equal(ctx.c.isClosed, false);
      assert.equal(ctx.c.inTransaction, false);
      assert.deepEqual((await ctx.c.query("SELECT B", undefined, { rowMode: "array" })).rows, [["SELECT B"]]);
      assert.deepEqual((await ctx.c.query("SELECT C", undefined, { rowMode: "array" })).rows, [["SELECT C"]]);
    } finally {
      await done(ctx);
    }
  });

  it("a statement that crosses the late 'E' gets its own answer, never the answer before it", async () => {
    timing.lateErrorMs = 10;
    const ctx = await lateServer({
      holdForNext: true,
      nextAnswer: (sql) => (sql === "SELECT A" ? Buffer.concat([C("*ABORT STATE*"), Z()]) : undefined),
    });
    try {
      await ctx.c.begin();
      await ctx.c.query("WORK", undefined, { timeout: 40 });
      timing.lateErrorMs = 300;
      await assert.rejects(ctx.c.query("SELECT A"), (e: SmartWireError) => e.sqlstate === "25P02");
      await ctx.c.rollback();
      assert.deepEqual((await ctx.c.query("SELECT B", undefined, { rowMode: "array" })).rows, [["SELECT B"]]);
    } finally {
      await done(ctx);
    }
  });

  it("a late cancel that hits the next statement itself fails that statement and keeps the connection", async () => {
    timing.lateErrorMs = 10;
    const ctx = await lateServer({ holdForNext: true, nextAnswer: () => undefined });
    try {
      await ctx.c.begin();
      await ctx.c.query("WORK", undefined, { timeout: 40 });
      timing.lateErrorMs = 100;
      await assert.rejects(ctx.c.query("NOTHING"), /Query was cancelled/);
      assert.equal(ctx.c.isClosed, false);
      assert.equal(ctx.c.transactionFailed, true);
      await ctx.c.rollback();
    } finally {
      await done(ctx);
    }
  });
});

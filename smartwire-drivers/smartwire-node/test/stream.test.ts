// Streamed results: backpressure, early break, timeout and errors.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { connect, SmartWireError, type Connection } from "../src/index";
import { C, D, E, FakeNps, T, Z, target, until, type FakeSession } from "./fakenps";

const quiet = { warn: (): void => undefined };
const col = [{ name: "N", oid: 23 }];
const rows = (from: number, n: number): Buffer => Buffer.concat(Array.from({ length: n }, (_, i) => D([String(from + i)])));

interface Ctx {
  f: FakeNps; c: Connection; waiting: FakeSession[]; closedAtZ: boolean[];
  flood?: { sent: number; done: boolean; cancelled: boolean };
}

/** "BIG n": n rows at once. "OPEN n": n rows, then wait for a cancel (or "finish()"). */
async function server(connOpts: Record<string, unknown> = {}): Promise<Ctx & { finish: () => void }> {
  const ctx = { waiting: [] as FakeSession[], closedAtZ: [] as boolean[] } as unknown as Ctx & { finish: () => void };
  const f = new FakeNps({
    onQuery: (sql, s) => {
      const [kw, n] = sql.split(" ");
      if (kw === "BIG") return s.write(Buffer.concat([T(col), rows(0, Number(n)), C(`SELECT ${n}`), Z()]));
      if (kw === "OPEN") {
        s.write(Buffer.concat([T(col), rows(0, Number(n))]));
        ctx.waiting.push(s);
        return;
      }
      if (kw === "FLOOD") {
        // Like the NPS backend: rows go out only as fast as the client
        // reads (the server waits for 'drain'), the end comes only after
        // every row left, and a cancel is honoured only once the send
        // buffer has drained.
        const total = Number(n);
        const chunk = rows(0, 1000);
        const fl = { sent: 0, done: false, cancelled: false };
        ctx.flood = fl;
        s.write(T(col));
        const pump = (): void => {
          while (fl.sent < total && !fl.cancelled) {
            const ok = s.sock.write(chunk);
            fl.sent += 1000;
            if (!ok) {
              s.sock.once("drain", pump);
              return;
            }
          }
          fl.done = true;
          s.sock.write(fl.cancelled ? Buffer.concat([E("ERROR:  Query was cancelled."), Z()]) : Buffer.concat([C(`SELECT ${total}`), Z()]));
        };
        pump();
        return;
      }
      if (kw === "TWO") return s.write(Buffer.concat([T(col), rows(0, 2), C("SELECT 2"), T(col), rows(5, 1), C("SELECT 1"), Z()]));
      if (kw === "FAILS") return s.write(Buffer.concat([T(col), rows(0, 3), E("ERROR:  division by zero"), Z()]));
      s.write(Buffer.concat([C(kw === "BEGIN" ? "BEGIN" : kw === "ROLLBACK" ? "ROLLBACK" : "SELECT 0"), Z()]));
    },
  });
  f.onCancel = () => {
    if (ctx.flood !== undefined && !ctx.flood.done) {
      ctx.flood.cancelled = true;
      return;
    }
    const s = ctx.waiting.shift();
    if (s === undefined) return;
    setTimeout(() => {
      ctx.closedAtZ.push(s.closed);
      s.write(Buffer.concat([E("ERROR:  Query was cancelled."), Z()]));
    }, 20);
  };
  ctx.finish = () => {
    const s = ctx.waiting.shift();
    if (s === undefined) return;
    ctx.closedAtZ.push(s.closed);
    s.write(Buffer.concat([rows(100, 3), C("SELECT 3"), Z()]));
  };
  await f.start();
  ctx.f = f;
  ctx.c = await connect({ ...target(f), logger: quiet, ...connOpts });
  return ctx;
}

async function done(ctx: Ctx): Promise<void> {
  await ctx.c.close();
  await ctx.f.stop();
}

describe("stream()", () => {
  it("gives every row in order, then the result", async () => {
    const ctx = await server();
    try {
      const s = ctx.c.stream("BIG 2500", undefined, { fetchSize: 100 });
      let n = 0;
      for await (const row of s) assert.deepEqual(row, { N: n++ });
      assert.equal(n, 2500);
      assert.equal(s.result?.command, "SELECT 2500");
      assert.deepEqual(s.columns.map((c) => c.name), ["N"]);
      await ctx.c.query("SELECT 1");
    } finally {
      await done(ctx);
    }
  });

  it("backpressure: a caller that does not read holds at most two batches", async () => {
    const ctx = await server();
    try {
      const s = ctx.c.stream("BIG 50000", undefined, { fetchSize: 100, rowMode: "array" });
      const first = await s.next();
      assert.deepEqual(first.value, [0]);
      await new Promise((r) => setTimeout(r, 300));
      const core = (s as unknown as { core: { queue: unknown[]; head: number } }).core;
      const held = core.queue.length - core.head;
      assert.ok(held <= 200, `the driver holds ${held} rows; the limit is 2 x fetchSize`);
      let n = 1;
      for await (const _ of s) n++;
      assert.equal(n, 50000);
    } finally {
      await done(ctx);
    }
  });

  // Issue #969 incident: on NPS 7.2 a cancel request that reaches a backend
  // while it sends the rows of a SELECT trips an internal assertion of the
  // server (memRegion.cpp line 800), and the whole system restarts. Owner
  // rule (#816): an early end of a stream reads the rest and drops it; it
  // never sends a cancel request, also outside a transaction.
  it("a break outside a transaction sends no cancel request, drains to the 'Z', and the connection stays usable", async () => {
    const ctx = await server();
    try {
      let n = 0;
      const loop = (async () => {
        for await (const _ of ctx.c.stream("OPEN 5")) {
          if (++n === 2) break;
        }
      })();
      await until(() => ctx.waiting.length === 1);
      setTimeout(() => ctx.finish(), 100);
      await loop;
      await new Promise((r) => setTimeout(r, 100));
      assert.equal(ctx.f.cancels.length, 0, "a cancel of a streamed SELECT restarts NPS 7.2");
      assert.deepEqual(ctx.closedAtZ, [false], "the socket must stay open until the 'Z'");
      assert.equal(ctx.c.isClosed, false);
      assert.equal(ctx.c.cancelsSent, 0);
      assert.equal((await ctx.c.query("SELECT 1")).command, "SELECT 0");
    } finally {
      await done(ctx);
    }
  });

  // The drain must read the socket from the break to the 'Z' with no pause.
  // This server sends only as fast as the client reads: a drain that stops
  // reading stalls it, and then drainTimeout closes the socket mid-query.
  it("the drain after a break reads to the 'Z' with no pause, also for an answer larger than every buffer", async () => {
    const ctx = await server({ drainTimeout: 2000 });
    try {
      let n = 0;
      for await (const _ of ctx.c.stream("FLOOD 1000000", undefined, { fetchSize: 1000 })) {
        if (++n === 10) {
          // Let the server fill the client buffer, both kernel buffers and its own.
          await new Promise((r) => setTimeout(r, 300));
          break;
        }
      }
      const fl = ctx.flood as { sent: number; done: boolean; cancelled: boolean };
      assert.equal(fl.done, true, `the server could not send its answer (${fl.sent} rows sent)`);
      assert.equal(ctx.c.isClosed, false, "the drain must never close the socket while the server sends");
      assert.equal(ctx.f.sessions[0].closed, false);
      assert.equal((await ctx.c.query("SELECT 1")).command, "SELECT 0");
    } finally {
      await done(ctx);
    }
  });

  // The NPS 7.2 live case: a small answer is already complete in the
  // socket when the caller breaks. The driver reads it to the 'Z', keeps
  // the socket open, and needs no cancel request for a statement that ended.
  it("a break after the whole answer arrived: no close, no needless cancel, the connection stays usable", async () => {
    const warnings: string[] = [];
    const ctx = await server({ logger: { warn: (m: string) => warnings.push(m) } });
    try {
      let n = 0;
      for await (const _ of ctx.c.stream("BIG 8192", undefined, { fetchSize: 1000 })) {
        if (++n === 2500) break;
      }
      assert.equal(ctx.c.isClosed, false);
      assert.equal(ctx.f.sessions[0].closed, false, "the server must see no close");
      await new Promise((r) => setTimeout(r, 100));
      assert.equal(ctx.f.cancels.length, 0, "no cancel request for a statement that has ended");
      assert.deepEqual(warnings, []);
      assert.equal((await ctx.c.query("SELECT 1")).command, "SELECT 0");
    } finally {
      await done(ctx);
    }
  });

  it("a break inside a transaction sends no cancel, drains, and keeps the transaction", async () => {
    const ctx = await server();
    try {
      await ctx.c.begin();
      const loop = (async () => {
        for await (const _ of ctx.c.stream("OPEN 5")) break;
      })();
      await until(() => ctx.waiting.length === 1);
      setTimeout(() => ctx.finish(), 100);
      await loop;
      assert.equal(ctx.f.cancels.length, 0, "a cancel would abort the transaction");
      assert.deepEqual(ctx.closedAtZ, [false]);
      assert.equal(ctx.c.inTransaction, true);
      assert.equal(ctx.c.transactionFailed, false);
    } finally {
      await done(ctx);
    }
  });

  it("a break inside a transaction on a silent server closes after drainTimeout and says so", async () => {
    const ctx = await server({ drainTimeout: 200 });
    try {
      await ctx.c.begin();
      await assert.rejects((async () => {
        for await (const _ of ctx.c.stream("OPEN 5")) break;
      })(), (e: SmartWireError) => e.sqlstate === "08006" && /drainTimeout/.test(e.message));
      assert.equal(ctx.c.isClosed, true);
    } finally {
      await done(ctx);
    }
  });

  it("the timeout counts only the wait for the server, then cancels and fails (57014)", async () => {
    const ctx = await server();
    try {
      const got: unknown[] = [];
      await assert.rejects((async () => {
        for await (const r of ctx.c.stream("OPEN 3", undefined, { timeout: 150 })) {
          got.push(r);
          await new Promise((res) => setTimeout(res, 100)); // the caller's own time does not count
        }
      })(), (e: SmartWireError) => e.sqlstate === "57014");
      assert.equal(got.length, 3, "rows that arrived before the timeout are given");
      assert.equal(ctx.f.cancels.length, 1);
      assert.equal(ctx.c.isClosed, false);
      await ctx.c.query("SELECT 1");
    } finally {
      await done(ctx);
    }
  });

  it("a server error after some rows is raised, never a short success", async () => {
    const ctx = await server();
    try {
      const got: unknown[] = [];
      await assert.rejects((async () => {
        for await (const r of ctx.c.stream("FAILS")) got.push(r);
      })(), /division by zero/);
      assert.equal(got.length, 3);
      await ctx.c.query("SELECT 1");
    } finally {
      await done(ctx);
    }
  });

  it("two statements: the rows of the first, then an error", async () => {
    const ctx = await server();
    try {
      const got: unknown[] = [];
      await assert.rejects((async () => {
        for await (const r of ctx.c.stream("TWO")) got.push(r);
      })(), /stream\(\) reads one statement/);
      assert.equal(got.length, 2);
    } finally {
      await done(ctx);
    }
  });

  it("close() of the connection while a stream is open: the stream fails, the socket stays open to the 'Z'", async () => {
    const ctx = await server();
    try {
      const s = ctx.c.stream("OPEN 2");
      await s.next();
      await ctx.c.close();
      assert.deepEqual(ctx.closedAtZ, [false]);
      await assert.rejects(s.next(), (e: SmartWireError) => e.sqlstate === "08006" || e.sqlstate === "57014");
    } finally {
      await ctx.f.stop();
    }
  });

  it("a second call while a stream is open is refused", async () => {
    const ctx = await server();
    try {
      const s = ctx.c.stream("OPEN 2");
      await s.next();
      await assert.rejects(ctx.c.query("SELECT 1"), /a stream is open/);
      // return() drains with no cancel: the server ends the answer itself.
      setTimeout(() => ctx.finish(), 50);
      await s.return();
      assert.equal(ctx.f.cancels.length, 0);
      await ctx.c.query("SELECT 1");
    } finally {
      await done(ctx);
    }
  });
});

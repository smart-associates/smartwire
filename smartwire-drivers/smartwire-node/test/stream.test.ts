// Streamed results: backpressure, early break, timeout and errors.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { connect, SmartWireError, type Connection } from "../src/index";
import { C, D, E, FakeNps, T, Z, target, until, type FakeSession } from "./fakenps";

const quiet = { warn: (): void => undefined };
const col = [{ name: "N", oid: 23 }];
const rows = (from: number, n: number): Buffer => Buffer.concat(Array.from({ length: n }, (_, i) => D([String(from + i)])));

interface Ctx { f: FakeNps; c: Connection; waiting: FakeSession[]; closedAtZ: boolean[] }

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
      if (kw === "TWO") return s.write(Buffer.concat([T(col), rows(0, 2), C("SELECT 2"), T(col), rows(5, 1), C("SELECT 1"), Z()]));
      if (kw === "FAILS") return s.write(Buffer.concat([T(col), rows(0, 3), E("ERROR:  division by zero"), Z()]));
      s.write(Buffer.concat([C(kw === "BEGIN" ? "BEGIN" : kw === "ROLLBACK" ? "ROLLBACK" : "SELECT 0"), Z()]));
    },
  });
  f.onCancel = () => {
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

  it("a break outside a transaction sends the cancel request and drains; the connection stays usable", async () => {
    const ctx = await server();
    try {
      let n = 0;
      for await (const _ of ctx.c.stream("OPEN 5")) {
        if (++n === 2) break;
      }
      assert.equal(ctx.f.cancels.length, 1);
      assert.deepEqual(ctx.closedAtZ, [false], "the socket must stay open until the 'Z'");
      assert.equal(ctx.c.isClosed, false);
      await ctx.c.query("SELECT 1");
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
      await s.return();
      await ctx.c.query("SELECT 1");
    } finally {
      await done(ctx);
    }
  });
});

// Cancel, timeout and close: the driver sends the cancel request and reads
// the answer to its end. It never closes the socket in the middle of an
// answer while the server still answers (NPS 7.2 restarts in that case).

import { strict as assert } from "node:assert";
import { afterEach, describe, it } from "node:test";
import { connect, SmartWireError, type Connection } from "../src/index";
import { timing } from "../src/connection";
import { C, E, FakeNps, Z, target, until, type FakeSession } from "./fakenps";

const quiet = { warn: (): void => undefined };

interface Slow { f: FakeNps; c: Connection; closedAtZ: boolean[] }

/**
 * "SLOW" gets no answer until a cancel request arrives; then the server
 * sends "Query was cancelled." and 'Z'. Other statements answer at once.
 */
async function slowServer(opts: { answerCancel?: boolean; backendKey?: boolean } = {}, connOpts: Record<string, unknown> = {}): Promise<Slow> {
  const closedAtZ: boolean[] = [];
  let waiting: FakeSession | undefined;
  const f = new FakeNps({
    backendKey: opts.backendKey,
    onQuery: (sql, s) => {
      if (sql.startsWith("SLOW")) {
        waiting = s;
        return;
      }
      s.write(Buffer.concat([C("SELECT 0"), Z()]));
    },
  });
  f.onCancel = () => {
    const s = waiting;
    if (s === undefined || opts.answerCancel === false) return;
    waiting = undefined;
    setTimeout(() => {
      closedAtZ.push(s.closed);
      s.write(Buffer.concat([E("ERROR:  Query was cancelled."), Z()]));
    }, 20);
  };
  await f.start();
  const c = await connect({ ...target(f), logger: quiet, ...connOpts });
  return { f, c, closedAtZ };
}

const saved = { ...timing };
afterEach(() => Object.assign(timing, saved));

describe("query timeout", () => {
  it("sends the cancel request with this session's key, drains, and keeps the connection", async () => {
    const { f, c, closedAtZ } = await slowServer();
    try {
      const t0 = Date.now();
      await assert.rejects(c.query("SLOW", undefined, { timeout: 100 }), (e: SmartWireError) => {
        assert.equal(e.sqlstate, "57014");
        assert.match(e.message, /query timeout/);
        return true;
      });
      assert.ok(Date.now() - t0 >= 100);
      assert.deepEqual(f.cancels, [[f.pid, f.key]]);
      assert.deepEqual(closedAtZ, [false], "the socket must be open when the server ends its answer");
      assert.equal(c.isClosed, false);
      assert.equal(c.cancelsSent, 1);
      await c.query("SELECT 1"); // still usable
    } finally {
      await c.close();
      await f.stop();
    }
  });

  it("the session setting query_timeout (seconds) gives the default", async () => {
    process.env.SMARTWIRE_SESSION_QUERY_TIMEOUT = "1";
    try {
      const { f, c } = await slowServer();
      try {
        await assert.rejects(c.query("SLOW"), (e: SmartWireError) => e.sqlstate === "57014");
        assert.equal(f.cancels.length, 1);
      } finally {
        await c.close();
        await f.stop();
      }
    } finally {
      delete process.env.SMARTWIRE_SESSION_QUERY_TIMEOUT;
    }
  });

  it("a timeout with no cancel key fails before the send, never unenforced", async () => {
    const { f, c } = await slowServer({ backendKey: false });
    try {
      const n = f.sessions[0].queries.length;
      await assert.rejects(c.query("SLOW", undefined, { timeout: 50 }), /no cancel key/);
      assert.equal(f.sessions[0].queries.length, n);
    } finally {
      await c.close();
      await f.stop();
    }
  });

  it("a server that ignores the cancel gets a second cancel at half the deadline, and a close only at the end", async () => {
    timing.drain = 1;
    const { f, c } = await slowServer({ answerCancel: false });
    try {
      const t0 = Date.now();
      await assert.rejects(c.query("SLOW", undefined, { timeout: 50 }), (e: SmartWireError) => {
        assert.equal(e.sqlstate, "57014");
        assert.match(e.message, /the connection is closed/);
        return true;
      });
      const took = Date.now() - t0;
      assert.ok(took >= 1000, `the close must wait for the full drain deadline (took ${took} ms)`);
      assert.equal(f.cancels.length, 2);
      assert.equal(c.isClosed, true);
    } finally {
      await c.close();
      await f.stop();
    }
  });
});

describe("the cancel and the end of the answer", () => {
  // S1: the timer can fire in the same event-loop turn in which the 'Z' is
  // already in the socket. The cancel socket then connects after the
  // statement ended; a cancel request at that point has nothing to stop.
  it("a timeout that fires when the 'Z' is already in the socket sends no cancel request", async () => {
    const f = await new FakeNps({
      onQuery: (sql, s) => {
        s.write(Buffer.concat([C("SELECT 0"), Z()]));
        if (sql === "RACE") {
          const end = Date.now() + 150; // the client timer (50 ms) expires while the answer waits
          while (Date.now() < end) { /* hold the event loop */ }
        }
      },
    }).start();
    const c = await connect({ ...target(f), logger: quiet });
    try {
      await c.query("RACE", undefined, { timeout: 50 });
      await new Promise((r) => setTimeout(r, 200)); // time for a late cancel to arrive
      assert.equal(f.cancels.length, 0, "no cancel request after the statement ended");
      assert.equal(c.cancelsSent, 0);
      await c.query("SELECT 1");
    } finally {
      await c.close();
      await f.stop();
    }
  });

  // S2: the call ends only after each cancel socket has read its EOF, so a
  // late cancel can never reach the next statement of the session.
  it("the call ends only after the cancel socket has closed", async () => {
    const { f, c } = await slowServer({}, {});
    f.opts.cancelHoldMs = 400;
    try {
      const ac = new AbortController();
      const p = c.query("SLOW", undefined, { signal: ac.signal });
      await new Promise((r) => setTimeout(r, 30));
      ac.abort();
      await assert.rejects(p, (e: SmartWireError) => e.sqlstate === "57014");
      assert.equal(f.cancelsEnded, 1, "the call ended while the cancel socket was still open");
    } finally {
      await c.close();
      await f.stop();
    }
  });
});

describe("cancel() and AbortSignal", () => {
  it("cancel() stops the running statement; the connection stays usable", async () => {
    const { f, c, closedAtZ } = await slowServer();
    try {
      const q = c.query("SLOW");
      await until(() => f.sessions[0].queries.includes("SLOW"));
      await c.cancel();
      await assert.rejects(q, (e: SmartWireError) => e.sqlstate === "57014" && /cancelled \(user\)/.test(e.message));
      assert.deepEqual(closedAtZ, [false]);
      await c.query("SELECT 1");
    } finally {
      await c.close();
      await f.stop();
    }
  });

  it("cancel() with nothing running does nothing", async () => {
    const { f, c } = await slowServer();
    try {
      await c.cancel();
      assert.equal(f.cancels.length, 0);
    } finally {
      await c.close();
      await f.stop();
    }
  });

  it("an AbortSignal cancels and drains", async () => {
    const { f, c, closedAtZ } = await slowServer();
    try {
      const ac = new AbortController();
      const q = c.query("SLOW", undefined, { signal: ac.signal });
      await until(() => f.sessions[0].queries.includes("SLOW"));
      ac.abort(new Error("user went away"));
      await assert.rejects(q, (e: SmartWireError) => e.sqlstate === "57014");
      assert.deepEqual(closedAtZ, [false]);
      assert.equal(c.isClosed, false);
    } finally {
      await c.close();
      await f.stop();
    }
  });
});

describe("close()", () => {
  it("while a statement runs: cancel, drain, then close", async () => {
    const { f, c, closedAtZ } = await slowServer();
    try {
      const q = c.query("SLOW");
      q.catch(() => undefined);
      await until(() => f.sessions[0].queries.includes("SLOW"));
      await c.close();
      assert.equal(f.cancels.length, 1);
      assert.deepEqual(closedAtZ, [false], "close() must not close the socket before the 'Z'");
      await assert.rejects(q, (e: SmartWireError) => e.sqlstate === "57014");
      assert.equal(c.isClosed, true);
    } finally {
      await f.stop();
    }
  });
});

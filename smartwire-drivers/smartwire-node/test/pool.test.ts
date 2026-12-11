// The connection pool.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { Pool } from "../src/index";
import { C, FakeNps, T, D, Z, target } from "./fakenps";

const quiet = { warn: (): void => undefined };

function server(): Promise<FakeNps> {
  return new FakeNps({
    onQuery: (sql, s) => {
      if (sql.startsWith("WAIT")) {
        setTimeout(() => s.write(Buffer.concat([C("SELECT 0"), Z()])), 100);
        return;
      }
      const kw = sql.split(" ")[0].toUpperCase();
      if (kw === "BEGIN" || kw === "ROLLBACK") return s.write(Buffer.concat([C(kw), Z()]));
      s.write(Buffer.concat([T([{ name: "X", oid: 23 }]), D(["1"]), C("SELECT 1"), Z()]));
    },
  }).start();
}

describe("Pool", () => {
  it("opens at most max connections; a waiter gets the released one", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 2 });
    try {
      const results = await Promise.all(Array.from({ length: 6 }, () => pool.query("WAIT")));
      assert.equal(results.length, 6);
      assert.equal(f.sessions.length, 2, "the pool must not open more than max connections");
      assert.equal(pool.idleCount, 2);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  it("reuses an idle connection", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet });
    try {
      assert.deepEqual((await pool.query("SELECT 1")).rows, [{ X: 1 }]);
      await pool.query("SELECT 1");
      assert.equal(f.sessions.length, 1);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  it("rolls back an open transaction at release: the next user never inherits it", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1 });
    try {
      const c = await pool.acquire();
      await c.begin();
      await pool.release(c);
      assert.equal(f.sessions[0].queries.at(-1), "ROLLBACK");
      const c2 = await pool.acquire();
      assert.equal(c2, c);
      assert.equal(c2.inTransaction, false);
      await pool.release(c2);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  it("drops a closed connection and opens a new one", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1 });
    try {
      const c = await pool.acquire();
      await c.close();
      await pool.release(c);
      const c2 = await pool.acquire();
      assert.notEqual(c2, c);
      assert.equal(f.sessions.length, 2);
      await pool.release(c2);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  // S4: the server or the network can end an idle connection. The pool
  // must never hand out such a dead connection.
  it("an idle connection that the server closed is not handed out", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1 });
    try {
      const c = await pool.acquire();
      await pool.release(c);
      f.sessions[0].sock.destroy(); // the server ends the idle session
      await new Promise((r) => setTimeout(r, 50));
      assert.equal(c.isClosed, true, "an idle connection whose socket ended reads as closed");
      const c2 = await pool.acquire();
      assert.notEqual(c2, c);
      assert.equal((await c2.query("SELECT 1")).rows.length, 1);
      await pool.release(c2);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  // S5: a failed connect for a waiter frees its slot. The next waiter must
  // get its own try at once, not wait for acquireTimeout.
  it("a failed connect for a waiter wakes the next waiter", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1, acquireTimeout: 2000 });
    try {
      const c = await pool.acquire();
      const p2 = pool.acquire();
      const p3 = pool.acquire();
      f.opts.password = "changed"; // every new login now fails
      await c.close();
      const t0 = Date.now();
      await pool.release(c); // a closed connection: the pool opens one for the first waiter
      await assert.rejects(p2, /password authentication failed/);
      await assert.rejects(p3, /password authentication failed/);
      assert.ok(Date.now() - t0 < 1000, "the second waiter waited for acquireTimeout");
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  it("a failed direct connect wakes a waiter", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 2, acquireTimeout: 2000 });
    try {
      const c = await pool.acquire();
      f.opts.password = "changed";
      const p2 = pool.acquire(); // opens the second slot; its login fails
      const p3 = pool.acquire(); // waits: the second slot is in the connect phase
      await assert.rejects(p2, /password authentication failed/);
      const t0 = Date.now();
      await assert.rejects(p3, /password authentication failed/);
      assert.ok(Date.now() - t0 < 1000, "the waiter waited for acquireTimeout");
      await pool.release(c);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  // N4: a second release() of the same connection must fail and change nothing.
  it("refuses a second release() of the same connection", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1 });
    try {
      const c = await pool.acquire();
      await c.begin();
      const r1 = pool.release(c); // rolls back first: the release is still running
      await assert.rejects(pool.release(c), /not in use from this pool|already being released/);
      await r1;
      assert.equal(c.isClosed, false, "the second release() must not close the connection");
      assert.equal(pool.idleCount, 1);
      await assert.rejects(pool.release(c), /not in use from this pool/);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  it("acquire() fails after acquireTimeout when every connection is in use", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1, acquireTimeout: 100 });
    try {
      const c = await pool.acquire();
      await assert.rejects(pool.acquire(), /no pool connection was free within 100 ms/);
      await pool.release(c);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  it("end() closes the idle connections and refuses new work", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet });
    await pool.query("SELECT 1");
    await pool.end();
    await assert.rejects(pool.acquire(), /pool has ended/);
    await new Promise((r) => setTimeout(r, 50));
    assert.equal(f.sessions[0].closed, true);
    await f.stop();
  });
});

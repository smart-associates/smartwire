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

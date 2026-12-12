// The connection pool.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { Pool, type SmartWireError } from "../src/index";
import { changesSession } from "../src/sql";
import { C, FakeNps, T, D, Z, target } from "./fakenps";

const quiet = { warn: (): void => undefined };

function server(): Promise<FakeNps> {
  return new FakeNps({
    onQuery: (sql, s) => {
      if (sql.startsWith("SELECT WAIT")) {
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
      const results = await Promise.all(Array.from({ length: 6 }, () => pool.query("SELECT WAIT")));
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
      assert.equal(f.sessions.length, 1, "the same session, after its ROLLBACK");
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

  // A reference that the caller kept after release() must never run a
  // statement: the session can serve another user by then.
  it("a lease refuses every call after release(); its state stays readable", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1 });
    try {
      const c = await pool.acquire();
      const early = c.stream("SELECT 1"); // made in the lease, not started
      await c.query("SELECT 1");
      await pool.release(c);
      const sent = f.sessions[0].queries.length;
      const released = (e: SmartWireError): boolean => /released to its pool/.test(e.message);
      await assert.rejects(c.query("SELECT 1"), released);
      await assert.rejects(c.execute("SELECT 1"), released);
      await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?)", [[1], [2]]), released);
      await assert.rejects(c.begin(), released);
      await assert.rejects(c.close(), released);
      assert.throws(() => c.stream("SELECT 1"), released);
      assert.throws(() => c.markSessionDirty(), released);
      await assert.rejects(early.next(), released);
      assert.equal(c.isClosed, false);
      assert.equal(c.inTransaction, false);
      await assert.rejects(pool.release(c), /not in use from this pool/);
      const c2 = await pool.acquire();
      assert.notEqual(c2, c, "one lease for each checkout");
      await assert.rejects(c.query("SELECT 1"), released, "the old lease stays dead when the session is in use again");
      assert.equal(f.sessions[0].queries.length, sent, "nothing of the old lease reached the server");
      await c2.query("SELECT 1");
      await pool.release(c2);
      assert.equal(f.sessions.length, 1);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  for (const sql of ["SET CATALOG X", "CALL P()", "EXEC P()", "CREATE TEMP TABLE T (A INT)", "SELECT 1 INTO TEMP T",
    "ALTER SESSION SET X = 1", "FROBNICATE 1", "SELECT 1; SET X = 1"]) {
    it(`a session that ran "${sql}" is closed at release, never reused`, async () => {
      const f = await server();
      const pool = new Pool({ ...target(f), logger: quiet, max: 1 });
      try {
        await pool.query("SELECT 1");
        assert.equal(pool.idleCount, 1);
        await pool.use(async (c) => {
          assert.equal(c.sessionDirty, false, "the session statements of the driver are the clean state");
          await c.queryAll(sql);
          assert.equal(c.sessionDirty, true);
        });
        assert.equal(pool.idleCount, 0, "the changed session left the pool");
        await pool.query("SELECT 1");
        assert.equal(f.sessions.length, 2, "the next user gets a new session");
        assert.equal(f.sessions[0].closed, true);
      } finally {
        await pool.end();
        await f.stop();
      }
    });
  }

  it("a clean session is reused; markSessionDirty() retires it", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1 });
    try {
      await pool.query("SELECT 1");
      await pool.query("INSERT INTO T VALUES (1)");
      await pool.query("CREATE TABLE T (A INT)");
      assert.equal(f.sessions.length, 1);
      await pool.use(async (c) => {
        await c.query("SELECT P()");
        c.markSessionDirty();
      });
      await pool.query("SELECT 1");
      assert.equal(f.sessions.length, 2);
    } finally {
      await pool.end();
      await f.stop();
    }
  });
});

describe("changesSession: an allowlist that fails closed", () => {
  it("clean statements", () => {
    for (const sql of ["SELECT 1", " select * from t -- SET x\n", "WITH A AS (SELECT 1) SELECT * FROM A", "INSERT INTO T VALUES ('SET X; CALL P()')",
      "UPDATE T SET A = 1", "DELETE FROM T", "BEGIN; INSERT INTO T VALUES (1); COMMIT", "CREATE TABLE T (A INT)", "ALTER TABLE T ADD COLUMN B INT",
      "DROP TABLE T", "TRUNCATE TABLE T", "EXPLAIN SELECT 1", "/* x */ SELECT 'INTO TEMP'", "SELECT \"INTO\", \"TEMP\" FROM T", "GENERATE STATISTICS ON T", ";;"]) {
      assert.equal(changesSession(sql), false, sql);
    }
  });

  it("changes, and anything that the driver does not know", () => {
    for (const sql of ["SET X = 1", "set search_path to a", "RESET X", "CALL P()", "EXEC P()", "EXECUTE P()", "EXECUTE PROCEDURE P()",
      "CREATE TEMP TABLE T (A INT)", "CREATE TEMPORARY TABLE T (A INT)", "CREATE GLOBAL TEMPORARY TABLE T (A INT)", "CREATE LOCAL TEMP TABLE T (A INT)",
      "CREATE", "ALTER SESSION SET X = 1", "ALTER", "SELECT 1 INTO TEMP T", "SELECT * INTO TEMPORARY TABLE T FROM U",
      "WITH A AS (SELECT 1) SELECT * INTO TEMP T FROM A", "SELECT 1; /* c */ SET X = 1", "LOCK TABLE T", "NEWKEYWORD 1", "SELECT 'unterminated",
      "COPY T FROM STDIN", "DECLARE C CURSOR FOR SELECT 1"]) {
      assert.equal(changesSession(sql), true, sql);
    }
  });
});

// Transactions: the driver follows the command tags, so a failed
// transaction never reads as committed.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { connect, CommitOutcomeUnknownError, SmartWireError, type Connection } from "../src/index";
import { C, E, FakeNps, N, Z, target, type FakeSession } from "./fakenps";

const quiet = { warn: (): void => undefined };

/** A fake that answers by the first word, as NPS does in a transaction. */
function txServer(overrides: Record<string, (s: FakeSession) => void> = {}): (sql: string, s: FakeSession) => void {
  let failed = false;
  return (sql, s) => {
    const kw = sql.trim().split(/\s+/)[0].toUpperCase();
    const o = overrides[kw];
    if (o) return o(s);
    if (kw === "BEGIN") { failed = false; return s.write(Buffer.concat([C("BEGIN"), Z()])); }
    if (kw === "ROLLBACK") { failed = false; return s.write(Buffer.concat([C("ROLLBACK"), Z()])); }
    if (kw === "COMMIT") return s.write(Buffer.concat([C(failed ? "ROLLBACK" : "COMMIT"), Z()]));
    if (kw === "BAD") { failed = true; return s.write(Buffer.concat([E("ERROR:  bad statement"), Z()])); }
    if (failed) return s.write(Buffer.concat([C("*ABORT STATE*"), Z()]));
    s.write(Buffer.concat([C("INSERT 0 1"), Z()]));
  };
}

async function withTx(fn: (c: Connection, f: FakeNps) => Promise<void>, overrides = {}): Promise<void> {
  const f = await new FakeNps({ onQuery: txServer(overrides) }).start();
  const c = await connect({ ...target(f), logger: quiet });
  try {
    await fn(c, f);
  } finally {
    await c.close();
    await f.stop();
  }
}

const sent = (f: FakeNps): string[] => f.sessions[0].queries.slice(2);

describe("transactions", () => {
  it("begin, statements and commit", async () => {
    await withTx(async (c, f) => {
      await c.begin();
      assert.equal(c.inTransaction, true);
      await c.execute("INSERT INTO t VALUES (1)");
      await c.commit();
      assert.equal(c.inTransaction, false);
      assert.deepEqual(sent(f), ["BEGIN", "INSERT INTO t VALUES (1)", "COMMIT"]);
    });
  });

  it("begin() twice throws 25001", async () => {
    await withTx(async (c) => {
      await c.begin();
      await assert.rejects(c.begin(), (e: SmartWireError) => e.sqlstate === "25001");
    });
  });

  it("after a failed statement the driver sends nothing until ROLLBACK (25P02)", async () => {
    await withTx(async (c, f) => {
      await c.begin();
      await assert.rejects(c.execute("BAD"), /bad statement/);
      assert.equal(c.transactionFailed, true);
      const n = f.sessions[0].queries.length;
      await assert.rejects(c.execute("INSERT INTO t VALUES (2)"), (e: SmartWireError) => e.sqlstate === "25P02");
      assert.equal(f.sessions[0].queries.length, n, "the refused statement must not reach the server");
    });
  });

  it("commit() of a failed transaction sends ROLLBACK and throws 40000", async () => {
    await withTx(async (c, f) => {
      await c.begin();
      await assert.rejects(c.execute("BAD"));
      await assert.rejects(c.commit(), (e: SmartWireError) => e.sqlstate === "40000" && /rolled back, not committed/.test(e.message));
      assert.equal(sent(f).at(-1), "ROLLBACK");
      assert.equal(c.inTransaction, false);
    });
  });

  it("COMMIT as SQL text in a failed transaction is also refused (40000), never success", async () => {
    await withTx(async (c, f) => {
      await c.query("BEGIN");
      await assert.rejects(c.query("BAD"));
      await assert.rejects(c.query("COMMIT"), (e: SmartWireError) => e.sqlstate === "40000");
      assert.equal(sent(f).at(-1), "ROLLBACK");
    });
  });

  it("a statement that the server ignores (*ABORT STATE*) throws 25P02", async () => {
    await withTx(async (c) => {
      await c.begin();
      await assert.rejects(c.execute("INSERT INTO t VALUES (1)"), (e: SmartWireError) => e.sqlstate === "25P02");
      assert.equal(c.transactionFailed, true);
    }, { INSERT: (s: FakeSession) => s.write(Buffer.concat([C("*ABORT STATE*"), Z()])) });
  });

  it("COMMIT answered with ROLLBACK throws 40000", async () => {
    await withTx(async (c) => {
      await c.begin();
      await assert.rejects(c.commit(), (e: SmartWireError) => e.sqlstate === "40000");
      assert.equal(c.inTransaction, false);
    }, { COMMIT: (s: FakeSession) => s.write(Buffer.concat([C("ROLLBACK"), Z()])) });
  });

  it("the notice 'COMMIT ignored' throws 40000", async () => {
    await withTx(async (c) => {
      await c.begin();
      await assert.rejects(c.commit(), (e: SmartWireError) => e.sqlstate === "40000" && /ignored COMMIT/.test(e.message));
    }, { COMMIT: (s: FakeSession) => s.write(Buffer.concat([N("COMMIT ignored.  Transaction is aborted"), C("COMMIT"), Z()])) });
  });

  it("a link lost during COMMIT, before its tag, gives CommitOutcomeUnknownError (08007)", async () => {
    await withTx(async (c) => {
      await c.begin();
      await assert.rejects(c.commit(), (e: Error) => e instanceof CommitOutcomeUnknownError && (e as SmartWireError).sqlstate === "08007");
      assert.equal(c.isClosed, true);
    }, { COMMIT: (s: FakeSession) => s.sock.destroy() });
  });

  // S1: a refusal before the send (here: stray bytes after 'Z') means the
  // server never got COMMIT. The outcome is known: nothing was committed.
  it("a COMMIT that the driver refuses before the send is no 08007", async () => {
    await withTx(async (c, f) => {
      await c.begin();
      await new Promise((r) => setTimeout(r, 50));
      await assert.rejects(c.commit(), (e: SmartWireError) =>
        !(e instanceof CommitOutcomeUnknownError) && e.sqlstate === "08006" && /bytes after ReadyForQuery/.test(e.message));
      assert.equal(sent(f).includes("COMMIT"), false, "the driver must not send COMMIT");
      assert.equal(c.isClosed, true);
    }, { BEGIN: (s: FakeSession) => s.write(Buffer.concat([C("BEGIN"), Z(), Z()])) });
  });

  it("transaction(fn) commits, and rolls back when fn throws", async () => {
    await withTx(async (c, f) => {
      const v = await c.transaction(async (t) => {
        await t.execute("INSERT INTO t VALUES (1)");
        return 42;
      });
      assert.equal(v, 42);
      await assert.rejects(c.transaction(async () => {
        throw new Error("app failure");
      }), /app failure/);
      assert.deepEqual(sent(f), ["BEGIN", "INSERT INTO t VALUES (1)", "COMMIT", "BEGIN", "ROLLBACK"]);
    });
  });

  it("transaction(fn) that swallowed a failed statement does not commit", async () => {
    await withTx(async (c) => {
      await assert.rejects(c.transaction(async (t) => {
        await t.execute("BAD").catch(() => undefined);
      }), (e: SmartWireError) => e.sqlstate === "40000");
    });
  });
});

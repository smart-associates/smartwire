// TRANSACTION GUARD RULE: inside transaction() the driver refuses COMMIT or
// ROLLBACK text only in the statements of the caller. The driver's own
// ROLLBACK (after a cancel or a timeout in the block) must reach the server,
// and the connection must stay usable after it.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { connect, SmartWireError, type Connection } from "../src/index";
import { C, E, FakeNps, Z, target, type FakeSession } from "./fakenps";

const quiet = { warn: (): void => undefined };

/**
 * "SLOW" gets no answer until a cancel request arrives. Then the server
 * sends the cancel error and 'Z', and the transaction is failed, as on NPS.
 * Other statements answer by their first word.
 */
async function slowTx(): Promise<{ f: FakeNps; c: Connection }> {
  let waiting: FakeSession | undefined;
  let failed = false;
  const f = new FakeNps({
    onQuery: (sql, s) => {
      const kw = sql.trim().split(/\s+/)[0].toUpperCase();
      if (kw === "SLOW") { waiting = s; return; }
      if (kw === "BEGIN") { failed = false; return s.write(Buffer.concat([C("BEGIN"), Z()])); }
      if (kw === "ROLLBACK") { failed = false; return s.write(Buffer.concat([C("ROLLBACK"), Z()])); }
      if (kw === "COMMIT") return s.write(Buffer.concat([C(failed ? "ROLLBACK" : "COMMIT"), Z()]));
      if (failed) return s.write(Buffer.concat([C("*ABORT STATE*"), Z()]));
      s.write(Buffer.concat([C("SELECT 1"), Z()]));
    },
  });
  f.onCancel = () => {
    const s = waiting;
    if (s === undefined) return;
    waiting = undefined;
    failed = true;
    setTimeout(() => s.write(Buffer.concat([E("ERROR:  Query was cancelled."), Z()])), 20);
  };
  await f.start();
  const c = await connect({ ...target(f), logger: quiet });
  return { f, c };
}

/** The statements after BEGIN, in the order the server got them. */
function afterBegin(f: FakeNps): string[] {
  const q = f.sessions[0].queries;
  return q.slice(q.lastIndexOf("BEGIN"));
}

async function cancelInBlock(stop: (c: Connection) => Promise<void>): Promise<void> {
  const { f, c } = await slowTx();
  try {
    await assert.rejects(c.transaction(async (t) => {
      await t.query("SELECT 1");
      await stop(t);
    }), (e: SmartWireError) => e.sqlstate === "57014");
    // The driver's own ROLLBACK passed the guard and reached the server.
    assert.deepEqual(afterBegin(f), ["BEGIN", "SELECT 1", "SLOW", "ROLLBACK"]);
    assert.equal(c.inTransaction, false);
    assert.equal(c.isClosed, false);
    // The connection stays usable: a new block runs and commits.
    await c.transaction(async (t) => { await t.query("SELECT 1"); });
    assert.deepEqual(afterBegin(f), ["BEGIN", "SELECT 1", "COMMIT"]);
  } finally {
    await c.close();
    await f.stop();
  }
}

describe("transaction guard: the driver's own ROLLBACK is never refused", () => {
  it("a timeout inside the block sends ROLLBACK; the connection stays usable", async () => {
    await cancelInBlock(async (t) => { await t.query("SLOW", undefined, { timeout: 50 }); });
  });

  it("an AbortSignal inside the block sends ROLLBACK; the connection stays usable", async () => {
    await cancelInBlock(async (t) => {
      const ac = new AbortController();
      setTimeout(() => ac.abort(), 30);
      await t.query("SLOW", undefined, { signal: ac.signal });
    });
  });

  it("ROLLBACK text of the caller inside the block is still refused, and nothing is sent", async () => {
    const { f, c } = await slowTx();
    try {
      await assert.rejects(c.transaction(async (t) => {
        await t.query("SELECT 1; ROLLBACK");
      }), (e: SmartWireError) => e.sqlstate === "25001");
      // The refused text never reached the server; the block end rolled back.
      assert.deepEqual(afterBegin(f), ["BEGIN", "ROLLBACK"]);
      assert.equal(c.inTransaction, false);
    } finally {
      await c.close();
      await f.stop();
    }
  });
});

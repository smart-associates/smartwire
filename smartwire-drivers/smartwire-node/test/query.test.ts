// The simple-query protocol: statements, notices, counts, refusals and the
// stream-in-step rules.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { connect, SmartWireError, type Connection } from "../src/index";
import { C, D, E, FakeNps, N, T, Z, msg, target, type FakeSession } from "./fakenps";

const quiet = { warn: (): void => undefined };

async function withServer(onQuery: (sql: string, s: FakeSession) => void | Promise<void>,
  fn: (c: Connection, f: FakeNps) => Promise<void>, opts: Record<string, unknown> = {}): Promise<void> {
  const f = await new FakeNps({ onQuery }).start();
  const c = await connect({ ...target(f), logger: quiet, ...opts });
  try {
    await fn(c, f);
  } finally {
    await c.close();
    await f.stop();
  }
}

const intCol = (name: string): { name: string; oid: number } => ({ name, oid: 23 });

describe("statements and results", () => {
  it("queryAll gives one result per statement, with notices and counts", async () => {
    await withServer((_sql, s) => s.write(Buffer.concat([
      T([intCol("A")]), D(["1"]), C("SELECT 1"),
      N("a plan line"), C("INSERT 0 3"),
      C("UPDATE 2"), C("DELETE 1"), N("trailing"), Z(),
    ])), async (c) => {
      const rs = await c.queryAll("SELECT 1; INSERT ...; UPDATE ...; DELETE ...");
      assert.equal(rs.length, 4);
      assert.deepEqual(rs[0].rows, [{ A: 1 }]);
      assert.equal(rs[1].rowCount, 3);
      assert.deepEqual(rs[1].notices, ["a plan line"]);
      assert.equal(rs[2].rowCount, 2);
      assert.equal(rs[3].rowCount, 1);
      assert.deepEqual(rs[3].notices, ["trailing"], "a notice after the last 'C' goes to the last result");
      assert.deepEqual(c.notices, ["a plan line", "trailing"]);
    });
  });

  it("query() with two statements throws and keeps both results", async () => {
    await withServer((_sql, s) => s.write(Buffer.concat([C("INSERT 0 1"), C("INSERT 0 1"), Z()])), async (c) => {
      await assert.rejects(c.query("INSERT ...; INSERT ..."), (e: SmartWireError) => {
        assert.match(e.message, /2 statements .* use queryAll/);
        assert.equal(e.results.length, 2);
        return true;
      });
    });
  });

  it("execute() totals the INSERT, UPDATE and DELETE counts", async () => {
    await withServer((_sql, s) => s.write(Buffer.concat([C("INSERT 0 5"), C("CREATE TABLE"), C("DELETE 2"), Z()])), async (c) => {
      assert.equal(await c.execute("..."), 7);
    });
  });

  it("a server error reads the answer to 'Z', keeps the results before it, and the connection stays usable", async () => {
    let n = 0;
    await withServer((_sql, s) => s.write(n++ === 0
      ? Buffer.concat([C("INSERT 0 1"), E("ERROR:  relation does not exist"), N("after"), Z()])
      : Buffer.concat([T([intCol("X")]), D(["2"]), C("SELECT 1"), Z()])), async (c) => {
      await assert.rejects(c.queryAll("INSERT ...; SELECT * FROM missing"), (e: SmartWireError) => {
        assert.equal(e.message, "ERROR:  relation does not exist");
        assert.equal(e.results.length, 1);
        assert.equal(e.sqlstate, undefined, "NPS sends no SQLSTATE; the driver invents none");
        return true;
      });
      assert.deepEqual((await c.query("SELECT 2")).rows, [{ X: 2 }]);
    });
  });

  it("an empty query answer ('I' with a body) stays in step", async () => {
    let n = 0;
    await withServer((_sql, s) => s.write(n++ === 0 ? Buffer.concat([msg("I", Buffer.from([0])), Z()])
      : Buffer.concat([T([intCol("X")]), D(["3"]), C("SELECT 1"), Z()])), async (c) => {
      assert.deepEqual(await c.queryAll("-- only a comment"), []);
      assert.deepEqual((await c.query("SELECT 3")).rows, [{ X: 3 }]);
    });
  });

  it("sends parameters as literals in the query text", async () => {
    await withServer((_sql, s) => s.write(Buffer.concat([C("SELECT 0"), Z()])), async (c, f) => {
      await c.query("SELECT * FROM t WHERE a = ? AND b = ? AND c = ?", ["it's €", 5, null]);
      assert.equal(f.sessions[0].queries.at(-1), "SELECT * FROM t WHERE a = 'it''s €' AND b =  5 AND c = NULL");
    });
  });
});

describe("refusals before the send", () => {
  const cases: [string, string, RegExp][] = [
    ["empty SQL", "   ", /empty SQL/],
    ["a NUL in the SQL", "SELECT 1\0; DROP TABLE t", /NUL character/],
    ["SET DATESTYLE", "SELECT 1; set datestyle to 'US'", /SET DATESTYLE is refused/],
    ["an external table", "INSERT INTO t SELECT * FROM EXTERNAL '/tmp/x' USING (REMOTESOURCE 'odbc')", /external tables are not supported/],
  ];
  for (const [name, sql, re] of cases) {
    it(`refuses ${name} and sends nothing`, async () => {
      await withServer(() => undefined, async (c, f) => {
        const before = f.sessions[0].queries.length;
        await assert.rejects(c.query(sql), re);
        assert.equal(f.sessions[0].queries.length, before);
      });
    });
  }

  it("does not refuse the words in a literal or a comment", async () => {
    await withServer((_sql, s) => s.write(Buffer.concat([C("SELECT 0"), Z()])), async (c) => {
      await c.query("SELECT 'set datestyle to x', 'EXTERNAL' -- external\nFROM t");
    });
  });

  it("refuses a second call while one runs (one answer in flight)", async () => {
    let release: () => void = () => undefined;
    await withServer((_sql, s) => new Promise<void>((r) => {
      release = () => { s.write(Buffer.concat([C("SELECT 0"), Z()])); r(); };
    }), async (c) => {
      const first = c.query("SELECT pg_sleep(1)");
      await new Promise((r) => setTimeout(r, 50));
      await assert.rejects(c.query("SELECT 2"), /connection busy/);
      release();
      await first;
    });
  });
});

describe("the stream stays in step", () => {
  it("bytes after 'Z' close the connection: no later call reads them as its answer", async () => {
    let n = 0;
    const warnings: string[] = [];
    await withServer((_sql, s) => s.write(n++ === 0 ? Buffer.concat([C("SELECT 0"), Z(), Z()]) : Buffer.concat([C("SELECT 0"), Z()])), async (c, f) => {
      await c.query("SELECT 1");
      await new Promise((r) => setTimeout(r, 50));
      await assert.rejects(c.query("SELECT 2"), /bytes after ReadyForQuery/);
      assert.equal(c.isClosed, true);
      assert.equal(f.sessions[0].queries.includes("SELECT 2"), false, "the driver must not send the statement");
      // N1: no statement ran, so the log must not say that one still runs.
      assert.deepEqual(warnings.filter((w) => /while a query still runs/.test(w)), []);
    }, { logger: { warn: (m: string) => warnings.push(m) } });
  });

  it("an unknown message type closes the connection", async () => {
    await withServer((_sql, s) => s.write(Buffer.concat([msg("u", Buffer.alloc(0)), Z()])), async (c) => {
      await assert.rejects(c.query("SELECT 1"), /unexpected message type 0x75/);
      assert.equal(c.isClosed, true);
    });
  });

  it("a server that closes in the middle of an answer gives an error, never an empty result", async () => {
    await withServer((_sql, s) => {
      s.write(Buffer.concat([T([intCol("A")]), D(["1"])]));
      s.sock.end();
    }, async (c) => {
      await assert.rejects(c.query("SELECT 1"), (e: SmartWireError) => e.sqlstate === "08006");
      assert.equal(c.isClosed, true);
      await assert.rejects(c.query("SELECT 1"), /connection closed/);
    });
  });
});

describe("row modes", () => {
  it("two columns with one name throw in object mode (no value lost in silence) and work in array mode", async () => {
    await withServer((_sql, s) => s.write(Buffer.concat([T([intCol("A"), intCol("A")]), D(["1", "2"]), C("SELECT 1"), Z()])), async (c) => {
      await assert.rejects(c.query("SELECT 1 AS a, 2 AS a"), /two result columns have the name 'A'/);
      assert.deepEqual((await c.query("SELECT 1 AS a, 2 AS a", undefined, { rowMode: "array" })).rows, [[1, 2]]);
    });
  });
});

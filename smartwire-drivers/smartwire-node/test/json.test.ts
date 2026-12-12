// Issue #1063 (session-settings.md 9.11): JSON, JSONB and JSONPATH have no
// fixed wire encoding. The driver decodes UTF-8 and, for bytes that are not
// valid UTF-8, LATIN9. It never raises 22021 unless jsonEncoding is utf8.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { connect, SmartWireError, type Connection } from "../src/index";
import { T as DT } from "../src/decode";
import { C, D, FakeNps, T, Z, dbos, target } from "./fakenps";

const quiet = { warn: (): void => undefined };
// The measured bytes of #1063 (NPS 11.2.1.10, LATIN9 database).
const LATIN9 = Buffer.from("7b2261223a22e9a4227d", "hex"); // {"a":"é€"} stored in LATIN9
const UTF8 = Buffer.from('{"a":"é€ż"}', "utf8");
const KINDS: [string, number, number][] = [["JSON", DT.JSON, 2652], ["JSONB", DT.JSONB, 2653], ["JSONPATH", DT.JSONPATH, 2654]];

async function withRows(answer: Buffer, opts: Record<string, unknown>, fn: (c: Connection) => Promise<void>): Promise<void> {
  const f = await new FakeNps({
    onQuery: (sql, s) => s.write(sql.startsWith("SELECT") ? answer : Buffer.concat([C(sql.split(" ")[0]), Z()])),
  }).start();
  const c = await connect({ ...target(f), logger: quiet, rowMode: "array", ...opts });
  try {
    await fn(c);
  } finally {
    await c.close();
    await f.stop();
  }
}

function table(type: number, oid: number, values: Buffer[]): Buffer {
  return Buffer.concat([T([{ name: "j", oid }]), dbos([{ type, size: 100, fixed: false }], values.map((v) => [v])),
    C(`SELECT ${values.length}`), Z()]);
}

function textRows(oid: number, values: Buffer[]): Buffer {
  return Buffer.concat([T([{ name: "j", oid }]), ...values.map((v) => D([v])), C(`SELECT ${values.length}`), Z()]);
}

describe("JSON, JSONB and JSONPATH decoding (9.11)", () => {
  for (const [kind, type, oid] of KINDS) {
    it(`${kind}, table path: UTF-8 bytes and LATIN9 bytes both decode, with no 22021`, async () => {
      await withRows(table(type, oid, [UTF8, LATIN9]), {}, async (c) => {
        assert.deepEqual((await c.query("SELECT j FROM t")).rows, [['{"a":"é€ż"}'], ['{"a":"é€"}']]);
      });
    });

    it(`${kind}, text-row path: the same rule`, async () => {
      await withRows(textRows(oid, [UTF8, LATIN9]), {}, async (c) => {
        assert.deepEqual((await c.query("SELECT j")).rows, [['{"a":"é€ż"}'], ['{"a":"é€"}']]);
      });
    });

    it(`${kind}: jsonEncoding utf8 raises 22021 for LATIN9 bytes, and the transaction stays usable`, async () => {
      for (const answer of [table(type, oid, [UTF8, LATIN9]), textRows(oid, [UTF8, LATIN9])]) {
        await withRows(answer, { jsonEncoding: "utf8" }, async (c) => {
          await c.begin();
          await assert.rejects(c.query("SELECT j FROM t"), (e: SmartWireError) => {
            assert.equal(e.sqlstate, "22021");
            assert.match(e.message, new RegExp(`column 1 \\(j\\): the bytes of a ${kind} value are not valid UTF-8`));
            return true;
          });
          assert.equal(c.isClosed, false);
          assert.equal(c.transactionFailed, false, "a client decode error does not fail the transaction");
        });
      }
    });

    it(`${kind}: jsonEncoding latin9 never tries UTF-8`, async () => {
      for (const answer of [table(type, oid, [Buffer.from("c3a9", "hex")]), textRows(oid, [Buffer.from("c3a9", "hex")])]) {
        await withRows(answer, { jsonEncoding: "latin9" }, async (c) => {
          assert.deepEqual((await c.query("SELECT j FROM t")).rows, [["Ã©"]]);
        });
      }
    });
  }

  it("the documented limit: LATIN9 bytes that are also valid UTF-8 read as UTF-8 under auto", async () => {
    await withRows(table(DT.JSON, 2652, [Buffer.from("c3a9", "hex")]), {}, async (c) => {
      assert.deepEqual((await c.query("SELECT j FROM t")).rows, [["é"]]);
    });
  });

  it("a text cell of another type stays strict UTF-8", async () => {
    await withRows(textRows(2530, [LATIN9]), {}, async (c) => {
      await assert.rejects(c.query("SELECT j"), (e: SmartWireError) => e.sqlstate === "22021");
    });
  });

  it("a bad jsonEncoding fails before any network I/O, and the message does not repeat the value", async () => {
    await assert.rejects(connect({ host: "192.0.2.1", database: "d", user: "u", jsonEncoding: "secret-ebcdic" }),
      (e: SmartWireError) => /jsonEncoding must be auto, utf8 or latin9; no connection was opened/.test(e.message) && !/secret/.test(e.message));
  });
});

describe("the untyped literal (DBOS type 18) decodes as VARCHAR does", () => {
  const types = [{ type: DT.UNKNOWN, size: 20, fixed: false }];
  const answer = Buffer.concat([T([{ name: "v", oid: 705 }]), dbos(types, [[Buffer.from([0x41, 0xa4])]]), C("SELECT 1"), Z()]);

  it("charVarcharEncoding latin9 (the default)", async () => {
    await withRows(answer, {}, async (c) => {
      assert.deepEqual((await c.query("SELECT 'A€' FROM t")).rows, [["A€"]]);
    });
  });

  it("charVarcharEncoding utf8 raises 22021 for other bytes", async () => {
    await withRows(answer, { charVarcharEncoding: "utf8" }, async (c) => {
      await assert.rejects(c.query("SELECT 'A€' FROM t"), (e: SmartWireError) => e.sqlstate === "22021");
    });
  });
});

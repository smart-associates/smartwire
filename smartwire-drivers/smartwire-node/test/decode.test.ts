// Type decoding: DBOS tuples (table rows), text rows, and the CHAR/VARCHAR
// encoding option. The fake server sends the bytes; the driver decodes.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { connect, SmartWireError, type Connection } from "../src/index";
import { T as DT, fmtInterval, isoDateParts } from "../src/decode";
import { C, D, FakeNps, T, Z, dbos, target } from "./fakenps";

const quiet = { warn: (): void => undefined };

function le(n: number, size: number, signed = true): Buffer {
  const b = Buffer.alloc(size);
  if (size === 1) {
    if (signed) b.writeInt8(n);
    else b.writeUInt8(n);
  }
  else if (size === 2) b.writeInt16LE(n);
  else b.writeInt32LE(n);
  return b;
}
function i64(n: bigint): Buffer {
  const b = Buffer.alloc(8);
  b.writeBigInt64LE(n);
  return b;
}
/** NUMERIC words: most significant 32-bit word first, each word little-endian. */
function numericBytes(v: bigint, words: number): Buffer {
  const bits = BigInt(32 * words);
  let u = v < 0n ? (1n << bits) + v : v;
  const out = Buffer.alloc(4 * words);
  for (let w = words - 1; w >= 0; w--) {
    out.writeUInt32LE(Number(u & 0xffffffffn), 4 * w);
    u >>= 32n;
  }
  return out;
}

async function withServer(answer: Buffer | ((sql: string) => Buffer), opts: Record<string, unknown>,
  fn: (c: Connection, f: FakeNps) => Promise<void>): Promise<void> {
  const f = await new FakeNps({
    onQuery: (sql, s) => s.write(typeof answer === "function" ? answer(sql) : answer),
  }).start();
  const c = await connect({ ...target(f), logger: quiet, ...opts });
  try {
    await fn(c, f);
  } finally {
    await c.close();
    await f.stop();
  }
}

describe("DBOS tuples: every type", () => {
  const types = [
    { type: DT.INT1, size: 1, fixed: true }, { type: DT.INT2, size: 2, fixed: true },
    { type: DT.INT, size: 4, fixed: true }, { type: DT.INT8, size: 8, fixed: true },
    { type: DT.FLOAT, size: 4, fixed: true }, { type: DT.DOUBLE, size: 8, fixed: true },
    { type: DT.BOOL, size: 1, fixed: true }, { type: DT.DATE, size: 4, fixed: true },
    { type: DT.TIME, size: 8, fixed: true }, { type: DT.TIMESTAMP, size: 8, fixed: true },
    { type: DT.INTERVAL, size: 12, fixed: true }, { type: DT.TIMETZ, size: 12, fixed: true },
    { type: DT.NUMERIC, size: (38 << 8) | 10, fixed: true }, { type: DT.NUMERIC, size: (5 << 8) | 2, fixed: true },
    { type: DT.CHAR, size: 4, fixed: true }, { type: DT.VARCHAR, size: 20, fixed: false },
    { type: DT.NCHAR, size: 5, fixed: false }, { type: DT.NVARCHAR, size: 20, fixed: false },
    { type: DT.JSON, size: 100, fixed: false }, { type: DT.VARBINARY, size: 10, fixed: false },
  ];
  const names = ["i1", "i2", "i4", "i8", "f4", "f8", "b", "d", "t", "ts", "iv", "ttz", "n38", "n5", "c", "vc", "nc", "nvc", "j", "vb"];
  const f4 = Buffer.alloc(4);
  f4.writeFloatLE(16777216);
  const f8 = Buffer.alloc(8);
  f8.writeDoubleLE(0.1);
  const big = 12345678901234567890123456789012345678n;
  const tz = Buffer.concat([i64(3_723_000_000n), le(-3600 - 1800, 4)]);
  const row = [
    le(-128, 1), le(-32768, 2), le(2147483647, 4), i64(-9223372036854775808n), f4, f8, Buffer.from([1]),
    le(-730_120, 4), i64(45_296_789_000n), i64(-1n), Buffer.concat([i64(-3_600_000_000n), le(-13, 4)]), tz,
    numericBytes(-big, 4), numericBytes(12345n, 1),
    Buffer.from("ab  ", "latin1"), Buffer.from("x'y\\z", "latin1"),
    Buffer.from("żó", "utf8"), Buffer.from("日本 😀", "utf8"), Buffer.from('{"a":1}', "utf8"), Buffer.from([0, 0xff]),
  ];
  const answer = Buffer.concat([T(names.map((name) => ({ name, oid: 0 }))), dbos(types, [row, row.map(() => null)]), C("SELECT 2"), Z()]);

  it("decodes each type to its JavaScript value", async () => {
    await withServer(answer, { rowMode: "array" }, async (c) => {
      const r = await c.query("SELECT * FROM all_types");
      const v = r.rows[0] as unknown as unknown[];
      assert.equal(v[0], -128);
      assert.equal(v[1], -32768);
      assert.equal(v[2], 2147483647);
      assert.equal(v[3], -9223372036854775808n, "INT8 is a bigint, never a lossy number");
      assert.equal(v[4], 16777216, "REAL keeps its float32 value");
      assert.equal(v[5], 0.1);
      assert.equal(v[6], true);
      assert.equal(v[7], "0001-12-31 BC", "a BC date keeps its BC marker");
      assert.equal(v[8], "12:34:56.789");
      assert.equal(v[9], "1999-12-31 23:59:59.999999", "a negative timestamp floors to the day before");
      assert.equal(v[10], "-1 year -1 mon -01:00:00");
      assert.equal(v[11], "01:02:03+01:30");
      assert.equal(v[12], "-1234567890123456789012345678.9012345678", "NUMERIC(38,10) keeps every digit");
      assert.equal(v[13], "123.45");
      assert.equal(v[14], "ab  ");
      assert.equal(v[15], "x'y\\z");
      assert.equal(v[16], "żó   ", "NCHAR(5) pads to 5 code points");
      assert.equal(v[17], "日本 😀");
      assert.equal(v[18], '{"a":1}');
      assert.deepEqual(v[19], Buffer.from([0, 0xff]));
      assert.deepEqual(r.rows[1], names.map(() => null), "every NULL is null");
      assert.equal(r.rowCount, -1);
      assert.equal(r.command, "SELECT 2");
    });
  });

  it("gives object rows keyed by column name by default", async () => {
    await withServer(answer, {}, async (c) => {
      const r = await c.query("SELECT * FROM all_types");
      const o = r.rows[0] as Record<string, unknown>;
      assert.equal(o.i4, 2147483647);
      assert.equal(o.n5, "123.45");
    });
  });
});

describe("text formats", () => {
  it("formats dates of the far past and future", () => {
    assert.deepEqual(isoDateParts(0), ["2000-01-01", ""]);
    assert.deepEqual(isoDateParts(-730_120), ["0001-12-31", " BC"]);
    assert.deepEqual(isoDateParts(-730_486), ["0002-12-31", " BC"]);
    assert.deepEqual(isoDateParts(-1), ["1999-12-31", ""]);
    assert.deepEqual(isoDateParts(2_912_896), ["9975-03-29", ""]);
  });
  it("formats intervals with the sign of each part", () => {
    assert.equal(fmtInterval(0n, 0), "00:00:00");
    assert.equal(fmtInterval(86_400_000_000n, 14), "1 year 2 mons 1 day");
    assert.equal(fmtInterval(-1n, 0), "-00:00:00.000001");
  });
});

describe("text rows ('D')", () => {
  const cols = [
    { name: "a", oid: 2500 }, { name: "b", oid: 21 }, { name: "c", oid: 23 }, { name: "d", oid: 20 },
    { name: "e", oid: 700 }, { name: "f", oid: 701 }, { name: "g", oid: 16 }, { name: "h", oid: 1700 },
    { name: "i", oid: 1082 }, { name: "j", oid: 1184 }, { name: "k", oid: 2568 }, { name: "l", oid: 1043 },
  ];
  const vals = ["-5", "7", "100", "9223372036854775807", "1.1", "2.5", "t",
    "99999999999999999999999999999999999.999", "2026-12-11", "2026-12-11 10:00:00", "X'00ff'", "€ ż"];
  it("types each value by its OID", async () => {
    await withServer(Buffer.concat([T(cols), D(vals), D(cols.map(() => null)), C("SELECT 1"), Z()]), { rowMode: "array" }, async (c) => {
      const r = await c.query("SELECT 1");
      assert.deepEqual(r.rows[0], [-5, 7, 100, 9223372036854775807n, Math.fround(1.1), 2.5, true,
        "99999999999999999999999999999999999.999", "2026-12-11", "2026-12-11 10:00:00", Buffer.from([0, 0xff]), "€ ż"]);
      assert.deepEqual(r.rows[1], cols.map(() => null));
    });
  });

  it("a malformed row closes the connection (the stream position is unknown)", async () => {
    const bad = Buffer.concat([T([{ name: "a", oid: 23 }]), D(["1"]).subarray(0, 12), Buffer.from([0x44, 0, 0, 0, 0, 0, 0, 0, 1, 0x80]), C("SELECT 1"), Z()]);
    const f = await new FakeNps({ onQuery: (_s, s) => s.write(bad) }).start();
    const c = await connect({ ...target(f), logger: quiet });
    try {
      await assert.rejects(c.query("SELECT 1"), /malformed server message: column 1 value length .*the connection is closed/);
      assert.equal(c.isClosed, true);
    } finally {
      await c.close();
      await f.stop();
    }
  });
});

describe("column sizes", () => {
  it("reads precision, scale and length from atttypmod (header 12, or 16 with 64-bit varlena)", async () => {
    const cols = [{ name: "n", oid: 1700, typmod: (10 << 16) + 2 + 12 }, { name: "v", oid: 1043, typmod: 7 + 12 },
      { name: "x", oid: 23, typmod: -1 }];
    await withServer(Buffer.concat([T(cols), C("SELECT 0"), Z()]), {}, async (c) => {
      const r = await c.query("SELECT n, v, x FROM t");
      assert.deepEqual(r.columns, [{ name: "n", typeOid: 1700, precision: 10, scale: 2 }, { name: "v", typeOid: 1043, length: 7 },
        { name: "x", typeOid: 23 }]);
    });
  });
});

describe("charVarcharEncoding", () => {
  const types = [{ type: DT.CHAR, size: 3, fixed: true }, { type: DT.VARCHAR, size: 20, fixed: false },
    { type: DT.NVARCHAR, size: 20, fixed: false }];
  const cols = [{ name: "c", oid: 1042 }, { name: "v", oid: 1043 }, { name: "n", oid: 2530 }];
  const latin9Row = [Buffer.from([0xa4, 0xa6, 0xbe]), Buffer.from([0xa4, 0x75, 0x72, 0x6f, 0x20, 0xa6, 0x20, 0xb8, 0x20, 0xbd, 0x20, 0xbe]),
    Buffer.from("€uro", "utf8")];
  const utf8Row = [Buffer.from("€", "utf8"), Buffer.from("café ż €", "utf8"), Buffer.from("€", "utf8")];
  const answer = (row: Buffer[]): Buffer => Buffer.concat([T(cols), dbos(types, [row]), C("SELECT 1"), Z()]);

  it("latin9 (the default) decodes € Š ž œ Ÿ", async () => {
    await withServer(answer(latin9Row), { rowMode: "array" }, async (c) => {
      assert.deepEqual((await c.query("SELECT * FROM t")).rows[0], ["€ŠŸ", "€uro Š ž œ Ÿ", "€uro"]);
    });
  });

  it("latin1 decodes the same bytes as ISO 8859-1", async () => {
    await withServer(answer(latin9Row), { rowMode: "array", charVarcharEncoding: "ISO-8859-1" }, async (c) => {
      assert.deepEqual((await c.query("SELECT * FROM t")).rows[0], ["¤¦¾", "¤uro ¦ ¸ ½ ¾", "€uro"]);
    });
  });

  it("utf8 decodes UTF-8 bytes of a VARCHAR", async () => {
    await withServer(answer(utf8Row), { rowMode: "array", charVarcharEncoding: "utf8" }, async (c) => {
      assert.deepEqual((await c.query("SELECT * FROM t")).rows[0], ["€", "café ż €", "€"]);
    });
  });

  it("utf8 with bytes that are not UTF-8 fails after the answer, and the connection stays usable", async () => {
    let n = 0;
    await withServer(() => (n++ === 0 ? answer(latin9Row) : answer(utf8Row)), { rowMode: "array", charVarcharEncoding: "utf-8" }, async (c) => {
      await assert.rejects(c.query("SELECT * FROM t"), (e: SmartWireError) => {
        assert.equal(e.sqlstate, "22021");
        assert.match(e.message, /not valid UTF-8/);
        return true;
      });
      assert.equal(c.isClosed, false);
      assert.deepEqual((await c.query("SELECT * FROM t")).rows[0], ["€", "café ż €", "€"]);
    });
  });
});

// S3: NCHAR, NVARCHAR, JSON, JSONB, JSONPATH, unknown types and every text
// ('D') cell are always UTF-8, whatever charVarcharEncoding says. Before,
// bad bytes became U+FFFD with no error, so damaged data read as good data.
describe("always-UTF-8 values", () => {
  const bad = Buffer.from([0x41, 0xff, 0x42]);
  const kinds: [string, number][] = [["NCHAR", DT.NCHAR], ["NVARCHAR", DT.NVARCHAR], ["JSON", DT.JSON],
    ["JSONB", DT.JSONB], ["JSONPATH", DT.JSONPATH], ["text", DT.UNKNOWN]];
  const cols = [{ name: "id", oid: 23 }, { name: "j", oid: 2530 }];
  const ok = (sql: string): Buffer => Buffer.concat([C(sql.startsWith("BEGIN") ? "BEGIN" : "SET"), Z()]);

  for (const [kind, type] of kinds) {
    it(`${kind}: bytes that are not UTF-8 give 22021 that names the column, after the answer`, async () => {
      const types = [{ type: DT.INT, size: 4, fixed: true }, { type, size: 20, fixed: false }];
      const answer = (sql: string): Buffer => sql === "SELECT * FROM t"
        ? Buffer.concat([T(cols), dbos(types, [[le(1, 4), Buffer.from("ok", "utf8")], [le(2, 4), bad]]), C("SELECT 2"), Z()])
        : ok(sql);
      await withServer(answer, { rowMode: "array" }, async (c) => {
        await c.begin();
        await assert.rejects(c.query("SELECT * FROM t"), (e: SmartWireError) => {
          assert.equal(e.sqlstate, "22021");
          assert.match(e.message, new RegExp(`column 2 \\(j\\): the bytes of a ${kind} value are not valid UTF-8`));
          return true;
        });
        assert.equal(c.isClosed, false);
        assert.equal(c.inTransaction, true, "a decode error does not end the transaction");
        await c.query("SELECT 1"); // no 25P02: the transaction is not failed
      });
    });
  }

  it("a text row ('D') cell with bytes that are not UTF-8 gives 22021 that names the column", async () => {
    const answer = (sql: string): Buffer => sql.startsWith("SELECT")
      ? Buffer.concat([T(cols), D(["1", "ok"]), D(["2", bad]), C("SELECT 2"), Z()])
      : ok(sql);
    await withServer(answer, { rowMode: "array" }, async (c) => {
      await assert.rejects(c.query("SELECT 1, 'x'"), (e: SmartWireError) =>
        e.sqlstate === "22021" && /column 2 \(j\): the bytes of a text value are not valid UTF-8/.test(e.message));
      assert.equal(c.isClosed, false);
    });
  });

  it("valid UTF-8 in these types decodes as before", async () => {
    const types = [{ type: DT.INT, size: 4, fixed: true }, { type: DT.JSON, size: 20, fixed: false }];
    const answer = (sql: string): Buffer => sql.startsWith("SELECT")
      ? Buffer.concat([T(cols), dbos(types, [[le(1, 4), Buffer.from('{"a":"ż€"}', "utf8")]]), C("SELECT 1"), Z()])
      : ok(sql);
    await withServer(answer, { rowMode: "array" }, async (c) => {
      assert.deepEqual((await c.query("SELECT * FROM t")).rows, [[1, '{"a":"ż€"}']]);
    });
  });

  it("the CHAR error also names the column", async () => {
    const types = [{ type: DT.VARCHAR, size: 20, fixed: false }];
    const answer = (sql: string): Buffer => sql.startsWith("SELECT")
      ? Buffer.concat([T([{ name: "v", oid: 1043 }]), dbos(types, [[Buffer.from([0xa4])]]), C("SELECT 1"), Z()])
      : ok(sql);
    await withServer(answer, { charVarcharEncoding: "utf8" }, async (c) => {
      await assert.rejects(c.query("SELECT * FROM t"), (e: SmartWireError) =>
        e.sqlstate === "22021" && /^column 1 \(v\): the bytes of a CHAR or VARCHAR value/.test(e.message));
    });
  });
});

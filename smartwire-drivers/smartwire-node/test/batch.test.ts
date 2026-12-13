// Issue #1059: executeBatch. Every parameter set is rendered before any
// I/O; a DML batch runs in one transaction; a large plain INSERT loads its
// rows through an external table from a private temporary directory.

import { strict as assert } from "node:assert";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { afterEach, beforeEach, describe, it } from "node:test";
import { connect, Pool, type Connection, type SmartWireError } from "../src/index";
import { batchHooks, bulkText } from "../src/batch";
import { C, catalogReads, E, FakeNps, T, Z, target, type FakeSession } from "./fakenps";

const warnings: string[] = [];
const log = { warn: (m: string): void => { warnings.push(m); } };

function head(type: string): Buffer {
  const b = Buffer.alloc(5);
  b[0] = type.charCodeAt(0);
  return b;
}
function i32(...v: number[]): Buffer {
  const b = Buffer.alloc(4 * v.length);
  v.forEach((x, k) => b.writeInt32BE(x, 4 * k));
  return b;
}
const cstr = (s: string): Buffer => Buffer.from(s + "\0", "utf8");
/** 'l': the server asks for the file `name`; block size 64 KiB. */
const l = (name: string): Buffer => Buffer.concat([head("l"), Buffer.alloc(4), cstr(name), i32(7), i32(0, 65536)]);
/** 'e': a log file in dir. */
function e(dir: string, name: string, data: string): Buffer {
  const d = cstr(dir);
  const b = Buffer.from(data);
  return Buffer.concat([head("e"), i32(d.length), d, cstr(name), i32(1), i32(b.length), b, i32(0)]);
}
async function readLoad(s: FakeSession): Promise<string> {
  const r = s.reader;
  await r.read(4); // the client version
  const parts: Buffer[] = [];
  for (;;) {
    const st = await r.int32();
    if (st === 1) parts.push(Buffer.from(await r.read(await r.int32())));
    else if (st === 3) return Buffer.concat(parts).toString("latin1");
    else throw new Error(`fake: load status ${st}`);
  }
}

const INT4 = 23;
const VARCHAR = 1043;
const NUMERIC = 1700;
/** The typmod of NUMERIC(p, s) without 64-bit varlena. */
const numTypmod = (p: number, s: number): number => (p << 16) | (s + 12);

interface Ctx { f: FakeNps; c: Connection; sql: string[] }
let ctx: Ctx | undefined;
let dir = "";
const savedHooks = { ...batchHooks };
beforeEach(() => {
  dir = fs.mkdtempSync(path.join(os.tmpdir(), "sw1059-"));
  warnings.length = 0;
});
afterEach(async () => {
  Object.assign(batchHooks, savedHooks);
  if (ctx !== undefined) {
    if (!ctx.c.isClosed) await ctx.c.close();
    await ctx.f.stop();
  }
  ctx = undefined;
  fs.rmSync(dir, { recursive: true, force: true });
});

type Handler = (sql: string, s: FakeSession) => Buffer | undefined | Promise<Buffer | undefined>;

/** A server with transactions; `h` answers the other statements (default: "INSERT 0 1"). */
async function open(h: Handler = () => undefined, opts: Record<string, unknown> = {}): Promise<Ctx> {
  const sql: string[] = [];
  const f = new FakeNps({
    onQuery: async (q, s) => {
      sql.push(q);
      const own = await h(q, s);
      if (own !== undefined) return void s.write(own);
      if (/^(BEGIN|COMMIT|ROLLBACK)$/.test(q)) return void s.write(Buffer.concat([C(q), Z()]));
      s.write(Buffer.concat([C("INSERT 0 1"), Z()]));
    },
  });
  await f.start();
  const c = await connect({ ...target(f), logger: log, ...opts });
  ctx = { f, c, sql };
  return ctx;
}

describe("executeBatch: statements", () => {
  it("renders every set before any I/O: a bad set sends nothing and names its index", async () => {
    const { c, sql } = await open();
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?, ?)", [[1, "a"], [2, "b\0c"], [3, "c"]]), (err: SmartWireError) => {
      assert.match(err.message, /parameter set at index 1 \(set 2 of 3\) is not valid: parameter 2: .*NUL.*nothing was sent/);
      assert.equal(err.batchIndex, 1);
      return true;
    });
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?, ?)", [[1, "a"], [2]]), /index 1 .*parameter 2 not supplied/);
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?)", [[1], "x" as unknown as unknown[]]), /index 1 is not an array/);
    assert.deepEqual(sql, [], "nothing went to the server");
  });

  it("no sets: nothing is sent", async () => {
    const { c, sql } = await open();
    assert.deepEqual(await c.executeBatch("INSERT INTO T VALUES (?)", []), { rowCount: 0, rowCounts: [], bulk: 0 });
    assert.deepEqual(sql, []);
  });

  it("two or more DML sets run in one transaction, with safe literals", async () => {
    const { c, sql } = await open();
    const r = await c.executeBatch("INSERT INTO T VALUES (?, ?)", [[1, "O'Brien"], [2, null]]);
    assert.deepEqual(r, { rowCount: 2, rowCounts: [1, 1], bulk: 0 });
    assert.deepEqual(sql, ["BEGIN", "INSERT INTO T VALUES ( 1, 'O''Brien')", "INSERT INTO T VALUES ( 2, NULL)", "COMMIT"]);
    assert.equal(c.inTransaction, false);
  });

  it("one set keeps autocommit: no BEGIN", async () => {
    const { c, sql } = await open();
    await c.executeBatch("UPDATE T SET A = ?", [[1]]);
    assert.deepEqual(sql, ["UPDATE T SET A =  1"]);
  });

  it("a failed set rolls the batch back; the error names the set and says that none is committed", async () => {
    const { c, sql } = await open((q) => (q.includes(" 2") ? Buffer.concat([E("ERROR:  duplicate key"), Z()]) : undefined));
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?)", [[1], [2], [3]]), (err: SmartWireError) => {
      assert.match(err.message, /parameter set at index 1 \(set 2 of 3\) failed: ERROR: {2}duplicate key; all sets are rolled back/);
      assert.equal(err.batchIndex, 1);
      assert.equal(err.batchRowCount, 0);
      return true;
    });
    assert.deepEqual(sql, ["BEGIN", "INSERT INTO T VALUES ( 1)", "INSERT INTO T VALUES ( 2)", "ROLLBACK"]);
    assert.equal(c.inTransaction, false);
    assert.equal(c.isClosed, false);
  });

  it("inside a transaction of the caller the batch stays in it: no BEGIN, no COMMIT, no ROLLBACK", async () => {
    const { c, sql } = await open((q) => (q.includes(" 2") ? Buffer.concat([E("ERROR:  duplicate key"), Z()]) : undefined));
    await c.begin();
    await c.executeBatch("INSERT INTO T VALUES (?)", [[1], [3]]);
    assert.equal(c.inTransaction, true);
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?)", [[1], [2], [3]]), (err: SmartWireError) => {
      assert.match(err.message, /index 1 .*failed.*in the open transaction of the caller; roll that transaction back/);
      assert.equal(err.batchRowCount, 1);
      return true;
    });
    assert.equal(c.inTransaction, true);
    assert.equal(c.transactionFailed, true);
    assert.equal(sql.filter((q) => /^(BEGIN|COMMIT|ROLLBACK)$/.test(q)).join(), "BEGIN");
    await c.rollback();
  });

  it("a COMMIT that the server answers with ROLLBACK fails the batch (40000): nothing reads as committed", async () => {
    const { c } = await open((q) => (q === "COMMIT" ? Buffer.concat([C("ROLLBACK"), Z()]) : undefined));
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?)", [[1], [2]]), (err: SmartWireError) => {
      assert.equal(err.sqlstate, "40000");
      assert.equal(err.batchRowCount, 0);
      return true;
    });
    assert.equal(c.inTransaction, false);
  });

  it("a ROLLBACK that fails closes the connection: no later statement runs in the old transaction", async () => {
    const { c } = await open((q) => {
      if (q.includes(" 2")) return Buffer.concat([E("ERROR:  duplicate key"), Z()]);
      if (q === "ROLLBACK") return Buffer.concat([E("ERROR:  cannot roll back"), Z()]);
      return undefined;
    });
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?)", [[1], [2]]), /index 1 .*the ROLLBACK of the batch transaction was not confirmed, so the driver closed the connection/);
    assert.equal(c.isClosed, true);
  });

  it("SQL text that is not DML runs with no batch transaction", async () => {
    const { c, sql } = await open(() => Buffer.concat([C("CALL"), Z()]));
    await c.executeBatch("CALL P(?)", [[1], [2]]);
    assert.deepEqual(sql, ["CALL P( 1)", "CALL P( 2)"]);
  });

  it("Pool.executeBatch runs on one pool connection", async () => {
    const { f, sql } = await open();
    const pool = new Pool({ ...target(f), logger: log });
    try {
      assert.equal((await pool.executeBatch("DELETE FROM T WHERE A = ?", [[1], [2]])).rowCount, 2);
      assert.deepEqual(sql, ["BEGIN", "DELETE FROM T WHERE A =  1", "DELETE FROM T WHERE A =  2", "COMMIT"]);
    } finally {
      await pool.end();
    }
  });
});

describe("executeBatch: the external-table path", () => {
  const cols = T([{ name: "ID", oid: INT4 }, { name: "NAME", oid: VARCHAR }, { name: "AMT", oid: NUMERIC, typmod: numTypmod(10, 2) }]);
  const probe = Buffer.concat([cols, C("SELECT 0"), Z()]);
  interface Seen { file?: string; data?: string; dirMode?: number; fileMode?: number; work?: string }

  /** Answers the probe and the load; `loaded` is the row count of the load tag. */
  function loader(seen: Seen, loaded?: number, logText?: string, identifierCase = "UPPERCASE", answer = probe): Handler {
    return async (q, s) => {
      if (q.startsWith("SELECT * FROM")) return answer;
      const cat = catalogReads(q, identifierCase);
      if (cat !== undefined) return cat;
      const m = /^INSERT INTO (\S+) SELECT \* FROM EXTERNAL '([^']+)' SAMEAS \1 USING \(REMOTESOURCE 'odbc' .* MAXERRORS (\d+) LOGDIR '([^']+)'\)$/.exec(q);
      if (m === null) return undefined;
      seen.file = m[2];
      seen.work = m[4];
      seen.dirMode = fs.statSync(m[4]).mode & 0o777;
      seen.fileMode = fs.statSync(m[2]).mode & 0o777;
      s.write(l(m[2]));
      seen.data = await readLoad(s);
      const n = loaded ?? seen.data.split(/(?<!\\)\n/).length - 1;
      return Buffer.concat([logText !== undefined ? e(m[4], "T", logText) : Buffer.alloc(0), C(`INSERT 0 ${n}`), Z()]);
    };
  }
  const rows = (n: number): unknown[][] => Array.from({ length: n }, (_, i) => [i, `n${i}`, 1.5]);

  it("loads a large plain INSERT through one external-table statement, in a 0700 directory, and removes it", async () => {
    const seen: Seen = {};
    const { c, sql } = await open(loader(seen));
    const sets = rows(20);
    sets[3] = [3, "a|b\\c\nd", null];
    const r = await c.executeBatch("insert into T (id, name, amt) values (?, ?, ?)", sets);
    assert.equal(r.rowCount, 20);
    assert.equal(r.bulk, 20);
    // The column list folds with the catalog rule: the version and the
    // identifier_case are read once for the connection.
    assert.deepEqual(sql.filter((q) => !q.startsWith("INSERT")), ["BEGIN", "SELECT * FROM T LIMIT 0", "SELECT version() AS version", "SELECT identifier_case", "COMMIT"]);
    assert.equal(sql.filter((q) => q.startsWith("INSERT")).length, 1, "one load statement");
    const lines = (seen.data as string).split(/(?<!\\)\n/);
    assert.equal(lines[0], "0|n0|1.5");
    assert.equal(lines[3], "3|a\\|b\\\\c\\\nd|\\N", "the delimiter, the escape and the line end are escaped; NULL is \\N");
    if (process.platform !== "win32") {
      assert.equal(seen.dirMode, 0o700, "the temporary directory is private");
      assert.equal(seen.fileMode, 0o600);
    }
    assert.equal(fs.existsSync(seen.work as string), false, "the temporary directory is removed");
  });

  it("below bulkRows, with bulkRows 0, or for SQL that is not a plain INSERT: statements", async () => {
    const seen: Seen = {};
    const { c, sql } = await open(loader(seen));
    assert.equal((await c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", rows(19))).bulk, 0);
    assert.equal((await c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", rows(25), { bulkRows: 0 })).bulk, 0);
    assert.equal((await c.executeBatch("INSERT INTO T VALUES (?, ?, UPPER(?))", rows(25))).bulk, 0);
    assert.equal((await c.executeBatch('INSERT INTO "t" VALUES (?, ?, ?)', rows(25))).bulk, 0);
    assert.equal(sql.some((q) => q.includes("EXTERNAL")), false);
    assert.equal(seen.file, undefined);
  });

  it("with localDataDir the temporary directory is inside it", async () => {
    const seen: Seen = {};
    const { c } = await open(loader(seen), { localDataDir: dir });
    assert.equal((await c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", rows(20))).bulk, 20);
    assert.equal(path.dirname(seen.work as string), fs.realpathSync(dir));
    assert.deepEqual(fs.readdirSync(dir), []);
  });

  it("a localDataDir with a Windows \\\\?\\ prefix is normalised: the load runs, and no path in the SQL has the prefix", async () => {
    const seen: Seen = {};
    const { c, sql } = await open(loader(seen), { localDataDir: "\\\\?\\" + fs.realpathSync(dir) });
    assert.equal((await c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", rows(20))).bulk, 20);
    assert.equal(path.dirname(seen.work as string), fs.realpathSync(dir));
    assert.equal(sql.some((q) => q.includes("\\\\?\\")), false);
  });

  it("a value that the file cannot carry exactly ends the load there; that set and the rest run as statements", async () => {
    const seen: Seen = {};
    const { c, sql } = await open(loader(seen));
    const sets = rows(30);
    sets[25] = [25, "zażółć", 1]; // non-ASCII text depends on the column encoding
    const r = await c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", sets);
    assert.equal(r.bulk, 25);
    assert.equal(r.rowCount, 30);
    assert.equal((seen.data as string).split("\n").length - 1, 25);
    assert.equal(sql.filter((q) => q.startsWith("INSERT INTO T VALUES")).length, 5);
    assert.match(sql.find((q) => q.includes("zażółć")) as string, /^INSERT INTO T VALUES \( 25, 'zażółć', {2}1\)$/);
  });

  it("the column list must be the table columns in order, or the batch runs as statements", async () => {
    const seen: Seen = {};
    const { c } = await open(loader(seen));
    assert.equal((await c.executeBatch("INSERT INTO T (NAME, ID, AMT) VALUES (?, ?, ?)", rows(20).map(([a, b, x]) => [b, a, x]))).bulk, 0);
    assert.equal((await c.executeBatch("INSERT INTO T (ID, NAME) VALUES (?, ?)", rows(20).map(([a, b]) => [a, b]))).bulk, 0);
  });

  it("the column list folds with the catalog rule (one fold), so a LOWERCASE server loads lower-case columns in bulk", async () => {
    const seen: Seen = {};
    const lower = Buffer.concat([T([{ name: "id", oid: INT4 }, { name: "name", oid: VARCHAR }, { name: "amt", oid: NUMERIC, typmod: numTypmod(10, 2) }]), C("SELECT 0"), Z()]);
    const { c } = await open(loader(seen, undefined, undefined, "LOWERCASE", lower));
    // toUpperCase() gave ID, which is not the stored name id: the batch ran as statements.
    assert.equal((await c.executeBatch("INSERT INTO T (ID, Name, amt) VALUES (?, ?, ?)", rows(20))).bulk, 20);
  });

  it("an identifier_case that no catalog row knows: a warning, and the sets run as statements", async () => {
    const seen: Seen = {};
    const { c, sql } = await open(loader(seen, undefined, undefined, "MIXEDCASE"));
    const r = await c.executeBatch("INSERT INTO T (ID, NAME, AMT) VALUES (?, ?, ?)", rows(20));
    assert.equal(r.bulk, 0);
    assert.equal(r.rowCount, 20);
    assert.equal(sql.some((q) => q.includes("EXTERNAL")), false);
    assert.ok(warnings.some((w) => /column names cannot be read.*identifier_case "MIXEDCASE"/.test(w)), warnings.join("\n"));
  });

  it("a load that skipped rows never reads as a success: the error names the sets from the load log", async () => {
    const seen: Seen = {};
    const logText = "Found bad records\n\nbad #: input row #(byte offset to last char examined) [field #, declaration] diagnostic\n" +
      "1: 6(16) [3, NUMERIC(10,2)] numeric overflow, \"99999999999\"[|]\n";
    const { c, sql } = await open(loader(seen, 19, logText));
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", rows(20)), (err: SmartWireError) => {
      assert.match(err.message, /1 of 20 parameter sets failed: index 5 \(column 3, NUMERIC\(10,2\)\): numeric overflow.*all sets are rolled back/);
      assert.equal(err.batchIndex, 5);
      assert.deepEqual(err.batchIndexes, [5]);
      assert.equal(err.batchRowCount, 0);
      return true;
    });
    assert.equal(sql.at(-1), "ROLLBACK");
    assert.equal(c.inTransaction, false);
    assert.equal(fs.existsSync(seen.work as string), false);
  });

  it("a row count that the log does not explain still fails the batch", async () => {
    const seen: Seen = {};
    const { c } = await open(loader(seen, 18));
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", rows(20)),
      /the server loaded 18 of 20 parameter sets, and the driver cannot name the failed sets/);
  });

  it("a statement error of the load rolls back and runs every set as a statement, so the error names the set", async () => {
    const { c, sql } = await open(async (q, s) => {
      if (q.startsWith("SELECT * FROM")) return probe;
      if (q.includes("EXTERNAL")) {
        const m = /EXTERNAL '([^']+)'/.exec(q) as RegExpExecArray;
        s.write(l(m[1]));
        await readLoad(s);
        return Buffer.concat([E("ERROR:  numeric overflow"), Z()]);
      }
      if (q.includes(" 7,")) return Buffer.concat([E("ERROR:  numeric overflow"), Z()]);
      return undefined;
    });
    await assert.rejects(c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", rows(20)), (err: SmartWireError) => {
      assert.equal(err.batchIndex, 7);
      assert.match(err.message, /index 7 .*numeric overflow; all sets are rolled back/);
      return true;
    });
    assert.deepEqual(sql.filter((q) => /^(BEGIN|COMMIT|ROLLBACK)$/.test(q)), ["BEGIN", "ROLLBACK", "BEGIN", "ROLLBACK"]);
    assert.equal(c.inTransaction, false);
  });

  it("the data file is created with O_EXCL: a name that is there is never written through", async () => {
    // mkdtemp gives a new directory, so the name cannot be there. Prove the
    // flag: the file is new, has one link, and is not a link.
    const seen: Seen = {};
    let st: fs.Stats | undefined;
    batchHooks.beforeLoad = (_d, file) => { st = fs.lstatSync(file); };
    const { c } = await open(loader(seen));
    await c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", rows(20));
    assert.equal(st?.isFile(), true);
    assert.equal(st?.nlink, 1);
  });

  it("a temporary directory that cannot be created keeps the statement path, with a warning", async () => {
    const seen: Seen = {};
    const gone = path.join(dir, "gone");
    fs.mkdirSync(gone);
    const { c } = await open(loader(seen), { localDataDir: gone });
    fs.rmdirSync(gone);
    const r = await c.executeBatch("INSERT INTO T VALUES (?, ?, ?)", rows(20));
    assert.equal(r.bulk, 0);
    assert.equal(r.rowCount, 20);
    assert.match(warnings.join("\n"), /cannot create its temporary directory/);
  });
});

describe("bulkText: the value must pair with the column exactly as a literal does", () => {
  const col = (typeOid: number, scale?: number): { name: string; typeOid: number; scale?: number } => ({ name: "C", typeOid, scale });
  const refused = (v: unknown, c: ReturnType<typeof col>): void => { assert.throws(() => bulkText(v, c), `${String(v)} for ${c.typeOid}`); };

  it("takes exact values", () => {
    assert.equal(bulkText(null, col(INT4)), "\\N");
    assert.equal(bulkText(12, col(INT4)), "12");
    assert.equal(bulkText(9007199254740993n, col(20)), "9007199254740993");
    assert.equal(bulkText(1.25, col(NUMERIC, 2)), "1.25");
    assert.equal(bulkText(true, col(16)), "1");
    assert.equal(bulkText("2026-12-11", col(1082)), "2026-12-11");
    assert.equal(bulkText("2026-12-11 10:30:00.5", col(1184)), "2026-12-11 10:30:00.5");
    assert.equal(bulkText("\\N", col(VARCHAR)), "\\\\N", "the text \\N is not NULL");
  });

  it("refuses what the file cannot carry exactly", () => {
    refused(1.5, col(INT4));
    refused("12", col(INT4));
    refused(1.255, col(NUMERIC, 2)); // a literal is rounded; the external table refuses
    refused(1.5, col(NUMERIC));
    refused(1e21, col(NUMERIC, 2)); // exponent text
    refused(1e-7, col(701));
    refused(0.1, col(700)); // REAL cannot hold 0.1 exactly
    refused(1, col(16));
    refused("11.12.2026", col(1082));
    refused("zażółć", col(VARCHAR));
    refused("a\0b", col(VARCHAR));
    refused(Buffer.from("x"), col(VARCHAR));
    refused("x", col(2568)); // VARBINARY
    refused(Number.NaN, col(701));
  });
});

// Batch B2 of CATALOG-AND-LOAD.md: the bulk load loadRows / loadCsv
// (section 7) and its rules file bulk-load.json (section 7.3). A port of the
// Python reference tests (bulk_load_test.py, load_review_1110_test.py) plus
// the rules of the review of #1118 (dotted name, error code, Windows paths)
// and the parser abort. The REAL load module, Catalog, Connection and
// external-table exchange run against a scripted server (test/loadnps.ts).
// Every guard has a test that makes it fire and checks that the dangerous
// action did not happen.

import { strict as assert } from "node:assert";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { after, afterEach, describe, it } from "node:test";
import { BadRowsError, Catalog, CatalogError, CatalogNotFoundError, connect, LoadError, loadCsv, loadRows, SmartWireError, TransactionRolledBackError, type Connection } from "../src/index";
import { LineMap, loadHooks, parseBulkLoad, shippedBulkLoadPath, valueKind } from "../src/load";
import { extHooks, guardPath, inside, normalPath, sqlPath } from "../src/exttab";
import { C, catalogReads, E, FakeNps, T, target, Z, type FakeSession } from "./fakenps";
import { e, i32, l, LoadNps, readLoad, x } from "./loadnps";
import { timing } from "../src/connection";

// Other drivers' tests can run at the same time and create and remove their
// own "smartwire-load-*" directories in the shared temporary directory. The
// leftover checks below compare that directory before and after, so this
// file uses a private temporary directory (os.tmpdir() reads these
// variables at each call, on Linux and on Windows).
const privateTmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "swb2-tmp-")));
for (const v of ["TMPDIR", "TEMP", "TMP"]) process.env[v] = privateTmp;
after(() => fs.rmSync(privateTmp, { recursive: true, force: true }));

const warnings: string[] = [];
const log = { warn: (m: string): void => { warnings.push(m); } };
const open: { srv: LoadNps; c: Connection }[] = [];
const tmpDirs: string[] = [];

afterEach(async () => {
  for (const { srv, c } of open.splice(0)) {
    if (!c.isClosed) await c.close();
    await srv.stop();
  }
  for (const d of tmpDirs.splice(0)) fs.rmSync(d, { recursive: true, force: true });
  warnings.length = 0;
});

async function conn(setup?: (s: LoadNps) => void, opts: Record<string, unknown> = {}): Promise<{ srv: LoadNps; c: Connection }> {
  const srv = await new LoadNps().start();
  setup?.(srv);
  const c = await connect({ ...target(srv.fake), logger: log, ...opts });
  open.push({ srv, c });
  return { srv, c };
}

function tmp(): string {
  const d = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "swb2-")));
  tmpDirs.push(d);
  return d;
}

/** A CSV file with this text in a new temporary directory. */
function csvFile(text: string): string {
  const f = path.join(tmp(), "in.csv");
  fs.writeFileSync(f, text);
  return f;
}

const leftovers = (): Set<string> => new Set(fs.readdirSync(os.tmpdir()).filter((n) => n.startsWith("smartwire-load-")));
const words = (srv: LoadNps): string[] => srv.sent.map((q) => q.split(/\s+/)[0].toUpperCase());
const changes = (srv: LoadNps, from = 0): string[] => srv.sent.slice(from).filter((q) => /^(CREATE|INSERT|BEGIN|DROP)/i.test(q));

async function rejects<T extends Error>(p: Promise<unknown>, cls: new (...a: never[]) => T, re?: RegExp): Promise<T> {
  let got: unknown;
  try {
    await p;
  } catch (err) {
    got = err;
  }
  assert.ok(got instanceof cls, `expected ${cls.name}, got ${String(got)}`);
  if (re !== undefined) assert.match((got as Error).message, re);
  return got as T;
}

const TEXTS: (string | null)[] = [null, "", "\\", "|", "\r", "\n", "\\N", "NULL", " a ", "x\r\ny", "€Š", "a\\|b"];

// ---- the rules file -------------------------------------------------------------------

describe("B2: bulk-load.json", () => {
  it("the shipped copy is byte-equal to smartwire-drivers/bulk-load.json", () => {
    const master = path.join(__dirname, "..", "..", "..", "bulk-load.json");
    assert.ok(fs.readFileSync(shippedBulkLoadPath()).equals(fs.readFileSync(master)));
  });

  it("reads the BIGINT limits exactly (JSON.parse alone rounds 2^63 - 1 up)", () => {
    const doc = loadHooks.document();
    const big = doc.type_rules.find((r) => r.template === "BIGINT");
    assert.deepEqual(big?.limits.map((x) => String(x.min ?? x.max)), ["-9223372036854775808", "9223372036854775807"]);
    assert.throws(() => parseBulkLoad('{"version": 2}', "x"), /version 2 is not supported/);
  });

  // RULE KEYS (review of jdbc #1117): a key or a value that the reader does
  // not implement is an error, never a silent default.
  it("refuses every csv_rules, escape_rules, encoding, form and kind value that the reader does not implement", () => {
    const text = fs.readFileSync(shippedBulkLoadPath(), "utf8");
    assert.ok(parseBulkLoad(text, "shipped"));
    // One edit: the path of a value in the document, and its new value.
    const changed = (where: (string | number)[], value: unknown): string => {
      const d = JSON.parse(text) as Record<string, unknown>;
      let o = d as Record<string | number, unknown>;
      for (const k of where.slice(0, -1)) o = o[k] as Record<string | number, unknown>;
      o[where[where.length - 1]] = value;
      return JSON.stringify(d);
    };
    const cases: [string, (string | number)[], unknown, RegExp][] = [
      ["unknown csv key", ["csv_rules", "trim_fields"], true, /csv_rules has the unknown key 'trim_fields'/],
      ["csv encoding", ["csv_rules", "encoding"], "klingon", /csv_rules.encoding 'klingon'/],
      ["unquoted_empty", ["csv_rules", "unquoted_empty"], "empty_string", /unquoted_empty 'empty_string' is not 'null'/],
      ["quoted_empty", ["csv_rules", "quoted_empty"], "null", /quoted_empty 'null' is not 'empty_string'/],
      ["record_ends", ["csv_rules", "record_ends"], ["\n"], /record_ends is not CR LF, LF and CR/],
      ["skip_empty_lines", ["csv_rules", "skip_empty_lines"], "yes", /skip_empty_lines must be true or false/],
      ["conflict_kind", ["csv_rules", "conflict_kind"], "blob", /conflict_kind 'blob' is no value kind/],
      ["unknown escape key", ["escape_rules", "quote"], "'", /escape_rules has the unknown key 'quote'/],
      ["escape length", ["escape_rules", "delimiter"], "||", /escape_rules.delimiter must be one character/],
      ["column encoding", ["column_encodings", 0, "encoding"], "ebcdic", /the encoding 'ebcdic' is unknown/],
      ["float form", ["float_text_rules", 0, "form"], "scientific", /the form 'scientific' is unknown/],
      ["text kind", ["text_rules", 0, "kind"], "money", /the kind 'money' cannot come from CSV text/],
    ];
    for (const [what, where, value, re] of cases) {
      assert.throws(() => parseBulkLoad(changed(where, value), "x"), (e: Error) => e.name === "LoadRulesError" && re.test(e.message), what);
    }
  });
});

// ---- loadRows -----------------------------------------------------------------------------

describe("B2: loadRows", () => {
  it("a new table from every kind of JavaScript value, in one transaction of its own, 0700/0600, the directory removed", async () => {
    const before = leftovers();
    const { srv, c } = await conn();
    const rows = [
      [1, 1.5, true, "a|b\\N\n", Buffer.from([1, 0x7c, 0x5c, 0x0a, 0xff]), 12345678901234567890n, { k: "v" }],
      [-9000000000, 1e-7, false, "€你", Buffer.alloc(0), 1n, [1, 2]],
      [null, null, null, null, null, null, null],
    ];
    const res = await loadRows(c, "ICX_NEW", rows, { columns: ["I", "F", "B", "T", "BY", "BIG", "J"] });
    assert.deepEqual([res.sent, res.inserted, res.rejected, res.created], [3, 3, 0, true]);
    assert.equal(res.table, '"ADMIN"."ICX_NEW"');
    assert.deepEqual(srv.createdSql, ['CREATE TABLE "ADMIN"."ICX_NEW" ("I" BIGINT, "F" DOUBLE PRECISION, "B" BOOLEAN, "T" NVARCHAR(6), ' +
      '"BY" VARBINARY(5), "BIG" NUMERIC(20,0), "J" NVARCHAR(9)) DISTRIBUTE ON RANDOM']);
    const got = srv.data("ADMIN", "ICX_NEW");
    assert.deepEqual(got[0].slice(0, 4), ["1", 1.5, true, "a|b\\N\n"]);
    assert.ok((got[0][4] as Buffer).equals(Buffer.from([1, 0x7c, 0x5c, 0x0a, 0xff])));
    assert.deepEqual(got[0].slice(5), ["12345678901234567890", '{"k":"v"}']);
    assert.deepEqual([got[1][0], got[1][1], got[1][3], got[1][6]], ["-9000000000", 1e-7, "€你", "[1,2]"]);
    assert.deepEqual(got[2], [null, null, null, null, null, null, null]);
    assert.deepEqual(words(srv).slice(-4), ["BEGIN", "CREATE", "INSERT", "COMMIT"]);
    assert.match(srv.inserts[0], /MAXERRORS 1 /);
    assert.equal(c.inTransaction, false);
    if (process.platform !== "win32") assert.deepEqual(srv.modes, { dir: 0o700, file: 0o600 });
    assert.deepEqual(leftovers(), before, "the temporary directory is left");
  });

  it("an existing table: VARCHAR as LATIN9, NVARCHAR as UTF-8, every special text loads back exactly", async () => {
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_TXT", [["ID", "INTEGER"], ["V", "CHARACTER VARYING(20)"], ["NV", "NATIONAL CHARACTER VARYING(20)"]]));
    const res = await loadRows(c, "ICX_TXT", TEXTS.map((t, k) => [k, t, t]));
    assert.deepEqual([res.inserted, res.created], [TEXTS.length, false]);
    assert.deepEqual(srv.createdSql, []);
    assert.deepEqual(srv.data("ADMIN", "ICX_TXT").map((r) => [r[1], r[2]]), TEXTS.map((t) => [t, t]));
    // The euro sign is the LATIN9 byte 0xA4 in V and UTF-8 in NV.
    assert.ok(srv.files[0].includes(Buffer.from([0x7c, 0xa4, 0xa6, 0x7c, 0xe2, 0x82, 0xac, 0xc5, 0xa0, 0x0a])));
  });

  it("a LATIN9, NUL or infinite-REAL refusal names the row and the column, and nothing is sent", async () => {
    const before = leftovers();
    const { srv, c } = await conn((s) => {
      s.addTable("ADMIN", "ICX_TXT", [["ID", "INTEGER"], ["V", "VARCHAR(20)"]]);
      s.addTable("ADMIN", "ICX_R", [["R", "REAL"], ["N", "NVARCHAR(5)"]]);
    });
    // EXCEPTION PRIVACY: the error names the row, the column and the class, never the value.
    const latin = await rejects(loadRows(c, "ICX_TXT", [[1, "ok"], [2, "secret你"]]), LoadError, /row 2, column V: LATIN9 cannot hold a character of the value/);
    assert.doesNotMatch(latin.message, /secret|你|4F60/i);
    // The ascii encoding of column_encodings (an INTEGER column): a full-width
    // digit is not ASCII and must never reach the file as a replaced byte.
    const ascii = await rejects(loadCsv(c, "ICX_TXT", csvFile("ID,V\n\uFF11,x\n")), LoadError, /row 1 \(line 2\), column ID: ASCII cannot hold a character of the value/);
    assert.doesNotMatch(ascii.message, /\uFF11|FF11/);
    await rejects(loadRows(c, "ICX_R", [[Infinity, "x"]]), LoadError, /row 1, column R: .*0\.0/);
    await rejects(loadRows(c, "ICX_R", [[1.5, "a\0b"]]), LoadError, /column N: the character U\+0000/);
    await rejects(loadRows(c, "ICX_R", [[1.5, "a\uD800b"]]), LoadError, /column N: .*lone surrogate/);
    await rejects(loadRows(c, "ICX_BIN", [[Buffer.from([1, 0, 2])]], { columns: [["B", "VARBINARY(5)"]] }), LoadError, /row 1, column B: the byte 0x00 cannot load/);
    assert.deepEqual(srv.inserts, []);
    assert.deepEqual(leftovers(), before);
  });

  it("maxErrors 0: one bad row fails the load, nothing is inserted, a new table does not stay", async () => {
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]));
    const err = await rejects(loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"], [3, "c"]]), BadRowsError, /refused 1 of 3 rows, and maxErrors is 0, so nothing is loaded: row 2 \(column T/);
    assert.deepEqual(err.badRows?.map((b) => [b.row, b.column]), [[2, "T"]]);
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), []);
    await rejects(loadRows(c, "ICX_NEW2", [[1, "1.5"], [2, "1.25"]], { columns: [["I", "INTEGER"], ["D", "NUMERIC(5,1)"]] }), BadRowsError);
    assert.equal(srv.has("ADMIN", "ICX_NEW2"), false);
    assert.deepEqual(words(srv).slice(-4), ["BEGIN", "CREATE", "INSERT", "ROLLBACK"]);
    assert.equal(c.inTransaction, false);
    assert.equal((await loadRows(c, "ICX_E", [[1, "a"], [2, "b"], [3, "c"]])).inserted, 3);
  });

  it("maxErrors 1: one bad row is left out, counted and named; MAXERRORS is maxErrors + 1", async () => {
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]));
    const res = await loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"], [3, "c"]], { maxErrors: 1 });
    assert.deepEqual([res.sent, res.inserted, res.rejected], [3, 2, 1]);
    assert.deepEqual(res.badRows.map((b) => [b.row, b.column]), [[2, "T"]]);
    assert.match(srv.inserts.at(-1) as string, /MAXERRORS 2 /);
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), [["1", "a"], ["3", "c"]]);
    assert.ok(warnings.some((w) => /1 rows rejected/.test(w)));
  });

  it("a server that ignores MAXERRORS is caught: inserted < sent fails the load and rolls it back", async () => {
    const { srv, c } = await conn((s) => {
      s.honourMaxErrors = false;
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]);
    });
    await rejects(loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"]]), BadRowsError, /inserted 1 of 2/);
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), []);
    assert.equal(words(srv).at(-1), "ROLLBACK");
  });

  it("a count above the rows sent fails and rolls back", async () => {
    const { srv, c } = await conn((s) => {
      s.extraCount = 1;
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"]]);
    });
    await rejects(loadRows(c, "ICX_E", [[1], [2]]), LoadError, /inserted 3 rows, but 2 were sent; the load is rolled back/);
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), []);
    assert.equal(words(srv).at(-1), "ROLLBACK");
  });

  it("in the caller's transaction the load never commits; rollback() removes the table", async () => {
    const { srv, c } = await conn();
    await c.begin();
    const res = await loadRows(c, "ICX_TX", [[1], [2]], { columns: ["I"] });
    assert.ok(res.inserted === 2 && res.created);
    assert.equal(words(srv).includes("COMMIT"), false);
    assert.equal(c.inTransaction, true);
    await c.rollback();
    assert.equal(srv.has("ADMIN", "ICX_TX"), false);
  });

  it("in the caller's transaction a created table does not stay: the transaction is failed after a client failure or a server error", async () => {
    const { srv, c } = await conn((s) => { s.readFile = false; });
    await c.begin();
    const err = await rejects(loadRows(c, "ICX_TX", [[1]], { columns: ["I"] }), LoadError, /did not read the client file/);
    assert.match(err.message, /INSERT ran in your open transaction, and the driver marked it failed: call rollback\(\)/);
    assert.ok(c.transactionFailed, "a failed load must fail the caller's transaction");
    assert.equal(words(srv).includes("COMMIT"), false);
    await rejects(c.commit(), TransactionRolledBackError);
    assert.equal(srv.has("ADMIN", "ICX_TX"), false);
    const b = await conn();
    await b.c.begin();
    await rejects(loadRows(b.c, "ICX_TX2", [[1, "toolong"]], { columns: [["I", "INTEGER"], ["T", "VARCHAR(1)"]] }), BadRowsError);
    assert.ok(b.c.transactionFailed);
    assert.equal(words(b.srv).at(-1), "INSERT", "no DROP in an aborted transaction");
    assert.ok(warnings.some((w) => /rollback\(\) removes the table/.test(w)));
    await b.c.rollback();
    assert.equal(b.srv.has("ADMIN", "ICX_TX2"), false);
  });

  // Review of #1114 (S1): a check of the driver that fails AFTER the server
  // inserted the rows must never let the caller commit those rows.
  it("a refused log file in the caller's transaction: commit() rolls back and no row is stored", async () => {
    const other = tmp();
    const { srv, c } = await conn((s) => {
      s.logDirOverride = other;
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]);
    });
    await c.begin();
    await rejects(loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"]], { maxErrors: 1 }), LoadError, /outside the work directory/);
    assert.ok(c.transactionFailed);
    await rejects(c.commit(), TransactionRolledBackError);
    assert.equal(words(srv).includes("COMMIT"), false, "COMMIT was sent after a failed load");
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), [], "the rows of the failed load were committed");
    assert.equal(c.inTransaction, false);
    await c.query("SELECT 1");
  });

  it("more rows dropped than maxErrors in the caller's transaction: commit() rolls back and no row is stored", async () => {
    const { srv, c } = await conn((s) => {
      s.honourMaxErrors = false;
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]);
    });
    await c.begin();
    await rejects(loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"]]), BadRowsError, /inserted 1 of 2/);
    await rejects(c.commit(), TransactionRolledBackError);
    assert.equal(words(srv).includes("COMMIT"), false);
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), []);
  });

  it("a count above the rows sent inside a transaction() block that catches the error: the block end rolls back", async () => {
    const { srv, c } = await conn((s) => {
      s.extraCount = 1;
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"]]);
    });
    await rejects(c.transaction(async (t) => {
      await rejects(loadRows(t, "ICX_E", [[1], [2]]), LoadError, /inserted 3 rows, but 2 were sent/);
    }), TransactionRolledBackError);
    assert.equal(words(srv).includes("COMMIT"), false);
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), []);
    assert.equal(c.inTransaction, false);
  });

  it("a refused exchange of the caller's own external-table statement fails the open transaction", async () => {
    // Not a load of the helper: the connection itself marks the transaction
    // failed when it refuses a part of the exchange (connection.ts).
    const root = tmp();
    const other = tmp();
    const { srv, c } = await conn((s) => {
      s.unloadInstead = path.join(other, "evil.txt");
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"]]);
    }, { localDataDir: root });
    await c.begin();
    const file = path.join(root, "in.txt");
    fs.writeFileSync(file, "1\n");
    const sql = `INSERT INTO "ADMIN"."ICX_E" ("I") SELECT * FROM EXTERNAL '${file}' ("I" INTEGER) USING (REMOTESOURCE 'odbc' MAXERRORS 1 LOGDIR '${root}')`;
    await assert.rejects(c.query(sql), /refused/);
    assert.deepEqual(fs.readdirSync(other), [], "the refused unload wrote a file");
    assert.ok(c.transactionFailed, "a refused exchange must fail the open transaction");
    await rejects(c.commit(), TransactionRolledBackError);
    assert.equal(words(srv).includes("COMMIT"), false);
  });

  it("an aborted transaction of the caller is refused before any statement", async () => {
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_A", [["I", "INTEGER"]]));
    await c.begin();
    await assert.rejects(c.query("SELECT broken"));
    const n = srv.sent.length;
    await rejects(loadRows(c, "ICX_A", [[1]]), LoadError, /transaction is aborted/);
    assert.equal(srv.sent.length, n);
  });

  it("an inserted type_rules row changes CREATE TABLE with no code change", async () => {
    const shipped = loadHooks.document;
    const docText = fs.readFileSync(shippedBulkLoadPath(), "utf8");
    const doc = parseBulkLoad(docText, "copy");
    const big = doc.type_rules.find((r) => r.template === "BIGINT");
    doc.type_rules.push({ ...(big as object), rule_order: 5, template: "INTEGER", limits: [{ stat: "min_value", min: -2147483648 }, { stat: "max_value", max: 2147483647 }] } as typeof doc.type_rules[number]);
    try {
      loadHooks.document = () => doc;
      const { srv, c } = await conn();
      await loadRows(c, "ICX_S", [[1], [2]], { columns: ["I"] });
      await loadRows(c, "ICX_B", [[1], [2 ** 40]], { columns: ["I"] });
      assert.deepEqual(srv.createdSql, ['CREATE TABLE "ADMIN"."ICX_S" ("I" INTEGER) DISTRIBUTE ON RANDOM', 'CREATE TABLE "ADMIN"."ICX_B" ("I" BIGINT) DISTRIBUTE ON RANDOM']);
    } finally {
      loadHooks.document = shipped;
    }
    const { srv, c } = await conn();
    await loadRows(c, "ICX_S", [[1]], { columns: ["I"] });
    assert.match(srv.createdSql[0], /BIGINT/);
  });

  it("a value past the BIGINT range gets NUMERIC: the limit compares exactly", async () => {
    const { srv, c } = await conn();
    await loadRows(c, "ICX_MAX", [[9223372036854775807n]], { columns: ["I"] });
    await loadRows(c, "ICX_PAST", [[9223372036854775808n]], { columns: ["I"] });
    assert.deepEqual(srv.createdSql, ['CREATE TABLE "ADMIN"."ICX_MAX" ("I" BIGINT) DISTRIBUTE ON RANDOM', 'CREATE TABLE "ADMIN"."ICX_PAST" ("I" NUMERIC(19,0)) DISTRIBUTE ON RANDOM']);
  });

  it("a float goes positional into NUMERIC and shortest into DOUBLE; a kind conflict in loadRows is an error", async () => {
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_N", [["N", "NUMERIC(20,10)"], ["D", "DOUBLE PRECISION"]]));
    await loadRows(c, "ICX_N", [[1e-7, 1e-7], [1.5e3, -Infinity]]);
    assert.equal(srv.files[0].toString("latin1"), "0.0000001|1e-7\n1500|-inf\n");
    await rejects(loadRows(c, "ICX_N", [[NaN, 1]]), LoadError, /row 1, column N: NaN or infinity cannot load into a NUMERIC column/);
    await rejects(loadRows(c, "ICX_K", [[1], ["a"]], { columns: ["I"] }), LoadError, /column I holds integer and text values; give its type in columns/);
  });

  it("bad arguments and row shapes are refused before any write", async () => {
    const { srv, c } = await conn((s) => {
      s.addTable("ADMIN", "ICX_A", [["I", "INTEGER"]]);
      s.addTable("ADMIN", "ICX_V", [["I", "INTEGER"]], "VIEW");
    });
    const cases: [() => Promise<unknown>, new (...a: never[]) => Error][] = [
      [() => loadRows(c, "ICX_A", [{ I: 1, X: 2 }]), LoadError],
      [() => loadRows(c, "ICX_A", [{ I: 1 }, { I: 2, X: 3 }]), LoadError], // a later extra key would be a dropped value
      [() => loadRows(c, "ICX_A", [{ I: 1 }, { J: 2 }]), LoadError],
      [() => loadRows(c, "ICX_A", [[1, 2]]), LoadError],
      [() => loadRows(c, "ICX_A", [[1]], { maxErrors: -1 }), LoadError],
      [() => loadRows(c, "ICX_A", [[1]], { maxErrors: 1.5 }), LoadError],
      [() => loadRows(c, "ICX_A", [[1]], { create: "always" as never }), LoadError],
      [() => loadRows(c, "ICX_A", [[1]], { columns: ["NOPE"] }), LoadError],
      [() => loadRows(c, "ICX_V", [[1]]), LoadError],
      [() => loadRows(c, "ICX_N", [[1]]), LoadError],
      [() => loadRows(c, "ICX_N", [[1]], { columns: [["I", "INT); DROP TABLE X; --"]] }), LoadError],
      [() => loadRows(c, "ICX_A", [[new Date()]]), LoadError],
      [() => loadRows(c, "ICX_A", [[undefined]]), LoadError],
      [() => loadRows(c, "ICX_A", [[new Map()]]), LoadError],
      [() => loadRows(c, "ICX_A", "abc" as never), LoadError],
      [() => loadRows(c, "ICX_A", [{ I: 1 }, [2]] as never), LoadError],
      [() => loadRows(c, "ICX_N", [[1]], { columns: ["I"], create: "never" }), CatalogNotFoundError],
    ];
    for (const [p, cls] of cases) await rejects(p(), cls);
    assert.deepEqual(srv.inserts, []);
    assert.deepEqual(srv.createdSql, []);
    const res = await loadRows(c, "ICX_A", [{ I: 5 }]);
    assert.equal(res.inserted, 1);
    assert.deepEqual(srv.data("ADMIN", "ICX_A"), [["5"]]);
  });

  it("an empty load that must create a table refuses a column with no type; with every type given it creates the table", async () => {
    const { srv, c } = await conn();
    const err = await rejects(loadRows(c, "ICX_EMPTY", [], { columns: ["A", ["B", "INTEGER"]] }), LoadError, /no row, so column A has no value/);
    assert.doesNotMatch(err.message.split("column")[1], /\bB\b/);
    assert.equal(srv.has("ADMIN", "ICX_EMPTY"), false);
    const res = await loadRows(c, "ICX_EMPTY", [], { columns: [["A", "NVARCHAR(5)"], ["B", "INTEGER"]] });
    assert.deepEqual([res.created, res.sent, res.inserted], [true, 0, 0]);
    assert.deepEqual(srv.inserts, [], "a 0-row load sends no INSERT");
    const nulls = await loadRows(c, "ICX_NULLS", [[null]], { columns: ["A"] });
    assert.ok(nulls.created && nulls.inserted === 1);
    assert.match(srv.createdSql.at(-1) as string, /"A" NVARCHAR\(1\)/);
  });

  it("JSON, JSONB and JSONPATH values go as UTF-8 (a data row of the file)", async () => {
    const { srv, c } = await conn((s) => ["JSON", "JSONB", "JSONPATH"].forEach((t) => s.addTable("ADMIN", "ICX_" + t, [["ID", "INTEGER"], ["J", t]])));
    const vals = ['{"a":"é€"}', '{"a":"你好"}', '{"a":"😀"}', '{"a":"x\\\\y|z"}'];
    for (const t of ["JSON", "JSONB", "JSONPATH"]) {
      const res = await loadRows(c, "ICX_" + t, vals.map((v, k) => [k, v]));
      assert.equal(res.inserted, vals.length);
      assert.deepEqual(srv.data("ADMIN", "ICX_" + t).map((r) => r[1]), vals);
      assert.ok((srv.files.at(-1) as Buffer).includes(Buffer.from("€", "utf8")));
    }
    assert.ok(loadHooks.document().column_encodings.some((r) => r.is_active && r.encoding === "utf-8" && new RegExp(r.format_type_pattern).test("JSONB")));
  });

  it("valueKind is the only list of types", () => {
    assert.deepEqual([1, 2 ** 60, 1.5, 1n, true, "a", Buffer.alloc(1), { a: 1 }, [1], null].map(valueKind),
      ["integer", "float", "float", "integer", "boolean", "text", "bytes", "text", "text", null]);
  });

  it("a failed removal of the temporary directory is a warning", async () => {
    const { c } = await conn((s) => s.addTable("ADMIN", "ICX_A", [["I", "INTEGER"]]));
    const rm = loadHooks.removeDir;
    let dir = "";
    loadHooks.removeDir = (p) => {
      dir = p;
      throw new Error("EBUSY test");
    };
    try {
      assert.equal((await loadRows(c, "ICX_A", [[1]])).inserted, 1);
    } finally {
      loadHooks.removeDir = rm;
      if (dir) rm(dir);
    }
    assert.ok(warnings.some((w) => /cannot remove the temporary directory .*EBUSY test/.test(w)), warnings.join("\n"));
  });
});

// ---- names (contract 5.1 and 7.2) ------------------------------------------------------------

describe("B2: load names", () => {
  // Review of #1114 (N2): SQL ignores the blanks around a name, so the
  // catalog and the load drop them before the fold; a quoted name keeps the
  // blanks inside its quotes.
  it("the blanks around a name are dropped before the fold: a CSV header \"id, name\" gives ID and NAME", async () => {
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_Q", [["a b", "INTEGER"]]));
    const cat = new Catalog(c);
    assert.equal(await cat.resolveName(" id "), "ID");
    assert.equal(await cat.resolveName('\t"a b" \r\n'), "a b");
    assert.equal(await cat.resolveName("\u00a0x"), "\u00a0X", "U+00A0 is no SQL blank");
    const res = await loadCsv(c, "icx_blank", csvFile("id, name\n1,a\n"));
    assert.ok(res.created && res.inserted === 1);
    assert.match(srv.createdSql.at(-1) as string, /^CREATE TABLE "ADMIN"."ICX_BLANK" \("ID" BIGINT, "NAME" NVARCHAR\(1\)\)/);
    assert.equal((await loadRows(c, ' "ICX_Q" ', [[1]], { columns: [' "a b"'] })).inserted, 1, "a quoted name with blanks around it is a quoted name");
    await rejects(loadRows(c, "  ", [[1]]), LoadError, /must be a non-empty name/);
  });

  it("a plain name folds to identifier_case, a quoted name keeps its case, \"\" is a quote; identifier_case is read once", async () => {
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_T", [["ID", "INTEGER"], ["NAME", "VARCHAR(10)"]]));
    let res = await loadRows(c, "icx_t", [[1, "a"]], { columns: ["id", "name"], schema: "admin" });
    assert.ok(!res.created && res.inserted === 1);
    assert.equal(res.table, '"ADMIN"."ICX_T"');
    assert.equal(srv.has("ADMIN", "icx_t"), false);
    await loadRows(c, "Icx_T", [{ id: 2, Name: "b" }]);
    const d = tmp();
    fs.writeFileSync(path.join(d, "t.csv"), "id,name\n3,c\n");
    assert.equal((await loadCsv(c, "icx_t", path.join(d, "t.csv"))).inserted, 1);
    assert.deepEqual(srv.data("ADMIN", "ICX_T"), [["1", "a"], ["2", "b"], ["3", "c"]]);
    res = await loadRows(c, '"icx_t"', [[4]], { columns: ['"id"'] });
    assert.ok(res.created && srv.has("ADMIN", "icx_t"));
    res = await loadRows(c, '"we""ird"', [[5]], { columns: ["A"] });
    assert.ok(srv.has("ADMIN", 'we"ird'));
    assert.equal(res.table, '"ADMIN"."we""ird"');
    assert.equal(srv.sent.filter((q) => q === "SELECT identifier_case").length, 1);
    await new Catalog(c).identifierCase();
    assert.equal(srv.sent.filter((q) => q === "SELECT identifier_case").length, 1, "the catalog and the load share one read");
  });

  it("a LOWERCASE server folds to lower case; an unknown identifier_case is a CatalogError before any CREATE, INSERT or BEGIN", async () => {
    const lower = await conn((s) => { s.identifierCase = "LOWERCASE"; });
    const res = await loadRows(lower.c, "Mixed", [[1]], { columns: ["Id"] });
    assert.ok(res.created && lower.srv.has("ADMIN", "mixed"));
    assert.match(lower.srv.createdSql[0], /\("id" BIGINT\)/);
    const odd = await conn((s) => { s.identifierCase = "MIXEDCASE"; });
    await rejects(loadRows(odd.c, "t", [[1]], { columns: ["A"] }), CatalogError, /MIXEDCASE/);
    assert.deepEqual(changes(odd.srv), []);
  });

  it("the load folds with the catalog function: icx_load_straße loads ICX_LOAD_STRAßE, never ICX_LOAD_STRASSE", async () => {
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_LOAD_STRAßE", [["ID", "INTEGER"]]));
    const res = await loadRows(c, "icx_load_straße", [[1]], { columns: ["id"] });
    assert.ok(!res.created && res.inserted === 1);
    assert.equal(res.table, '"ADMIN"."ICX_LOAD_STRAßE"');
    assert.equal(srv.has("ADMIN", "ICX_LOAD_STRASSE"), false);
  });

  it("ONE parser: the load reads every name through Catalog.resolveName (the result changes when it changes)", async () => {
    const real = Catalog.prototype.resolveName;
    const seen: string[] = [];
    Catalog.prototype.resolveName = async function (name: string): Promise<string> {
      seen.push(name);
      return "FROM_CATALOG_" + seen.length;
    };
    try {
      const { srv, c } = await conn();
      const res = await loadRows(c, '"we""ird"', [[1]], { columns: ["a"], schema: "s1" });
      assert.equal(res.table, '"FROM_CATALOG_2"."FROM_CATALOG_1"');
      assert.deepEqual(seen, ['"we""ird"', "s1", "a"]);
      assert.match(srv.createdSql[0], /\("FROM_CATALOG_3" BIGINT\)/);
    } finally {
      Catalog.prototype.resolveName = real;
    }
  });

  it("the four refusals (\"\", a\"b, a lone quote, a plain dotted name) of a table, a schema and a column: no statement is sent", async () => {
    const { srv, c } = await conn();
    const n = srv.sent.length;
    for (const bad of ['""', 'abc"', 'a"b', '"abc', '"a"b"', "sales.orders"]) {
      await rejects(loadRows(c, bad, [[1]], { columns: ["A"] }), LoadError, /name/);
      await rejects(loadRows(c, "ICX_T", [[1]], { columns: ["A"], schema: bad }), LoadError, /name/);
      await rejects(loadRows(c, "ICX_T", [[1]], { columns: [bad] }), LoadError, /name/);
      await rejects(loadRows(c, "ICX_T", [{ [bad]: 1 }]), LoadError, /name/);
    }
    assert.deepEqual(srv.sent.slice(n), [], "no statement, also no catalog read");
    const err = await rejects(loadRows(c, "sales.orders", [[1]], { columns: ["A"] }), LoadError);
    assert.match(err.message, /must not hold a '\.'; pass the schema/);
    // A quoted dotted name is allowed: it is one name.
    const res = await loadRows(c, '"sales.orders"', [[1]], { columns: ["A"] });
    assert.equal(res.table, '"ADMIN"."sales.orders"');
  });

  it("two names that are one column are refused before any file: a,a or a and A, new or existing table", async () => {
    const before = leftovers();
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_D", [["A", "INTEGER"], ["B", "INTEGER"]]));
    const d = tmp();
    fs.writeFileSync(path.join(d, "d.csv"), "a,a\n1,2\n");
    await rejects(loadCsv(c, "icx_d", path.join(d, "d.csv")), LoadError, /given twice/);
    await rejects(loadCsv(c, "icx_new", path.join(d, "d.csv")), LoadError, /given twice/);
    for (const cols of [["a", "A"], ["a", "a"], ["A", "a"]]) {
      for (const t of ["icx_d", "icx_new_d"]) await rejects(loadRows(c, t, [[1, 2]], { columns: cols }), LoadError);
    }
    assert.deepEqual(changes(srv), []);
    assert.deepEqual(leftovers(), before, "a temporary file was written");
  });
});

// ---- the file guard ------------------------------------------------------------------------------

describe("B2: the load guard", () => {
  it("the server may read the helper's own file and no other (localDataDir set or not)", async () => {
    const root = path.join(tmp(), "root");
    fs.mkdirSync(root);
    const other = path.join(root, "other.txt");
    fs.writeFileSync(other, "DUMMY-SECRET-123\n");
    for (const localDataDir of [root, undefined]) {
      const { srv, c } = await conn((s) => {
        s.addTable("ADMIN", "ICX_G", [["T", "NVARCHAR(30)"]]);
        s.askPath = other;
      }, localDataDir === undefined ? {} : { localDataDir });
      await rejects(loadRows(c, "ICX_G", [["x"]]), LoadError, /external-table path refused: the load helper sent the file/);
      assert.deepEqual(srv.files, [], "the driver served a file");
      assert.deepEqual(srv.ends, ["error"], "the driver sent the ERROR frame");
      assert.deepEqual(srv.data("ADMIN", "ICX_G"), []);
      assert.equal(c.inTransaction, false);
      assert.equal((await c.query("SELECT 1")).command, "SELECT 1", "the connection stays usable");
    }
    const { c } = await conn((s) => s.addTable("ADMIN", "ICX_G", [["T", "NVARCHAR(30)"]]), { localDataDir: root });
    assert.equal((await loadRows(c, "ICX_G", [["y"]])).inserted, 1);
    assert.deepEqual(fs.readdirSync(root), ["other.txt"], "the work directory inside localDataDir is removed");
  });

  it("a log file outside the work directory is refused, nothing is written there, and the load rolls back", async () => {
    const other = tmp();
    const { srv, c } = await conn((s) => {
      s.logDirOverride = other;
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]);
    });
    await rejects(loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"]], { maxErrors: 1 }), LoadError, /outside the work directory/);
    assert.deepEqual(fs.readdirSync(other), []);
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), [], "the load kept rows");
    assert.equal(words(srv).at(-1), "ROLLBACK");
  });

  it("a relative log name that leaves the work directory is refused", async () => {
    const root = tmp();
    const { srv, c } = await conn((s) => {
      s.logName = "../T";
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]);
    }, { localDataDir: root });
    await rejects(loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"]], { maxErrors: 1 }), LoadError, /T\.nzlog.*outside the work directory/);
    assert.deepEqual(fs.readdirSync(root), [], "a log file outside the work directory, or a work directory, is left");
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), []);
  });

  it("an unload during the load is refused, and no file is created", async () => {
    const target = path.join(tmp(), "unload.txt");
    const { srv, c } = await conn((s) => {
      s.unloadInstead = target;
      s.addTable("ADMIN", "ICX_U", [["I", "INTEGER"]]);
    });
    await rejects(loadRows(c, "ICX_U", [[1]]), LoadError, /unload refused/);
    assert.equal(fs.existsSync(target), false, "the unload wrote a file");
    assert.equal(words(srv).at(-1), "ROLLBACK");
    assert.equal((await c.query("SELECT 1")).command, "SELECT 1");
  });

  it("a server that did not read the file: the message says where the rows are", async () => {
    const { c } = await conn((s) => {
      s.readFile = false;
      s.addTable("ADMIN", "ICX_NS", [["I", "INTEGER"]]);
    });
    const own = await rejects(loadRows(c, "ICX_NS", [[1]]), LoadError, /did not read the client file of the load; the load is rolled back/);
    assert.doesNotMatch(own.message, /nothing is loaded/);
  });

  it("the executeBatch bulk path serves only its own file too", async () => {
    const secret = path.join(tmp(), "secret.txt");
    fs.writeFileSync(secret, "DUMMY-SECRET-1110\n");
    const sql: string[] = [];
    let end = "";
    let data: Buffer = Buffer.alloc(0);
    const f = await new FakeNps({
      onQuery: async (q, s) => {
        sql.push(q);
        if (/^(BEGIN|COMMIT|ROLLBACK)$/.test(q)) return void s.write(Buffer.concat([C(q), Z()]));
        if (q === "SELECT * FROM icx_b LIMIT 0") return void s.write(Buffer.concat([T([{ name: "I", oid: 23 }]), C("SELECT 0"), Z()]));
        if (q.includes("EXTERNAL")) {
          s.write(l(secret));
          s.write(i32(0, 65536));
          const got = await readLoad(s);
          end = got.end;
          data = got.data;
          return void s.write(Buffer.concat([E("ERROR:  the client refused the load file"), Z()]));
        }
        s.write(Buffer.concat([C("INSERT 0 1"), Z()]));
      },
    }).start();
    const c = await connect({ ...target(f), logger: log });
    try {
      await rejects(c.executeBatch("INSERT INTO icx_b VALUES (?)", Array.from({ length: 25 }, (_, k) => [k])), SmartWireError, /external-table load was refused/);
      assert.equal(end, "error");
      assert.equal(data.length, 0, "the driver sent bytes of the other file");
      assert.equal(sql.at(-1), "ROLLBACK");
      assert.equal(sql.filter((q) => q.startsWith("INSERT INTO icx_b VALUES")).length, 0, "no run as statements after a refusal");
    } finally {
      await c.close();
      await f.stop();
    }
  });

  // WINDOWS CONTAINMENT (review of #1126): path.win32.resolve reads "\\?\C:"
  // as a server and share, so ".." climbs over the drive. The prefix goes
  // before the resolve and again after it.
  it("normalPath strips the \\\\?\\ prefix before and after the resolve, so '..' cannot leave the root", () => {
    const w = path.win32;
    assert.equal(normalPath("\\\\?\\C:\\data\\..\\..\\Windows\\x", w), "C:\\Windows\\x");
    assert.equal(inside("C:\\data", normalPath("\\\\?\\C:\\data\\..\\..\\Windows\\x", w)), false);
    assert.equal(normalPath("\\\\?\\C:\\data\\sub\\..\\x", w), "C:\\data\\x");
    assert.equal(normalPath("\\\\?\\UNC\\srv\\share\\d\\..\\x", w), "\\\\srv\\share\\x");
    assert.equal(normalPath("/tmp/a/../b", path.posix), "/tmp/b");
  });

  it("a localDataDir with a \\\\?\\ prefix is normalised: the load runs inside it, and the SQL has no prefix", async () => {
    const root = tmp();
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_G", [["T", "NVARCHAR(30)"]]), { localDataDir: "\\\\?\\" + root });
    assert.equal((await loadRows(c, "ICX_G", [["y"]])).inserted, 1);
    // The driver names the work directory by the canonical path that the disk
    // stores (on Windows the long name, never an 8.3 short name).
    const workBase = path.join(fs.realpathSync.native(root), "smartwire-load-");
    assert.ok(srv.inserts[0].includes(`EXTERNAL '${workBase}`), srv.inserts[0]);
    assert.equal(srv.inserts[0].includes("\\\\?\\"), false);
  });

  // LOCAL_DATA_DIR LOGS OFF LINUX (review of jdbc #1117): Windows and macOS
  // have no /proc path of a descriptor, and Windows has no O_NOFOLLOW. The
  // .nzlog of a load inside localDataDir must still be written there.
  it("with localDataDir and no Linux open helpers, the bad-rows error still names the bad row", async () => {
    const saved = { noFollow: extHooks.noFollow, fdPath: extHooks.fdPath };
    let opened = 0;
    extHooks.noFollow = (): number => 0;
    extHooks.fdPath = (): string | undefined => { opened++; return undefined; };
    try {
      const root = tmp();
      const { c } = await conn((s) => s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]), { localDataDir: root });
      const err = await rejects(loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"]]), BadRowsError, /row 2 \(column T, VARCHAR\(1\)\)/);
      assert.equal(err.badRows?.length, 1);
      assert.ok(opened > 0, "the test did not run the non-Linux branch");
      assert.deepEqual(fs.readdirSync(root), []);
    } finally {
      Object.assign(extHooks, saved);
    }
  });

  it("sqlPath drops the Windows verbatim prefix; guardPath gives it no prefix", () => {
    assert.equal(sqlPath("\\\\?\\C:\\Users\\a\\smartwire-load-x"), "C:\\Users\\a\\smartwire-load-x");
    assert.equal(sqlPath("\\\\?\\UNC\\srv\\share\\d"), "\\\\srv\\share\\d");
    assert.equal(sqlPath("/tmp/x"), "/tmp/x");
    assert.equal(guardPath(os.tmpdir()), fs.realpathSync.native(os.tmpdir()).replace(/^\\\\\?\\/, ""));
  });
});

// ---- the end of a failed load -----------------------------------------------------------------------

describe("B2: the metadata reads of the load", () => {
  // Review of #1114 (N5): the version, identifier_case, current schema and
  // columns reads stop with the timeout and the signal of the load.
  async function slowRead(slow: string): Promise<{ f: FakeNps; c: Connection; sent: string[] }> {
    let waiting: FakeSession | undefined;
    const sent: string[] = [];
    const f = new FakeNps({
      onQuery: (sql, s) => {
        sent.push(sql);
        if (sql.startsWith(slow)) { waiting = s; return; }
        const r = catalogReads(sql);
        if (r !== undefined) return s.write(r);
        s.write(Buffer.concat([E(`ERROR:  fake: unknown statement ${sql}`), Z()]));
      },
    });
    f.onCancel = () => {
      const s = waiting;
      waiting = undefined;
      if (s !== undefined) setTimeout(() => s.write(Buffer.concat([E("ERROR:  Query was cancelled."), Z()])), 20);
    };
    await f.start();
    const c = await connect({ ...target(f), logger: log });
    return { f, c, sent };
  }

  for (const slow of ["SELECT version()", "SELECT identifier_case"]) {
    it(`a timeout stops the read "${slow}"; nothing more is sent and the connection stays usable`, async () => {
      const { f, c, sent } = await slowRead(slow);
      try {
        const t0 = Date.now();
        const err = await rejects(loadRows(c, "ICX_T", [[1]], { columns: ["I"], timeout: 100 }), SmartWireError);
        assert.equal(err.sqlstate, "57014");
        assert.ok(Date.now() - t0 < 5000);
        assert.equal(f.cancels.length, 1, "no cancel request: the read ignored the timeout");
        assert.equal(sent.some((q) => /^(CREATE|INSERT|BEGIN)/.test(q)), false);
        assert.equal(c.isClosed, false);
      } finally {
        await c.close();
        await f.stop();
      }
    });
  }

  it("an AbortSignal stops the current schema read", async () => {
    const { f, c, sent } = await slowRead("SELECT CURRENT_SCHEMA");
    try {
      const ac = new AbortController();
      setTimeout(() => ac.abort(), 50);
      const err = await rejects(loadRows(c, "ICX_T", [[1]], { columns: ["I"], signal: ac.signal }), SmartWireError);
      assert.equal(err.sqlstate, "57014");
      assert.equal(f.cancels.length, 1);
      assert.equal(sent.some((q) => /^(CREATE|INSERT|BEGIN)/.test(q)), false);
    } finally {
      await c.close();
      await f.stop();
    }
  });
});

describe("B2: the end of a failed load", () => {
  // LOG PRIVACY rule and contract 7.2 rule 6 (review of #1114, N3): the
  // counts go to info; a warning names the row, the column and the class of
  // the reason only; the full reason (it quotes the field) goes to debug and
  // to badRows.
  it("the counts go to info, and no warning, info line or error text holds a field value", async () => {
    const lines: Record<"warn" | "info" | "debug", string[]> = { warn: [], info: [], debug: [] };
    const logger = { warn: (m: string): void => { lines.warn.push(m); }, info: (m: string): void => { lines.info.push(m); }, debug: (m: string): void => { lines.debug.push(m); } };
    const { c } = await conn((s) => s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]), { logger });
    const res = await loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"]], { maxErrors: 1 });
    assert.equal(res.rejected, 1);
    assert.match(res.badRows[0].reason, /"x"\[\|\]$/, "badRows keeps the full reason of the server");
    assert.ok(lines.info.some((m) => /"ADMIN"."ICX_E": 2 rows sent, 1 inserted, 1 rejected$/.test(m)), JSON.stringify(lines.info));
    const warn = lines.warn.find((m) => /rows rejected/.test(m)) as string;
    assert.match(warn, /row 2 \(column T, VARCHAR\(1\)\): value too long; the full reasons are in badRows$/);
    for (const m of [...lines.warn, ...lines.info]) assert.doesNotMatch(m, /"x"|\[\|\]|toolong/, `a value in a log line: ${m}`);
    assert.ok(lines.debug.some((m) => /"x"\[\|\]/.test(m)), "the full reason goes to debug");
    const err = await rejects(loadRows(c, "ICX_E", [[1, "toolong"]]), BadRowsError);
    assert.doesNotMatch(err.message, /"x"|\[\|\]/);
    assert.match(err.badRows?.[0].reason ?? "", /"x"\[\|\]$/);
  });

  it("without info in the logger the counts go to debug", async () => {
    const debug: string[] = [];
    const { c } = await conn((s) => s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"]]), { logger: { warn: (): void => undefined, debug: (m: string): void => { debug.push(m); } } });
    await loadRows(c, "ICX_E", [[1]]);
    assert.ok(debug.some((m) => /1 rows sent, 1 inserted, 0 rejected$/.test(m)));
  });

  it("parser abort: 'x', 'e', 'E', 'Z' is read to the end; the error is the bad-rows error; the connection stays usable", async () => {
    const { srv, c } = await conn((s) => {
      s.parserAbort = true;
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]);
    });
    const err = await rejects(loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"]]), BadRowsError, /refused 1 of 2 rows/);
    assert.equal(err.badRows?.[0].row, 2);
    assert.equal(c.isClosed, false);
    assert.equal((await c.query("SELECT 1")).command, "SELECT 1");
    assert.equal(srv.fake.cancels.length, 0);
    assert.equal(srv.fake.sessions[0].closed, false, "the socket stays open (a close mid-answer restarts NPS 7.2)");
  });

  it("parser abort on the wire alone: 'x', 'e', 'E', 'Z' gives the server error and keeps the session", async () => {
    const dir = tmp();
    const f = await new FakeNps({
      onQuery: async (q, s) => {
        if (q === "SELECT 1") return void s.write(Buffer.concat([C("SELECT 1"), Z()]));
        const file = path.join(dir, "in.dat");
        s.write(l(file));
        s.write(i32(0, 4096));
        await readLoad(s);
        s.write(Buffer.concat([x(), e(dir, "T", 1, Buffer.from("Found bad records\n1: 1(1) [1, INTEGER] bad\n")), E("ERROR:  External Table : count of bad input rows reached maxerrors limit"), Z()]));
      },
    }).start();
    fs.writeFileSync(path.join(dir, "in.dat"), "x\n");
    const c = await connect({ ...target(f), logger: log });
    try {
      await assert.rejects(c.query(`INSERT INTO T SELECT * FROM EXTERNAL '${path.join(dir, "in.dat")}' USING (REMOTESOURCE 'odbc')`), /reached maxerrors limit/);
      assert.equal((await c.query("SELECT 1")).command, "SELECT 1");
      assert.equal(f.sessions[0].closed, false);
    } finally {
      await c.close();
      await f.stop();
    }
  });

  it("error code: one logged bad row, maxErrors 5, and a cancel: the caller sees 57014 with the bad row, not the bad-rows error", async () => {
    const ac = new AbortController();
    const { srv, c } = await conn((s) => {
      s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]);
      s.afterLog = async (sess) => {
        await new Promise<void>((resolve) => {
          s.fake.onCancel = resolve;
          ac.abort();
        });
        sess.write(Buffer.concat([E("ERROR:  Query was cancelled."), Z()]));
        return true;
      };
    });
    const err = await rejects(loadRows(c, "ICX_E", [[1, "a"], [2, "toolong"]], { maxErrors: 5, signal: ac.signal }), SmartWireError);
    assert.equal(err instanceof BadRowsError, false, err.message);
    assert.equal((err as SmartWireError).sqlstate, "57014");
    assert.deepEqual((err as SmartWireError).badRows?.map((b) => b.row), [2]);
    assert.deepEqual(srv.data("ADMIN", "ICX_E"), []);
    assert.equal(c.inTransaction, false);
  });

  it("cancel cleanup: a cancel mid-INSERT, then a log frame and the error: the drain reads to 'Z', the log goes into the work directory, which is removed after", async () => {
    const before = leftovers();
    const ac = new AbortController();
    let workSeen = "";
    let logWritten = false;
    const { srv, c } = await conn((s) => {
      s.addTable("ADMIN", "ICX_C", [["I", "INTEGER"]]);
      s.afterFile = async (sess, logDir) => {
        workSeen = logDir;
        await new Promise<void>((resolve) => {
          s.fake.onCancel = resolve;
          ac.abort();
        });
        // The work directory must still be there while the server sends its log.
        const ok = fs.existsSync(logDir);
        sess.write(e(logDir, "T.ADMIN.DB1", 1, Buffer.from("cancelled\n")));
        sess.write(Buffer.concat([E("ERROR:  Query was cancelled."), Z()]));
        logWritten = ok;
        return true;
      };
    });
    const err = await rejects(loadRows(c, "ICX_C", [[1], [2]], { signal: ac.signal }), SmartWireError);
    assert.equal((err as SmartWireError).sqlstate, "57014");
    assert.ok(logWritten, "the work directory was gone before the drain ended");
    assert.equal(c.isClosed, false);
    assert.equal(srv.fake.sessions[0].closed, false);
    assert.equal((await c.query("SELECT 1")).command, "SELECT 1");
    assert.equal(fs.existsSync(workSeen), false);
    assert.deepEqual(leftovers(), before);
    assert.deepEqual(srv.data("ADMIN", "ICX_C"), []);
  });

  it("cancel cleanup: a log file that cannot be opened goes to no file with a WARNING; the read goes on to 'Z'", async () => {
    const saved = { ...timing };
    const ac = new AbortController();
    const { srv, c } = await conn((s) => {
      s.addTable("ADMIN", "ICX_C", [["I", "INTEGER"]]);
      s.afterFile = async (sess, logDir) => {
        await new Promise<void>((resolve) => {
          s.fake.onCancel = resolve;
          ac.abort();
        });
        // The directory is gone (a disk or permission problem): the open of the log fails.
        fs.rmSync(logDir, { recursive: true, force: true });
        sess.write(e(logDir, "T.ADMIN.DB1", 1, Buffer.from("cancelled\n")));
        sess.write(Buffer.concat([E("ERROR:  Query was cancelled."), Z()]));
        return true;
      };
    });
    try {
      const err = await rejects(loadRows(c, "ICX_C", [[1], [2]], { signal: ac.signal }), SmartWireError);
      assert.equal((err as SmartWireError).sqlstate, "57014", err.message);
      assert.ok(warnings.some((w) => /external-table log file .* was not written/.test(w)), warnings.join("\n"));
      assert.equal(c.isClosed, false);
      assert.equal(srv.fake.sessions[0].closed, false);
      assert.equal((await c.query("SELECT 1")).command, "SELECT 1");
    } finally {
      Object.assign(timing, saved);
    }
  });

  it("error code: logged bad rows above maxErrors give the bad-rows error", async () => {
    const { c } = await conn((s) => s.addTable("ADMIN", "ICX_E", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]));
    await rejects(loadRows(c, "ICX_E", [[1, "xx"], [2, "yy"], [3, "a"]], { maxErrors: 1 }), BadRowsError, /refused 2 of 3 rows, and maxErrors is 1/);
  });
});

// ---- loadCsv --------------------------------------------------------------------------------------------

describe("B2: loadCsv", () => {
  // SPARSE CSV LINE MAP (review of jdbc #1117): one entry for each change of
  // the line offset, never one for each record.
  it("the line map keeps one entry for each offset change, not one for each record", () => {
    const m = new LineMap();
    let line = 2; // line 1 is the header
    for (let r = 1; r <= 100000; r++) {
      if (r === 50001) line += 1; // an empty line before record 50001
      m.add(r, line);
      line += r === 70000 ? 3 : 1; // record 70000 holds two quoted line breaks
    }
    assert.equal(m.entries, 3, "the map grows with the records");
    assert.deepEqual([m.line(1), m.line(50000), m.line(50001), m.line(70000), m.line(70001), m.line(100000)],
      [2, 50001, 50003, 70002, 70005, 100004]);
    assert.equal(m.line(0), undefined);
    assert.equal(m.line(100001), undefined);
  });

  it("header, quotes, NULL and '', CR LF, BOM, an empty line; every row decides the type", async () => {
    const d = tmp();
    const file = path.join(d, "in.csv");
    fs.writeFileSync(file, "\uFEFFID,CODE,AMOUNT,NOTE,WHEN\r\n" +
      '1,00123,1.50,"a, ""quoted""\nline",2024-01-02 03:04:05\r\n' +
      "2,77,-12.5,,2024-02-29 00:00:00\r\n" +
      "\r\n" +
      '3,78,0.25,"",2024-13-45 00:00:00\r\n');
    const { srv, c } = await conn();
    const res = await loadCsv(c, "ICX_CSV", file);
    assert.deepEqual([res.sent, res.inserted, res.created], [3, 3, true]);
    // CODE: 00123 has a leading zero, so the column is text. WHEN: the LAST
    // row is no valid timestamp, so the column is text: every row counts.
    assert.deepEqual(srv.createdSql, ['CREATE TABLE "ADMIN"."ICX_CSV" ("ID" BIGINT, "CODE" NVARCHAR(5), "AMOUNT" NUMERIC(4,2), ' +
      '"NOTE" NVARCHAR(16), "WHEN" NVARCHAR(19)) DISTRIBUTE ON RANDOM']);
    const got = srv.data("ADMIN", "ICX_CSV");
    assert.deepEqual(got[0], ["1", "00123", "1.50", 'a, "quoted"\nline', "2024-01-02 03:04:05"]);
    assert.equal(got[1][3], null);
    assert.equal(got[2][3], "");
  });

  it("a bad row names its CSV line; maxErrors counts it; width, quote and UTF-8 errors raise; header false with columns", async () => {
    const d = tmp();
    const w = (name: string, body: string | Buffer): string => {
      fs.writeFileSync(path.join(d, name), body);
      return path.join(d, name);
    };
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_C", [["I", "INTEGER"], ["T", "VARCHAR(1)"]]));
    const file = w("a.csv", "I,T\n1,a\n2,toolong\n3,c\n");
    const err = await rejects(loadCsv(c, "ICX_C", file), BadRowsError, /row 2 line 3/);
    assert.deepEqual([err.badRows?.[0].line, err.badRows?.[0].row], [3, 2]);
    const res = await loadCsv(c, "ICX_C", file, { maxErrors: 1 });
    assert.deepEqual([res.inserted, res.rejected], [2, 1]);
    await rejects(loadCsv(c, "ICX_C", w("b.csv", "I,T\n1\n")), LoadError, /line 2 has 1 fields/);
    await rejects(loadCsv(c, "ICX_C", w("c.csv", 'I,T\n1,"open\n')), LoadError, /starts on line 2 has no closing quote/);
    await rejects(loadCsv(c, "ICX_C", w("d.csv", Buffer.from("I,T\n1,\xff\n", "latin1"))), LoadError, /is not utf-8/);
    await rejects(loadCsv(c, "ICX_C", w("e.csv", 'I,T\n1,"a"b\n')), LoadError, /line 2: a character other than the delimiter or a line end follows a closing quote$/);
    await rejects(loadCsv(c, "ICX_C", w("f.csv", "")), LoadError, /no header line/);
    await rejects(loadCsv(c, "ICX_C", path.join(d, "missing.csv")), LoadError, /cannot open/);
    await rejects(loadCsv(c, "ICX_C", file, { delimiter: '"' }), LoadError, /must differ/);
    await rejects(loadCsv(c, "ICX_C", file, { delimiter: "\n" }), LoadError, /one character/);
    const n = (await loadCsv(c, "ICX_C", w("g.csv", "9;z\r\n"), { header: false, delimiter: ";", columns: ["I", "T"] })).inserted;
    assert.equal(n, 1);
    assert.ok(srv.data("ADMIN", "ICX_C").some((r) => r[0] === "9" && r[1] === "z"));
  });

  it("an empty CSV (header only) that must create a table refuses; a line count spans quoted line ends", async () => {
    const d = tmp();
    fs.writeFileSync(path.join(d, "e.csv"), "A,B\n");
    const { srv, c } = await conn((s) => s.addTable("ADMIN", "ICX_L", [["A", "INTEGER"], ["B", "VARCHAR(2)"]]));
    await rejects(loadCsv(c, "ICX_EMPTY", path.join(d, "e.csv")), LoadError, /column A/);
    assert.deepEqual(srv.createdSql, []);
    fs.writeFileSync(path.join(d, "q.csv"), 'A,B\r\n1,"x\r\ny"\r\n2,"z\rw"\n3,toolong\n');
    const err = await rejects(loadCsv(c, "ICX_L", path.join(d, "q.csv"), { maxErrors: 0 }), BadRowsError);
    // Rows 1 and 2 hold "x CR LF y" (4 chars) and "z CR w" (3 chars), also too long for VARCHAR(2).
    assert.deepEqual(err.badRows?.map((b) => [b.row, b.line]), [[1, 2], [2, 4], [3, 6]]);
  });
});

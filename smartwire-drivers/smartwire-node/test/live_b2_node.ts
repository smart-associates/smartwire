// Live run of batch B2 (the bulk load, CATALOG-AND-LOAD.md section 7.4). Env: SMARTWIRE_TEST_HOSTS (one
// host), SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD. Creates ICX_NODE_B2_* tables in
// the test database, drops them at the end and checks that none is left. Every load is a few rows: NPS 7.2
// restarts when a client closes its socket during a running query.
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { BadRowsError, Catalog, CatalogNotFoundError, connect, LoadError, loadCsv, loadRows, type Connection } from "../src/index";

let pass = 0;
let fail = 0;
function check(ok: boolean, what: string, detail = ""): void {
  if (ok) pass++;
  else fail++;
  console.log(`  ${ok ? "PASS" : "FAIL"} ${what}${detail ? " -> " + detail : ""}`);
}

const NAMES = ["ICX_NODE_B2_NEW", "ICX_NODE_B2_TXT", "ICX_NODE_B2_CSV", "ICX_NODE_B2_E", "ICX_NODE_B2_E2", "ICX_NODE_B2_RB", "ICX_NODE_B2_STRAßE", "ICX_NODE_B2_TRIM"];
const TEXTS: (string | null)[] = [null, "", "\\", "|", "\r", "\n", "\r\n", "\\N", "\\\\N", "NULL", "\t", " a ", "€Š", "a\\|b"];
const arr = { rowMode: "array" } as const;
const show = (v: unknown): string => JSON.stringify(v, (_k, x: unknown) => (typeof x === "bigint" ? `${x}n` : Buffer.isBuffer(x) ? `0x${x.toString("hex")}` : x));

async function rows(c: Connection, sql: string): Promise<unknown[][]> {
  return (await c.query(sql, undefined, arr)).rows as unknown as unknown[][];
}

async function main(): Promise<void> {
  // A private temporary directory: other test runs on this host can use the
  // shared one at the same time, and the leftover check must see only ours.
  const privateTmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "swb2live-tmp-")));
  for (const v of ["TMPDIR", "TEMP", "TMP"]) process.env[v] = privateTmp;
  const host = (process.env.SMARTWIRE_TEST_HOSTS ?? "").split(",").filter(Boolean)[0];
  const database = process.env.SMARTWIRE_TEST_DB ?? "";
  const user = process.env.SMARTWIRE_TEST_USER ?? "";
  const password = process.env.SMARTWIRE_TEST_PASSWORD;
  if (!host || !database || !user) throw new Error("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB and SMARTWIRE_TEST_USER");
  const c = await connect({ host, port: 5480, database, user, password });
  const cat = new Catalog(c);
  console.log("== version", (await cat.version()).join("."));
  const drop = async (): Promise<void> => {
    for (const n of NAMES) {
      try {
        await c.execute(`DROP TABLE "${n}"`);
      } catch (e) {
        // A missing table is the normal case; any other failure is shown.
        if (!/does not exist|not found/i.test((e as Error).message)) console.log(`  WARN drop ${n}: ${(e as Error).message}`);
      }
    }
  };
  const exists = async (n: string): Promise<boolean> => {
    try {
      await cat.run("columns", { schema: String((await rows(c, "SELECT CURRENT_SCHEMA"))[0][0]), relation: n });
      return true;
    } catch (e) {
      if (e instanceof CatalogNotFoundError) return false;
      throw e;
    }
  };
  const work = fs.mkdtempSync(path.join(os.tmpdir(), "swb2live-"));
  await drop();
  try {
    // ---- 1. rows of every kind into a new table
    console.log(" New table from rows");
    const r1 = await loadRows(c, "icx_node_b2_new", [
      [1, 1.5, true, "a|b\\N\nc", Buffer.from([1, 0x7c, 0x5c, 0x0a, 0xff]), 12345678901234567890n, { k: "€" }],
      [-9000000000, 1e-7, false, "€你", Buffer.alloc(0), 1n, [1, 2]],
      [null, null, null, null, null, null, null],
    ], { columns: ["i", "f", "b", "t", "by", "big", "j"] });
    check(r1.created && r1.sent === 3 && r1.inserted === 3 && r1.rejected === 0, "3 rows into a new table", show(r1));
    const types = (await cat.columns({ schema: '"' + r1.table.split(".")[0].slice(1, -1) + '"', relation: "icx_node_b2_new" })).map((r) => `${String(r.attname)} ${String(r.format_type)}`);
    check(show(types) === show(["I BIGINT", "F DOUBLE PRECISION", "B BOOLEAN", "T NATIONAL CHARACTER VARYING(7)", "BY BINARY VARYING(5)", "BIG NUMERIC(20,0)", "J NATIONAL CHARACTER VARYING(9)"]),
      "the types of the new table come from bulk-load.json", show(types));
    const back = await rows(c, "SELECT I, F, B, T, BY, BIG, J FROM ICX_NODE_B2_NEW ORDER BY I NULLS LAST");
    check(show(back.map((r) => r.map((v) => (typeof v === "bigint" || typeof v === "number" ? String(v) : v)))) === show([
      ["-9000000000", "1e-7", false, "€你", Buffer.alloc(0), "1", "[1,2]"],
      ["1", "1.5", true, "a|b\\N\nc", Buffer.from([1, 0x7c, 0x5c, 0x0a, 0xff]), "12345678901234567890", '{"k":"€"}'],
      [null, null, null, null, null, null, null],
    ]), "every value loads back exactly", show(back));

    // ---- 2. an existing table with VARCHAR and NVARCHAR: the special texts
    console.log(" Existing table, special texts");
    await c.execute("CREATE TABLE ICX_NODE_B2_TXT (ID INTEGER, V VARCHAR(20), NV NVARCHAR(20)) DISTRIBUTE ON RANDOM");
    const r2 = await loadRows(c, "ICX_NODE_B2_TXT", TEXTS.map((t, k) => [k, t, t]));
    check(!r2.created && r2.inserted === TEXTS.length, "rows into an existing table", show(r2));
    const txt = await rows(c, "SELECT ID, V, NV FROM ICX_NODE_B2_TXT ORDER BY ID");
    const bad = txt.filter((r, k) => r[1] !== TEXTS[k] || r[2] !== TEXTS[k]);
    check(txt.length === TEXTS.length && bad.length === 0, "NULL, '', \\, |, CR, LF, CR LF, the text \\N, TAB and LATIN9 load back exactly in VARCHAR and NVARCHAR", show(bad));

    // ---- 3. a CSV file with a header into a new table
    console.log(" CSV with a header");
    const csv = path.join(work, "in.csv");
    fs.writeFileSync(csv, "﻿id,code,amount,ratio,day,at,clock,note\r\n" +
      '1,00123,1.50,1e-3,2024-01-02,2024-01-02 03:04:05.123456,03:04:05,"a, ""q""\nline"\r\n' +
      "2,77,-12.5,2.5E+2,2024-02-29,2024-02-29 00:00:00,23:59:59,\r\n" +
      '3,78,0.25,0e0,0001-01-01,1999-12-31 23:59:59,00:00:00,""\r\n');
    const r3 = await loadCsv(c, "icx_node_b2_csv", csv);
    check(r3.created && r3.inserted === 3, "3 CSV rows into a new table", show(r3));
    const ctypes = (await cat.columns({ schema: '"' + r3.table.split(".")[0].slice(1, -1) + '"', relation: "ICX_NODE_B2_CSV" })).map((r) => String(r.format_type));
    check(show(ctypes) === show(["BIGINT", "NATIONAL CHARACTER VARYING(5)", "NUMERIC(4,2)", "DOUBLE PRECISION", "DATE", "TIMESTAMP", "TIME", "NATIONAL CHARACTER VARYING(11)"]),
      "the CSV types: every row decides", show(ctypes));
    const cback = await rows(c, "SELECT ID, CODE, AMOUNT, RATIO, NOTE FROM ICX_NODE_B2_CSV ORDER BY ID");
    check(show(cback.map((r) => r.map((v) => (v === null ? null : String(v))))) === show([["1", "00123", "1.50", "0.001", 'a, "q"\nline'], ["2", "77", "-12.50", "250", null], ["3", "78", "0.25", "0", ""]]),
      "the CSV values load back (NULL and '' kept apart)", show(cback));

    // ---- 3b. blanks around the header names; a quoted SET DATESTYLE is refused
    console.log(" Header blanks and the quoted DATESTYLE name");
    const trimCsv = path.join(work, "trim.csv");
    fs.writeFileSync(trimCsv, "id, name\n1,a\n");
    const r3b = await loadCsv(c, "icx_node_b2_trim", trimCsv);
    const tcols = (await cat.columns({ schema: '"' + r3b.table.split(".")[0].slice(1, -1) + '"', relation: "ICX_NODE_B2_TRIM" })).map((r) => String(r.attname));
    check(r3b.inserted === 1 && show(tcols) === show(["ID", "NAME"]), "the header 'id, name' gives the columns ID and NAME", show(tcols));
    for (const sql of [`SET "DATESTYLE" TO 'SQL'`, `SET "datestyle" TO 'SQL'`]) {
      try {
        await c.query(sql);
        check(false, `${sql} is refused`, "it ran");
      } catch (e) {
        check(/SET DATESTYLE is refused/.test((e as Error).message), `${sql} is refused before the send`, (e as Error).message.slice(0, 80));
      }
    }
    const day = (await rows(c, "SELECT DATE '2024-01-02'"))[0][0];
    check(day instanceof Date || String(day).startsWith("2024-01-02"), "dates still read in the ISO style", String(day));

    // ---- 4. bad rows: maxErrors 0 fails, maxErrors 1 counts
    console.log(" Bad rows");
    await c.execute("CREATE TABLE ICX_NODE_B2_E (I INTEGER, T VARCHAR(1)) DISTRIBUTE ON RANDOM");
    try {
      await loadRows(c, "ICX_NODE_B2_E", [[1, "a"], [2, "toolong"], [3, "c"]]);
      check(false, "maxErrors 0: one bad row fails the load", "no error");
    } catch (e) {
      check(e instanceof BadRowsError && e.badRows?.[0]?.row === 2 && e.badRows[0].column === "T", "maxErrors 0: one bad row fails the load and is named", (e as Error).message.slice(0, 200));
      check(!/toolong|"t"|\[o\]/.test((e as Error).message) && /"t"/.test((e as BadRowsError).badRows?.[0]?.reason ?? ""),
        "the error text holds no field value; badRows keeps the full server reason", (e as BadRowsError).badRows?.[0]?.reason ?? "");
    }
    check(String((await rows(c, "SELECT COUNT(*) FROM ICX_NODE_B2_E"))[0][0]) === "0", "nothing is inserted");
    check(!c.isClosed && String((await rows(c, "SELECT 1"))[0][0]) === "1", "the connection stays usable after the failed load");
    const r4 = await loadRows(c, "ICX_NODE_B2_E", [[1, "a"], [2, "toolong"], [3, "c"]], { maxErrors: 1 });
    check(r4.inserted === 2 && r4.rejected === 1 && r4.badRows[0]?.row === 2, "maxErrors 1: the bad row is counted and named", show(r4));

    // ---- 5. rollback
    console.log(" Rollback");
    await c.begin();
    const r5 = await loadRows(c, "icx_node_b2_rb", [[1], [2]], { columns: ["i"] });
    check(r5.created && r5.inserted === 2 && c.inTransaction, "in the caller's transaction the load does not commit", show(r5));
    await c.rollback();
    check(!(await exists("ICX_NODE_B2_RB")), "rollback() removes the created table and its rows");
    try {
      await loadRows(c, "icx_node_b2_e2", [[1, "toolong"]], { columns: [["i", "INTEGER"], ["t", "VARCHAR(1)"]] });
      check(false, "a failed load into a new table", "no error");
    } catch (e) {
      check(e instanceof BadRowsError, "a failed load into a new table fails", (e as Error).message.slice(0, 120));
    }
    check(!(await exists("ICX_NODE_B2_E2")) && !c.inTransaction, "the own transaction rolled back: the new table does not stay");

    // ---- 6. a plain lower-case name with ß loads into the upper-case table
    console.log(" Names");
    await c.execute("CREATE TABLE icx_node_b2_straße (ID INTEGER) DISTRIBUTE ON RANDOM");
    const r6 = await loadRows(c, "icx_node_b2_straße", [[7]], { columns: ["id"] });
    check(!r6.created && r6.inserted === 1 && r6.table.endsWith('."ICX_NODE_B2_STRAßE"'), "icx_node_b2_straße loads ICX_NODE_B2_STRAßE", show(r6));
    try {
      await loadRows(c, "sales.orders", [[1]], { columns: ["a"] });
      check(false, "a plain dotted name is refused", "no error");
    } catch (e) {
      check(e instanceof LoadError, "a plain dotted name is refused before any statement", (e as Error).message.slice(0, 100));
    }
  } finally {
    await drop();
    fs.rmSync(work, { recursive: true, force: true });
    const left = await cat.tables({ tablePattern: "ICX_NODE_B2%" });
    check(left.length === 0, "no ICX_NODE_B2 object is left", show(left.map((r) => r.table ?? r.name)));
    const tmpLeft = fs.readdirSync(os.tmpdir()).filter((n) => n.startsWith("smartwire-load-"));
    check(tmpLeft.length === 0, "no temporary load directory is left", show(tmpLeft));
    await c.close();
    fs.rmSync(privateTmp, { recursive: true, force: true });
  }
  console.log(`== ${pass} passed, ${fail} failed`);
  if (fail) process.exitCode = 1;
}

main().catch((e: unknown) => {
  console.error("live run failed:", (e as Error).message);
  process.exitCode = 1;
});

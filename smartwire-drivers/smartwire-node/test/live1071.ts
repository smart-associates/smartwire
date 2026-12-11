// Live run of Issues #1071 (late cancel), #1063 (JSON decoding), #1059
// (executeBatch), the pool rules and the catalog API against real NPS
// appliances. Not part of the offline suite. The hosts and the login come
// from the environment, so no lab name is in the repository:
//
//   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_DB=... \
//   SMARTWIRE_TEST_USER=... SMARTWIRE_TEST_PASSWORD=... \
//   npx tsc -p tsconfig.json && node build/test/live1071.js
//
// The run creates I1059_*, I1063_*, I1071_* and I970C_* objects in the
// test database and drops them at the end. The cancel and timeout part
// runs only on NPS 11 or later: NPS 7.2 gets no cancel test. Set
// SMARTWIRE_CATALOG_RECORD=<file> to write the catalog rows of the run to
// a file (the source of test/fixtures/catalog-recorded.json).

import * as fs from "node:fs";
import { Catalog, connect, Pool, type CatalogRow, type Connection, type ConnectOptions, type SmartWireError } from "../src/index";

let passed = 0;
let failed = 0;
function check(ok: boolean, what: string, detail = ""): void {
  if (ok) passed++;
  else failed++;
  console.log(`  ${ok ? "PASS" : "FAIL"} ${what}${detail ? " -> " + detail : ""}`);
}
const log = { warn: (m: string): void => { console.log(`  warn: ${m}`); } };

async function rejects(f: () => Promise<unknown>, test: (e: SmartWireError) => boolean, what: string): Promise<SmartWireError | undefined> {
  try {
    await f();
    check(false, what, "no error");
    return undefined;
  } catch (e) {
    const err = e as SmartWireError;
    check(test(err), what, `${err.sqlstate ?? ""} ${err.message.slice(0, 200)}`);
    return err;
  }
}

async function drop(c: Connection, sql: string): Promise<void> {
  try {
    await c.execute(sql);
  } catch (e) {
    if (!/does not exist|not found|no such/i.test((e as Error).message)) throw e;
  }
}

const arr = { rowMode: "array" as const };

async function json(c: Connection): Promise<void> {
  console.log(" JSON, JSONB and JSONPATH (#1063)");
  for (const [type, lit] of [["JSON", '{"a":"X"}'], ["JSONB", '{"a":"X"}'], ["JSONPATH", '$."X"']] as const) {
    const t = `I1063_${type}`;
    await drop(c, `DROP TABLE ${t}`);
    await c.execute(`CREATE TABLE ${t} (ID INTEGER, V ${type}) DISTRIBUTE ON RANDOM`);
    const latin = lit.replace("X", "é€"); // every character exists in LATIN9: the server sends LATIN9 bytes
    const wide = lit.replace("X", "é€ż"); // 'ż' does not: the server sends UTF-8 bytes
    await c.execute(`INSERT INTO ${t} VALUES (1, '${latin}')`);
    await c.execute(`INSERT INTO ${t} VALUES (2, '${wide}')`);
    const rows = (await c.query(`SELECT V FROM ${t} ORDER BY ID`, undefined, arr)).rows as unknown as string[][];
    const norm = (s: string): string => s.replace(/\s+/g, "");
    check(norm(rows[0][0]) === norm(latin) && norm(rows[1][0]) === norm(wide), `${type}: the LATIN9 value and the UTF-8 value both read right (table path)`,
      JSON.stringify(rows));
    const cast = (await c.query(`SELECT '${latin}'::${type}, '${wide}'::${type}`, undefined, arr)).rows[0] as unknown as string[];
    check(norm(cast[0]) === norm(latin) && norm(cast[1]) === norm(wide), `${type}: the same values on the text-row path`, JSON.stringify(cast));
    await c.execute(`DROP TABLE ${t}`);
  }
}

async function batch(base: ConnectOptions, c: Connection): Promise<void> {
  console.log(" executeBatch (#1059)");
  const ddl = "(ID INTEGER, NAME VARCHAR(20), AMT NUMERIC(10,2), D DATE, TS TIMESTAMP, B BOOLEAN, N NVARCHAR(10), R DOUBLE PRECISION)";
  for (const t of ["I1059_A", "I1059_B"]) {
    await drop(c, `DROP TABLE ${t}`);
    await c.execute(`CREATE TABLE ${t} ${ddl} DISTRIBUTE ON (ID)`);
  }
  const sets: unknown[][] = [];
  for (let i = 0; i < 60; i++) sets.push([i, `name ${i}`, i + 0.25, "2026-12-11", "2026-12-11 10:30:00.5", i % 2 === 0, `n${i}`, i / 8]);
  sets[3] = [3, "a|b\\c", null, null, null, null, null, null];
  sets[4] = [4, "", -1.5, "1999-01-31", "1999-01-31 23:59:59", false, "x", 0];
  sets[5] = [5, " lead and trail ", 0, "2000-02-29", "2000-02-29 00:00:00", true, "it's", -2.5];
  sets[6] = [6, "\\N", 1, "2026-01-01", "2026-01-01 00:00:00", true, "q", 1];
  sets[7] = [7, "line\nbreak", 1, "2026-01-01", "2026-01-01 00:00:00", true, "q", 1];
  const sql = (t: string): string => `INSERT INTO ${t} VALUES (?, ?, ?, ?, ?, ?, ?, ?)`;
  const t0 = Date.now();
  const bulk = await c.executeBatch(sql("I1059_A"), sets);
  const bulkMs = Date.now() - t0;
  check(bulk.rowCount === 60 && bulk.bulk === 60, "60 sets load through one external-table statement", `${JSON.stringify({ rowCount: bulk.rowCount, bulk: bulk.bulk })} in ${bulkMs} ms`);
  const t1 = Date.now();
  const plain = await c.executeBatch(sql("I1059_B"), sets, { bulkRows: 0 });
  check(plain.rowCount === 60 && plain.bulk === 0, "the same sets as statements, in one transaction", `in ${Date.now() - t1} ms`);
  check(!c.inTransaction, "no transaction stays open");
  const diff = async (a: string, b: string): Promise<number> => Number(((await c.query(
    `SELECT COUNT(*) FROM (SELECT * FROM ${a} EXCEPT SELECT * FROM ${b}) X`, undefined, arr)).rows[0] as unknown as unknown[])[0]);
  const count = async (t: string): Promise<number> => Number(((await c.query(`SELECT COUNT(*) FROM ${t}`, undefined, arr)).rows[0] as unknown as unknown[])[0]);
  check((await count("I1059_A")) === 60 && (await diff("I1059_A", "I1059_B")) === 0 && (await diff("I1059_B", "I1059_A")) === 0,
    "the external-table rows equal the statement rows (NULL, '', blanks, '|', backslash, the text \\N, a line break)");
  const back = (await c.query("SELECT NAME FROM I1059_A WHERE ID IN (3, 4, 5, 6, 7) ORDER BY ID", undefined, arr)).rows as unknown as string[][];
  check(JSON.stringify(back.map((r) => r[0])) === JSON.stringify(["a|b\\c", "", " lead and trail ", "\\N", "line\nbreak"]), "the special text values read back exactly",
    JSON.stringify(back));

  // A failed set rolls the whole batch back and names the set.
  await c.execute("TRUNCATE TABLE I1059_B");
  const bad = [[1, "a", 1, null, null, null, null, null], [2, "b", 123456789012, null, null, null, null, null], [3, "c", 1, null, null, null, null, null]];
  const e1 = await rejects(() => c.executeBatch(sql("I1059_B"), bad), (e) => e.batchIndex === 1 && /all sets are rolled back/.test(e.message),
    "statements: a NUMERIC overflow in set 1 fails the batch and names index 1");
  check(e1?.batchRowCount === 0 && (await count("I1059_B")) === 0 && !c.inTransaction, "no row of the failed batch is committed");
  const many = sets.map((s) => [...s]);
  many[41][2] = 123456789012;
  const e2 = await rejects(() => c.executeBatch(sql("I1059_B"), many), (e) => e.batchIndex === 41 && /rolled back/.test(e.message),
    "external table: a NUMERIC overflow in set 41 fails the batch and names index 41");
  check((await count("I1059_B")) === 0 && !c.inTransaction && !c.isClosed, "no row is committed, and the connection is usable", String(e2?.batchIndexes ?? ""));

  // Inside a transaction of the caller the batch stays in it.
  await c.begin();
  await c.executeBatch(sql("I1059_B"), sets.slice(0, 30));
  check(c.inTransaction, "a batch inside a transaction of the caller does not commit it");
  await c.rollback();
  check((await count("I1059_B")) === 0, "the ROLLBACK of the caller removes the batch rows");

  // With localDataDir the temporary directory is inside it.
  const dir = fs.mkdtempSync("/tmp/i1059-");
  const confined = await connect({ ...base, localDataDir: dir, logger: log });
  try {
    const r = await confined.executeBatch(sql("I1059_B"), sets);
    check(r.bulk === 60 && fs.readdirSync(dir).length === 0, "localDataDir: the load runs from a directory inside it, and nothing stays");
  } finally {
    await confined.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
  await c.execute("DROP TABLE I1059_A");
  await c.execute("DROP TABLE I1059_B");
}

async function pool(base: ConnectOptions): Promise<void> {
  console.log(" Pool");
  const p = new Pool({ ...base, max: 1, logger: log });
  try {
    const one = await p.acquire();
    const sid = async (c: Connection): Promise<string> => String(((await c.query("SELECT CURRENT_SID", undefined, arr)).rows[0] as unknown as unknown[])[0]);
    const first = await sid(one);
    await p.release(one);
    await rejects(() => one.query("SELECT 1"), (e) => /released to its pool/.test(e.message), "a released lease refuses a statement");
    const two = await p.acquire();
    const second = await sid(two);
    check(first === second, "a clean session is reused", `${first} ${second}`);
    await two.execute("CREATE TEMP TABLE I970_TMP (A INTEGER)");
    check(two.sessionDirty, "CREATE TEMP TABLE marks the session");
    await p.release(two);
    const three = await p.acquire();
    const third = await sid(three);
    check(third !== second, "the changed session is closed; the next user gets a new session", `${second} ${third}`);
    await rejects(() => three.query("SELECT * FROM I970_TMP"), (e) => /I970_TMP/i.test(e.message), "the temporary table of the other user is not there");
    await p.release(three);
  } finally {
    await p.end();
  }
}

async function lateCancel(c: Connection): Promise<void> {
  console.log(" Cancel and late cancel (#1071)");
  await drop(c, "DROP TABLE I1071_T");
  await c.execute("CREATE TABLE I1071_T (ID INTEGER) DISTRIBUTE ON RANDOM");
  await c.executeBatch("INSERT INTO I1071_T VALUES (?)", [[1], [2], [3], [4]]);
  // 1. A real cancel: a query of a few seconds ends at its timeout, and the session stays.
  const slow = "SELECT COUNT(*) FROM I1071_T A, I1071_T B, I1071_T C, I1071_T D, I1071_T E, I1071_T F, I1071_T G, I1071_T H, I1071_T I, I1071_T J, I1071_T K, I1071_T L";
  const t0 = Date.now();
  await rejects(() => c.query(slow, undefined, { timeout: 300 }), (e) => e.sqlstate === "57014", "a running query ends at its timeout (57014)");
  check(Date.now() - t0 < 9000 && !c.isClosed, "the cancel ended it, the connection stays open", `${Date.now() - t0} ms, ${c.cancelsSent} cancel(s)`);
  check(((await c.query("SELECT 1 AS ONE")).rows[0] as { ONE: number }).ONE === 1, "the next statement reads its own answer");

  // 2. Timeouts near the round-trip time, in a transaction: the cancel
  // can cross the complete answer. Whatever the timing, each statement
  // must read its own answer, and a committed transaction holds its rows.
  let ok = 0;
  let timedOut = 0;
  let lateAbort = 0;
  let wrong = 0;
  const before = c.cancelsSent;
  for (let i = 0; i < 40; i++) {
    await c.begin();
    await c.execute("INSERT INTO I1071_T VALUES (?)", [1000 + i]);
    let failedHere = false;
    try {
      const r = await c.query(`SELECT ${i} AS MARK, COUNT(*) AS N FROM I1071_T`, undefined, { timeout: 1 + (i % 8), ...arr });
      if (Number((r.rows[0] as unknown as unknown[])[0]) !== i) wrong++;
      ok++;
    } catch (e) {
      failedHere = true;
      if ((e as SmartWireError).sqlstate !== "57014") throw e;
      if (/after the end/.test((e as Error).message)) lateAbort++;
      else timedOut++;
    }
    if (c.transactionFailed || failedHere) {
      await c.rollback();
    } else {
      try {
        await c.commit();
      } catch (e) {
        // A late cancel that the driver saw only at COMMIT: rolled back, never "committed".
        if ((e as SmartWireError).sqlstate !== "40000") throw e;
        lateAbort++;
        failedHere = true;
      }
    }
    const mark = await c.query(`SELECT ${i + 5000} AS MARK, COUNT(*) AS N FROM I1071_T WHERE ID = ${1000 + i}`, undefined, arr);
    const row = mark.rows[0] as unknown as unknown[];
    if (Number(row[0]) !== i + 5000) wrong++;
    if (Number(row[1]) !== (failedHere ? 0 : 1)) wrong++;
  }
  check(wrong === 0, "40 statements with a timeout near the round-trip time: each statement read its own answer, and each COMMIT told the truth",
    `ok=${ok} timeout=${timedOut} late-abort=${lateAbort} cancels sent=${c.cancelsSent - before}`);
  check(!c.isClosed && !c.inTransaction, "the connection is open and in step");

  // 3. cancel() for an answer that is complete sends nothing.
  const sent = c.cancelsSent;
  const fast = c.query("SELECT 7 AS SEVEN");
  await new Promise((r) => setTimeout(r, 300));
  await c.cancel();
  check(((await fast).rows[0] as { SEVEN: number }).SEVEN === 7 && c.cancelsSent === sent, "cancel() after the complete answer sends no cancel request");
  await c.execute("DROP TABLE I1071_T");
}

const recorded: { host: string; calls: { sql: string; values: unknown[]; columns: string[]; rows: unknown[][] }[] }[] = [];

async function catalog(c: Connection, label: string, database: string): Promise<void> {
  console.log(" Catalog and DDL");
  const calls: (typeof recorded)[number]["calls"] = [];
  // A recording host: the catalog reads through it, so the rows of the run can become a fixture.
  const host = {
    query: async (sql: string, params?: readonly unknown[]) => {
      const r = await c.query(sql, params, arr);
      calls.push({ sql, values: [...(params ?? [])], columns: r.columns.map((x) => x.name), rows: (r.rows as unknown as unknown[][]).map((row) => row.map((v) => (typeof v === "bigint" ? Number(v) : v))) });
      return r;
    },
  };
  const cat = new Catalog(host);
  const version = await cat.version();
  check(version.length >= 3 && (version[0] === 7 || version[0] >= 11), "the NPS version", version.join("."));
  const schema = String(((await c.query("SELECT CURRENT_SCHEMA", undefined, arr)).rows[0] as unknown as unknown[])[0]);
  for (const s of ["DROP VIEW I970C_V", "DROP VIEW I970C_V2", "DROP SYNONYM I970C_S", "DROP SYNONYM I970C_S2", "DROP SEQUENCE I970C_Q", "DROP SEQUENCE I970C_Q2",
    "DROP TABLE I970C_T2", "DROP TABLE I970C_T", "DROP TABLE I970C_P2", "DROP TABLE I970C_P"]) await drop(c, s);
  await c.execute("CREATE TABLE I970C_P (PID INTEGER NOT NULL, CODE CHAR(3) NOT NULL, CONSTRAINT I970C_P_PK PRIMARY KEY (PID), " +
    "CONSTRAINT I970C_P_UQ UNIQUE (CODE)) DISTRIBUTE ON (PID)");
  await c.execute("CREATE TABLE I970C_T (ID INTEGER NOT NULL, NAME VARCHAR(40) DEFAULT 'none', AMT NUMERIC(12,3), D DATE, N NVARCHAR(10), " +
    "PID INTEGER, \"Mixed Col\" BIGINT, CONSTRAINT I970C_T_PK PRIMARY KEY (ID), CONSTRAINT I970C_T_FK FOREIGN KEY (PID) REFERENCES I970C_P (PID)) " +
    "DISTRIBUTE ON (ID) ORGANIZE ON (D)");
  await c.execute("COMMENT ON TABLE I970C_T IS 'issue 970 catalog table'");
  await c.execute("CREATE VIEW I970C_V AS SELECT ID, NAME FROM I970C_T WHERE AMT > 0");
  await c.execute("CREATE SEQUENCE I970C_Q AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 NO CYCLE");
  await c.execute("CREATE SYNONYM I970C_S FOR I970C_T");
  try {
    const dbs = await cat.databases();
    check(dbs.some((r) => r.database === database), "databases() lists the test database", `${dbs.length} rows`);
    const schemas = await cat.schemas();
    check(schemas.some((r) => r.schema === schema), "schemas() lists the current schema", `${schemas.length} rows`);
    const tables = await cat.tables({ schemaPattern: schema, tablePattern: "I970C\\_%" });
    check(JSON.stringify(tables.map((r) => r.tablename)) === JSON.stringify(["I970C_P", "I970C_T"]) &&
      tables[1].description === "issue 970 catalog table", "tables() with a LIKE pattern and an escaped '_'", JSON.stringify(tables.map((r) => r.tablename)));
    const views = await cat.views({ schema_pattern: schema, view_pattern: "I970C%" });
    check(views.length === 1 && views[0].viewname === "I970C_V", "views()");
    const cols = await cat.columns({ schema, relation: "I970C_T" });
    check(cols.length === 7 && cols[2].format_type === "NUMERIC(12,3)" && cols[6].attname === "Mixed Col" && Boolean(cols[0].attnotnull),
      "columns() gives the columns in order, with types", cols.map((r) => `${String(r.attname)} ${String(r.format_type)}`).join(", "));
    const keys = await cat.keys({ schema, relation: "I970C_T" });
    check(keys.primaryKey.length === 1 && keys.primaryKey[0].attname === "ID" && keys.foreignKeys.length === 1 &&
      keys.foreignKeys[0].pkrelation === "I970C_P" && keys.uniqueKeys.length === 0, "keys() gives the primary key and the foreign key");
    const pkeys = await cat.keys({ schema, relation: "I970C_P" });
    check(pkeys.uniqueKeys.length === 1 && pkeys.referencingKeys.length === 1 && pkeys.referencingKeys[0].relation === "I970C_T",
      "keys() gives the unique key and the key that refers to the table");
    check((await cat.distributionColumns({ schema, relation: "I970C_T" })).map((r) => r.attname).join() === "ID" &&
      (await cat.organizeColumns({ schema, relation: "I970C_T" })).map((r) => r.attname).join() === "D", "the distribution and organize columns");
    check((await cat.sequences({ schemaPattern: schema, sequencePattern: "I970C%" })).length === 1, "sequences()");
    check((await cat.synonyms({ schemaPattern: schema, synonymPattern: "I970C%" })).length === 1, "synonyms()");
    check(Array.isArray(await cat.procedures({ schemaPattern: schema, procedurePattern: "I970C%" })), "procedures() (no procedure: an empty list is the answer)");
    await rejects(() => cat.columns({ schema, relation: "I970C_NO_SUCH" }), (e) => /no such object/.test(e.message), "columns() of a table that does not exist raises, never an empty list");
    await rejects(() => cat.tables({ database: "I970C_NO_SUCH_DB" }), () => true, "a failed catalog read raises");
    await rejects(() => cat.ddl("table", { schema, relation: "I970C_NO_SUCH" }), (e) => /no such object/.test(e.message), "ddl() of a table that does not exist raises");

    // The DDL round trip: make each object again under a new name, and compare the catalog rows.
    const rename = (stmts: string[], from: string, to: string): string[] => stmts.map((s) => s.split(`"${from}`).join(`"${to}`));
    const strip = (rows: CatalogRow[], drop: string[]): string => JSON.stringify(rows.map((r) => {
      const o: Record<string, unknown> = {};
      for (const [k, v] of Object.entries(r)) if (!drop.includes(k)) o[k] = typeof v === "string" ? v.split("I970C_T2").join("I970C_T").split("I970C_P2").join("I970C_P") : v;
      return o;
    }), big);
    const pDdl = await cat.ddl("table", { schema, relation: "I970C_P" });
    const tDdl = await cat.ddl("table", { database, schema, relation: "I970C_T" });
    console.log("   " + tDdl.join("\n   "));
    for (const s of rename(pDdl, "I970C_P", "I970C_P2")) await c.execute(s);
    for (const s of rename(rename(tDdl, "I970C_T", "I970C_T2"), "I970C_P", "I970C_P2")) await c.execute(s);
    const colsDrop = ["relation", "objid"];
    check(strip(await cat.columns({ schema, relation: "I970C_T2" }), colsDrop) === strip(cols, colsDrop), "table DDL round trip: the columns of the copy equal the columns of the table");
    const keys2 = await cat.keys({ schema, relation: "I970C_T2" });
    check(strip(keys2.primaryKey, ["relation"]) === strip(keys.primaryKey, ["relation"]) && strip(keys2.foreignKeys, ["relation"]) === strip(keys.foreignKeys, ["relation"]),
      "table DDL round trip: the keys are equal");
    check((await cat.distributionColumns({ schema, relation: "I970C_T2" })).map((r) => r.attname).join() === "ID" &&
      (await cat.organizeColumns({ schema, relation: "I970C_T2" })).map((r) => r.attname).join() === "D" &&
      (await cat.tables({ schemaPattern: schema, tablePattern: "I970C\\_T2" }))[0].description === "issue 970 catalog table", "table DDL round trip: distribution, organize and comment are equal");
    const vDdl = await cat.ddl("view", { schema, view: "I970C_V" });
    for (const s of rename(vDdl, "I970C_V", "I970C_V2")) await c.execute(s);
    check(strip(await cat.columns({ schema, relation: "I970C_V2" }), colsDrop) === strip(await cat.columns({ schema, relation: "I970C_V" }), colsDrop), "view DDL round trip");
    const qDdl = await cat.ddl("sequence", { database, schema, sequence: "I970C_Q" });
    for (const s of rename(qDdl, "I970C_Q", "I970C_Q2")) await c.execute(s);
    const attrs = async (name: string): Promise<string> => strip(await cat.run("sequence_attributes", { database, schema, sequence: name }), ["sequence_name", "last_value", "is_called"]);
    check((await attrs("I970C_Q2")) === (await attrs("I970C_Q")), "sequence DDL round trip", qDdl.join(" "));
    const sDdl = await cat.ddl("synonym", { schema, synonym: "I970C_S" });
    for (const s of rename(sDdl, "I970C_S", "I970C_S2")) await c.execute(s);
    const syn = await cat.synonyms({ schemaPattern: schema, synonymPattern: "I970C%" });
    check(syn.length === 2 && syn[0].refobjname === syn[1].refobjname, "synonym DDL round trip", sDdl.join(" "));
  } finally {
    for (const s of ["DROP VIEW I970C_V", "DROP VIEW I970C_V2", "DROP SYNONYM I970C_S", "DROP SYNONYM I970C_S2", "DROP SEQUENCE I970C_Q", "DROP SEQUENCE I970C_Q2",
      "DROP TABLE I970C_T2", "DROP TABLE I970C_T", "DROP TABLE I970C_P2", "DROP TABLE I970C_P"]) await drop(c, s);
  }
  recorded.push({ host: label, calls });
}

// JSON has no bigint: a BIGINT catalog value (a sequence bound) goes out as a number, or as text when it is too large.
function big(_k: string, v: unknown): unknown {
  return typeof v === "bigint" ? (Number.isSafeInteger(Number(v)) ? Number(v) : String(v)) : v;
}

async function main(): Promise<void> {
  const hosts = (process.env.SMARTWIRE_TEST_HOSTS ?? "").split(",").filter(Boolean);
  const database = process.env.SMARTWIRE_TEST_DB ?? "";
  const user = process.env.SMARTWIRE_TEST_USER ?? "";
  const password = process.env.SMARTWIRE_TEST_PASSWORD;
  if (!hosts.length || !database || !user) throw new Error("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB and SMARTWIRE_TEST_USER");
  const only = (process.env.SMARTWIRE_LIVE_PARTS ?? "json,batch,pool,cancel,catalog").split(",");
  for (let i = 0; i < hosts.length; i++) {
    const label = `host ${i + 1}`;
    const base: ConnectOptions = { host: hosts[i], database, user, password };
    const c = await connect({ ...base, logger: log });
    try {
      const v = String(((await c.query("SELECT VERSION()", undefined, arr)).rows[0] as unknown as unknown[])[0]);
      const major = Number(/Release (\d+)/.exec(v)?.[1] ?? 0);
      console.log(`${label}: ${v}`);
      if (only.includes("json")) {
        if (major >= 11) await json(c);
        else console.log(" SKIP JSON: NPS 7.2 has no JSON types");
      }
      if (only.includes("batch")) await batch(base, c);
      if (only.includes("pool")) await pool(base);
      if (only.includes("cancel")) {
        if (major >= 11) await lateCancel(c);
        else console.log(" SKIP cancel and timeout: no cancel test on NPS 7.2");
      }
      if (only.includes("catalog")) await catalog(c, `NPS ${major}`, database);
    } finally {
      await c.close();
    }
  }
  const rec = process.env.SMARTWIRE_CATALOG_RECORD;
  if (rec) fs.writeFileSync(rec, JSON.stringify(recorded, big));
  console.log(`\n${passed} passed, ${failed} failed`);
  process.exitCode = failed ? 1 : 0;
}

main().catch((e) => {
  console.error("live run failed:", (e as Error).message);
  process.exitCode = 1;
});

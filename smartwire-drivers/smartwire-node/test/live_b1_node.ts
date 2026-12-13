// Live run of batch B1 (names, render hardening, transaction(), onConnect, pool stats, the external-table
// DDL round trip). Env: SMARTWIRE_TEST_HOSTS (one host), SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER,
// SMARTWIRE_TEST_PASSWORD. Creates ICX_NODE_B1_* objects in the test database and drops them at the end.
// Every query is tiny: NPS 7.2 restarts when a client closes its socket during a running query.
import { Catalog, CatalogNotFoundError, connect, Pool, TransactionRolledBackError, type Connection } from "../src/index";

let pass = 0;
let fail = 0;
function check(ok: boolean, what: string, detail = ""): void {
  if (ok) pass++;
  else fail++;
  console.log(`  ${ok ? "PASS" : "FAIL"} ${what}${detail ? " -> " + detail : ""}`);
}
async function rejects(f: () => Promise<unknown>, test: (e: Error) => boolean, what: string): Promise<void> {
  try {
    await f();
    check(false, what, "no error");
  } catch (e) {
    check(test(e as Error), what, (e as Error).message.slice(0, 160));
  }
}

const NAMES = ["ICX_NODE_B1_V2", "ICX_NODE_B1_V", "ICX_NODE_B1_VC", "ICX_NODE_B1_E2", "ICX_NODE_B1_E", "ICX_NODE_B1_TX", "ICX_NODE_B1_T", "ICX_NODE_B1_STRAßE"];

async function main(): Promise<void> {
  const host = (process.env.SMARTWIRE_TEST_HOSTS ?? "").split(",").filter(Boolean)[0];
  const database = process.env.SMARTWIRE_TEST_DB ?? "";
  const user = process.env.SMARTWIRE_TEST_USER ?? "";
  const password = process.env.SMARTWIRE_TEST_PASSWORD;
  if (!host || !database || !user) throw new Error("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB and SMARTWIRE_TEST_USER");
  const opts = { host, port: 5480, database, user, password };
  let onConnectRan = 0;
  const c: Connection = await connect({ ...opts, onConnect: async (conn) => { onConnectRan++; await conn.query("SELECT 1"); } });
  check(onConnectRan === 1, "onConnect ran after the login, before connect() returned");
  const cat = new Catalog(c);
  console.log("== version", (await cat.version()).join("."));
  const arr = { rowMode: "array" } as const;
  const S = String(((await c.query("SELECT CURRENT_SCHEMA", undefined, arr)).rows[0] as unknown as unknown[])[0]);
  const lower = S.toLowerCase();
  check(await cat.identifierCase() === "UPPERCASE", "identifier_case of the server", await cat.identifierCase());

  const drop = async (): Promise<void> => {
    for (const n of NAMES) {
      for (const kind of ["VIEW", "TABLE"]) {
        try { await c.execute(`DROP ${kind} ${n}`); } catch { /* not there */ }
      }
    }
  };
  await drop();
  try {
    await c.execute("CREATE TABLE ICX_NODE_B1_T (ID INTEGER NOT NULL, NAME VARCHAR(20), CONSTRAINT ICX_NODE_B1_T_PK PRIMARY KEY (ID)) DISTRIBUTE ON (ID)");
    await c.execute("COMMENT ON TABLE ICX_NODE_B1_T IS 'node b1'");
    await c.execute("CREATE TABLE icx_node_b1_straße (ID INTEGER) DISTRIBUTE ON RANDOM");

    // ---- names
    console.log(" Names");
    const cols = await cat.columns({ schema: lower, relation: "icx_node_b1_t" });
    check(cols.length === 2, "a plain lower-case schema and table find the upper-case table", `${cols.length} columns`);
    const ss = await cat.columns({ schema: lower, relation: "icx_node_b1_straße" });
    check(ss.length === 1 && ss[0].relation === "ICX_NODE_B1_STRAßE", "a plain lower-case name with ß finds ICX_NODE_B1_STRAßE", String(ss[0]?.relation));
    await rejects(() => cat.columns({ schema: lower, relation: '"icx_node_b1_t"' }), (e) => e instanceof CatalogNotFoundError, "the quoted lower-case table name is not found");
    const quoted = await cat.columns({ schema: `"${S}"`, relation: '"ICX_NODE_B1_T"' });
    check(quoted.length === 2, "a quoted name keeps its case and finds the table");
    check((await cat.tables({ schemaPattern: lower, tablePattern: "icx\\_node\\_b1\\_t" })).length === 1, "a plain lower-case LIKE pattern folds");
    const ex = await cat.exportDdl(lower, { objects: ["sequence"] });
    check(Array.isArray(ex), "exportDdl with a plain lower-case schema finds the schema", `${ex.length} statements`);
    // A full table export reads 7 small queries for each table: do it only for a small schema.
    const nTables = Number(((await c.query(`SELECT COUNT(*) FROM _v_table WHERE schema = '${S}' AND objtype = 'TABLE'`, undefined, arr)).rows[0] as unknown as unknown[])[0]);
    if (nTables <= 80) {
      const all = await cat.exportDdl(lower, { objects: ["table"] });
      check(all.some((x) => x.startsWith('CREATE TABLE "' + S + '"."ICX_NODE_B1_T"')), "exportDdl(plain lower-case schema, tables) exports the upper-case schema", `${nTables} tables, ${all.length} statements`);
    } else console.log(`   SKIP the table export: ${nTables} tables in the schema`);
    await rejects(() => cat.exportDdl(`"${lower}"`), (e) => e instanceof CatalogNotFoundError, `exportDdl('"${lower}"') finds no schema`);
    const tddl = await cat.ddl("table", { schema: lower, relation: "icx_node_b1_t" });
    check(tddl[0].includes('"ICX_NODE_B1_T"') && tddl.some((s) => s.includes("node b1")), "ddl() of the plain lower-case name renders the upper-case table");
    const keys = await cat.keys({ schema: lower, relation: "icx_node_b1_t" });
    check(keys.primaryKey.length === 1 && keys.primaryKey[0].attname === "ID", "keys() of the plain lower-case name");
    await rejects(() => cat.keys({ schema: lower, relation: "icx_node_b1_no_such" }), (e) => e instanceof CatalogNotFoundError, "keys() of a missing table is a not-found error");

    // ---- render hardening
    console.log(" Render hardening and nested comments");
    await c.execute("CREATE VIEW ICX_NODE_B1_VC AS SELECT ID /* a /* b */ c */ AS A FROM ICX_NODE_B1_T");
    // NPS reads the whole nested comment as a comment (the word c would be a syntax error), and stores the definition with no comment.
    const vd = await cat.ddl("view", { schema: lower, view: "icx_node_b1_vc" });
    check(/AS A FROM/.test(vd[0]) && !/ c /.test(vd[0]), "NPS accepts a nested block comment in a view definition; the stored definition has no comment", vd[0].replace(/\n/g, " "));
    // A real object cannot hold a hostile definition: the live catalog rows go through a host that replaces the definition.
    const hostile = (text: string): Catalog => new Catalog({
      query: async (sql, params, options) => {
        const r = await c.query(sql, params, options);
        const i = r.columns.findIndex((x) => x.name.toUpperCase() === "DEFINITION");
        if (i < 0) return r;
        return { columns: r.columns, rows: (r.rows as unknown as unknown[][]).map((row) => row.map((v, j) => (j === i ? text : v))) };
      },
    });
    const refuse = (e: Error): boolean => /is refused: .*could end its place in the DDL text/.test(e.message);
    await rejects(() => hostile("SELECT 1; DROP TABLE X;").ddl("view", { schema: lower, view: "icx_node_b1_vc" }), refuse, "a live view row with a second statement is refused");
    await rejects(() => hostile("SELECT 1 -- x").ddl("view", { schema: lower, view: "icx_node_b1_vc" }), refuse, "a live view row that ends in a -- comment is refused");
    await rejects(() => hostile("SELECT 1 /* a /* b */ ;").ddl("view", { schema: lower, view: "icx_node_b1_vc" }), refuse, "a live view row with a nested comment that does not end is refused");
    check((await hostile("SELECT 1 /* a /* b */ ; */").ddl("view", { schema: lower, view: "icx_node_b1_vc" })).length >= 1, "a ';' inside a nested comment is data and is rendered");

    // ---- the external table DDL round trip
    console.log(" External table DDL round trip");
    await c.execute("CREATE EXTERNAL TABLE ICX_NODE_B1_E (ID INTEGER, NAME VARCHAR(20)) USING (DATAOBJECT('/tmp/icx_node_b1_e.csv') DELIMITER ';' NULLVALUE 'NA' SKIPROWS 1 MAXERRORS 5)");
    const eDdl = await cat.ddlExternalTable({ schema: lower, relation: "icx_node_b1_e" });
    console.log("   " + eDdl.join("\n   "));
    const rename = (stmts: string[]): string[] => stmts.map((s) => s.split('"ICX_NODE_B1_E"').join('"ICX_NODE_B1_E2"'));
    for (const s of rename(eDdl)) await c.execute(s);
    const eDdl2 = await cat.ddlExternalTable({ schema: lower, relation: "icx_node_b1_e2" });
    check(JSON.stringify(rename(eDdl)) === JSON.stringify(eDdl2), "the rendered DDL of the copy equals the rendered DDL of the original (names aside)");
    const opt = await cat.externalTable({ schema: lower, relation: "icx_node_b1_e2" });
    check(opt.length === 1, "externalTable() of the copy gives one row");

    // ---- transaction()
    console.log(" transaction()");
    await c.execute("CREATE TABLE ICX_NODE_B1_TX (ID INTEGER) DISTRIBUTE ON RANDOM");
    const count = async (): Promise<number> => Number(((await c.query("SELECT COUNT(*) AS N FROM ICX_NODE_B1_TX", undefined, arr)).rows[0] as unknown as unknown[])[0]);
    const ins = await c.transaction(async (t) => t.query("INSERT INTO ICX_NODE_B1_TX VALUES (1)"));
    check(ins.command.startsWith("INSERT") && ins.rowCount === 1, "the command tag of an INSERT is in Result.command", ins.command);
    check(await count() === 1, "transaction() commits: one row");
    await rejects(() => c.transaction(async (t) => { await t.execute("INSERT INTO ICX_NODE_B1_TX VALUES (2)"); throw new Error("block failed"); }), (e) => e.message === "block failed",
      "an exception in the block propagates");
    check(await count() === 1, "transaction() rolls back on an exception: still one row");
    await rejects(() => c.transaction(async (t) => { await t.execute("INSERT INTO ICX_NODE_B1_TX VALUES (3)"); await t.commit(); }), (e) => /inside transaction/.test(e.message),
      "commit() inside the block is refused");
    check(await count() === 1, "the refused commit left nothing committed: still one row");
    await rejects(() => c.transaction(async (t) => { await t.execute("INSERT INTO ICX_NODE_B1_TX VALUES (4)"); await t.execute("COMMIT"); }), (e) => /inside transaction/.test(e.message),
      "COMMIT as SQL text inside the block is refused");
    check(await count() === 1, "still one row after the refused COMMIT text");
    await rejects(() => c.transaction(async (t) => { await t.execute("INSERT INTO ICX_NODE_B1_NO_SUCH VALUES (1)").catch(() => undefined); }), (e) => e instanceof TransactionRolledBackError,
      "a swallowed failed statement ends in TransactionRolledBackError");
    check(await count() === 1, "and nothing was committed: still one row");

    // ---- pool stats
    console.log(" Pool");
    const pool = new Pool({ ...opts, max: 1, acquireTimeout: 400 });
    try {
      const a = await pool.acquire();
      await a.transaction(async (t) => { check(t === a, "transaction() on a pooled connection gives the lease"); });
      await rejects(() => pool.acquire(), (e) => /no pool connection was free/.test(e.message), "a second acquire times out");
      const st = pool.stats();
      check(st.size === 1 && st.inUse === 1 && st.waits === 1 && st.timeouts === 1, "pool.stats() counts the wait and the timeout", JSON.stringify(st));
      await pool.release(a);
      check(pool.stats().idle === 1, "the released connection is idle", JSON.stringify(pool.stats()));
    } finally {
      await pool.end();
    }
  } finally {
    await drop();
    const left = (await c.query(`SELECT COUNT(*) FROM _v_table WHERE tablename LIKE 'ICX\\_NODE\\_B1\\_%' AND schema = '${S}'`, undefined, arr)).rows[0] as unknown as unknown[];
    const leftV = (await c.query(`SELECT COUNT(*) FROM _v_view WHERE viewname LIKE 'ICX\\_NODE\\_B1\\_%' AND schema = '${S}'`, undefined, arr)).rows[0] as unknown as unknown[];
    check(Number(left[0]) === 0 && Number(leftV[0]) === 0, "no ICX_NODE_B1_ object is left", `${String(left[0])} tables, ${String(leftV[0])} views`);
    await c.close();
  }
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exitCode = fail ? 1 : 0;
}
main().catch((e: unknown) => { console.log("ERROR", e); process.exit(1); });

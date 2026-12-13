// Live run of the catalog extension (batch A). Env: SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB,
// SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD. Creates ICX_NODE_* objects and drops them.
import { Catalog, connect, type Connection } from "../src/index";

let S = "";
async function main(): Promise<void> {
  const hosts = (process.env.SMARTWIRE_TEST_HOSTS ?? "").split(",").filter(Boolean);
  for (const host of hosts) {
    const c: Connection = await connect({ host, port: 5480, database: process.env.SMARTWIRE_TEST_DB ?? "", user: process.env.SMARTWIRE_TEST_USER ?? "", password: process.env.SMARTWIRE_TEST_PASSWORD });
    const cat = new Catalog(c);
    console.log("== version", (await cat.version()).join("."));
    S = String(((await c.query("SELECT CURRENT_SCHEMA", undefined, { rowMode: "array" })).rows[0] as unknown as unknown[])[0]);
    console.log("schema", S);
    const drop = async (): Promise<void> => {
      for (const sql of [`DROP VIEW ICX_NODE_V`, `DROP TABLE ICX_NODE_E`, `DROP TABLE ICX_NODE_T`, ]) {
        try { await c.execute(sql); } catch { /* not there */ }
      }
    };
    await drop();
    try {
      await c.execute(`CREATE TABLE ICX_NODE_T (ID INTEGER, NAME VARCHAR(20)) DISTRIBUTE ON (ID)`);
      await c.execute(`CREATE VIEW ICX_NODE_V AS SELECT ID FROM ICX_NODE_T`);
      await c.execute(`CREATE EXTERNAL TABLE ICX_NODE_E (ID INTEGER, NAME VARCHAR(20)) USING (DATAOBJECT('/tmp/icx_node_e.csv') DELIMITER ';' NULLVALUE 'NA' SKIPROWS 1 MAXERRORS 5)`);
      const show = (n: string, rows: unknown[]): void => console.log(`${n}: ${rows.length} rows`);
      show("tableSizes", await cat.tableSizes({ schemaPattern: S }));
      show("sessions", await cat.sessions());
      show("runningQueries", await cat.runningQueries());
      show("queryHistory", await cat.queryHistory({ userPattern: process.env.SMARTWIRE_TEST_USER }));
      show("users", await cat.users());
      show("groups", await cat.groups());
      show("groupMembers", await cat.groupMembers());
      show("functions", await cat.functions());
      show("aggregates", await cat.aggregates());
      show("objects", await cat.objects({ schemaPattern: S }));
      show("externalTable", await cat.externalTable({ schema: S, relation: "ICX_NODE_E" }));
      console.log((await cat.ddlExternalTable({ schema: S, relation: "ICX_NODE_E" })).join("\n"));
      console.log("-- export filtered");
      for (const k of ["external_table", "view"]) console.log(k, (await cat.exportDdl(S, { objects: [k] })).join("\n"));
      try { await cat.exportDdl("ICX_NODE_NOPE"); console.log("FAIL no error"); } catch (e) { console.log("missing schema ->", (e as Error).message); }
    } finally {
      await drop();
      await c.close();
    }
  }
}
main().catch((e: unknown) => { console.log("ERROR", e); process.exit(1); });

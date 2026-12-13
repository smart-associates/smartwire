// The catalog extension (CATALOG-AND-LOAD.md sections 3 to 5): the ten list
// functions, externalTable, ddlExternalTable and exportDdl. The host here
// answers by the SQL text; the order of an export comes from the file.

import { strict as assert } from "node:assert";
import * as fs from "node:fs";
import { describe, it } from "node:test";
import { Catalog, CatalogError } from "../src/index";
import { buildQuery, shippedCatalogQueriesPath, type CatalogHost } from "../src/catalog";

type Doc = { queries: { key: string; columns: string[]; min_nps: string | null; max_nps: string | null }[]; ddl: { export: { order: Record<string, unknown>[] } } };
const doc = (): Doc => JSON.parse(fs.readFileSync(shippedCatalogQueriesPath(), "utf8")) as Doc;
const rowOf = (key: string): { sql: string; columns: string[] } => {
  const d = doc();
  const q = d.queries.find((x) => x.key === key)!;
  return { sql: JSON.stringify(q), columns: q.columns };
};

interface Answer { columns: string[]; rows: unknown[][] }
interface Seen { sql: string; values: unknown[] }

/** Answers the version, then the first rule whose regex matches the SQL. No rule: an error. */
function fake(version: string, rules: [RegExp, Answer][], seen: Seen[] = []): CatalogHost {
  return {
    query: (sql, params) => {
      if (sql === "SELECT identifier_case") return Promise.resolve({ columns: [{ name: "IDENTIFIER_CASE" }], rows: [["UPPERCASE"]] });
      seen.push({ sql, values: [...(params ?? [])] });
      const r = /version\(\)/i.test(sql) ? { columns: ["VERSION"], rows: [[version]] } : rules.find(([re]) => re.test(sql))?.[1];
      if (r === undefined) return Promise.reject(new Error(`no answer for: ${sql}`));
      return Promise.resolve({ columns: r.columns.map((name) => ({ name })), rows: r.rows });
    },
  };
}
const V11 = "Release 11.2.1.10 [Build 300]";
const V72 = "Release 7.2.1.11-P2 [Build 7]";
const SCHEMA: Answer = { columns: ["DATABASE", "SCHEMA", "OWNER", "SCHEMAID"], rows: [["DB1", "MY_S", "ADMIN", "300000"]] };
// The export lists the views with the query plain_views: it has the column OBJTYPE and keeps only OBJTYPE = 'VIEW'.
const viewList = (rows: [string, string][]): Answer => ({ columns: ["DATABASE", "SCHEMA", "VIEWNAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID"], rows: rows.map(([n, o]) => ["DB1", "MY_S", n, "VIEW", "ADMIN", null, o]) });
const none = (cols: string[]): Answer => ({ columns: cols, rows: [] });

describe("catalog extension: the list functions run the SQL of the file", () => {
  const cases: [string, (c: Catalog) => Promise<unknown>, string, Record<string, string | number>][] = [
    ["table_sizes", (c) => c.tableSizes({ schemaPattern: "S1", tablePattern: "T%" }), "table_sizes", { schema_pattern: "S1", table_pattern: "T%" }],
    ["sessions", (c) => c.sessions({ userPattern: "U1" }), "sessions", { user_pattern: "U1" }],
    ["running_queries", (c) => c.runningQueries(), "running_queries", {}],
    ["query_history", (c) => c.queryHistory({ userPattern: "U1", databasePattern: "DB1" }), "query_history", { user_pattern: "U1", database_pattern: "DB1" }],
    ["users", (c) => c.users({ userPattern: "U%" }), "users", { user_pattern: "U%" }],
    ["groups", (c) => c.groups(), "groups", {}],
    ["group_members", (c) => c.groupMembers({ groupPattern: "G1", userPattern: "U1" }), "group_members", { group_pattern: "G1", user_pattern: "U1" }],
    ["functions", (c) => c.functions({ functionPattern: "F%", minObjid: 0 }), "functions", { function_pattern: "F%", min_objid: 0 }],
    ["aggregates", (c) => c.aggregates({ aggregatePattern: "A%", database: "DB2" }), "aggregates", { aggregate_pattern: "A%", database: "DB2" }],
    ["objects", (c) => c.objects({ objectPattern: "O%", objtypePattern: "VIEW" }), "objects", { object_pattern: "O%", objtype_pattern: "VIEW" }],
    ["external_table", (c) => c.externalTable({ schema: "S1", relation: "E1" }), "external_table", { schema: "S1", relation: "E1" }],
  ];
  for (const [name, call, key, params] of cases) {
    it(`${name}: sends the SQL and the values of its row and returns the rows`, async () => {
      const seen: Seen[] = [];
      const cols = rowOf(key).columns;
      const answer: Answer = { columns: cols, rows: [cols.map((_, i) => `v${i}`)] };
      const cat = new Catalog(fake(V11, [[/./, answer]], seen));
      const got = (await call(cat)) as Record<string, unknown>[];
      const q = (new Catalog(fake(V11, []), undefined) as unknown as { doc: { queries: Parameters<typeof buildQuery>[0][] } }).doc.queries.find((x) => x.key === key)!;
      const want = buildQuery(q, params);
      assert.deepEqual(seen[seen.length - 1], { sql: want.sql, values: want.values });
      assert.equal(got.length, 1);
      assert.deepEqual(Object.keys(got[0]), cols);
    });
  }

  it("an empty list is a valid answer; no such external table is an error", async () => {
    const rowsOf = (key: string): Answer => none(rowOf(key).columns);
    const cat = new Catalog(fake(V11, [[/_v_session/, rowsOf("sessions")], [/_v_external/, rowsOf("external_table")]]));
    assert.deepEqual(await cat.sessions(), []);
    await assert.rejects(cat.externalTable({ schema: "S1", relation: "NONE" }), (e: unknown) => e instanceof CatalogError && /no such object/.test(e.message));
    await assert.rejects(cat.ddlExternalTable({ schema: "S1", relation: "NONE" }), (e: unknown) => e instanceof CatalogError && /no external_table/.test(e.message));
  });
});

describe("catalog extension: exportDdl", () => {
  /** A host for two views: the list, and the definition by the view name that is bound. */
  function viewHost(list: Answer, seen: Seen[] = [], defs: Record<string, string> = { VA: "SELECT ID FROM VB;", VB: "SELECT ID FROM T;" }): CatalogHost {
    return {
      query: (sql, params) => {
        if (sql === "SELECT identifier_case") return Promise.resolve({ columns: [{ name: "IDENTIFIER_CASE" }], rows: [["UPPERCASE"]] });
        seen.push({ sql, values: [...(params ?? [])] });
        let r: Answer;
        if (/version\(\)/i.test(sql)) r = { columns: ["VERSION"], rows: [[V11]] };
        else if (/_v_schema/.test(sql)) r = SCHEMA;
        else if (/definition/i.test(sql)) {
          const name = (params as string[]).find((p) => p in defs);
          r = { columns: ["DATABASE", "SCHEMA", "VIEWNAME", "OWNER", "DESCRIPTION", "DEFINITION", "OBJTYPE"], rows: name === undefined ? [] : [["DB1", "MY_S", name, "ADMIN", null, defs[name], "VIEW"]] };
        } else if (/_v_view/.test(sql)) r = list;
        else r = none([]);
        return Promise.resolve({ columns: r.columns.map((name) => ({ name })), rows: r.rows });
      },
    };
  }

  it("the views come in OBJID order (as numbers: 9 before 10) and the schema is escaped for LIKE", async () => {
    const seen: Seen[] = [];
    const cat = new Catalog(viewHost(viewList([["VA", "10"], ["VB", "9"]]), seen));
    const got = await cat.exportDdl("MY_S", { objects: ["view"] });
    assert.deepEqual(got, ['CREATE OR REPLACE VIEW "MY_S"."VB" AS\nSELECT ID FROM T;', 'CREATE OR REPLACE VIEW "MY_S"."VA" AS\nSELECT ID FROM VB;']);
    const list = seen.find((s) => /FROM _v_view WHERE/.test(s.sql) && !/definition/i.test(s.sql))!;
    assert.ok(list.values.includes("MY\\_S"), JSON.stringify(list.values));
  });

  it("the order of the kinds is DATA: a changed rule_order changes the export", async () => {
    // Both lists are empty, so the export is empty: the order is the order of the list calls.
    const order = async (d: Doc): Promise<string[]> => {
      const seen: Seen[] = [];
      const cat = new Catalog(fake(V11, [
        [/_v_schema/, SCHEMA], [/FROM _v_view /, viewList([])],
        [/FROM _v_table /, { columns: ["DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID"], rows: [] }],
      ], seen), d);
      assert.deepEqual(await cat.exportDdl("MY_S", { objects: ["view", "table"] }), []);
      return seen.map((s) => /_v_view/.test(s.sql) ? "view" : /_v_table/.test(s.sql) ? "table" : "").filter(Boolean);
    };
    assert.deepEqual(await order(doc()), ["table", "view"]);
    const d = doc();
    for (const r of d.ddl.export.order) if (r.object === "view") r.rule_order = 1; // data only, no code change
    assert.deepEqual(await order(d), ["view", "table"]);
  });

  it("a schema that does not exist is an error, never an empty export", async () => {
    const cat = new Catalog(fake(V11, [[/_v_schema/, none(["DATABASE", "SCHEMA", "OWNER", "SCHEMAID"])]]));
    await assert.rejects(cat.exportDdl("NOPE"), (e: unknown) => e instanceof CatalogError && /no schema "NOPE"/.test(e.message));
  });

  it("a bad schema or a bad objects filter is an error", async () => {
    const cat = new Catalog(viewHost(viewList([])));
    await assert.rejects(cat.exportDdl(""), /schema/);
    await assert.rejects(cat.exportDdl("MY_S", { objects: [] }), /empty list/);
    await assert.rejects(cat.exportDdl("MY_S", { objects: "view" as unknown as string[] }), /list of DDL kinds/);
    await assert.rejects(cat.exportDdl("MY_S", { objects: ["view", "index"] }), /no active row for index/);
    assert.deepEqual(await cat.exportDdl("MY_S", { objects: ["VIEW"] }), []); // upper case is folded
  });

  it("a view that is gone between the list and its DDL stops the export and names it", async () => {
    const cat = new Catalog(viewHost(viewList([["VA", "1"]]), [], {}));
    await assert.rejects(cat.exportDdl("MY_S", { objects: ["view"] }), (e: unknown) => e instanceof CatalogError && /DDL export of view .*view="VA"/.test(e.message));
  });

  it("a guard stops the export and names the object; the export does not skip it", async () => {
    const ext = rowOf("external_table").columns;
    const extRow = ext.map((c) => (c === "format" ? "FIXED" : c === "compress" ? "FALSE" : c === "other_options" ? "NONE" : c === "dataobject_quote" ? "NO" : c === "tablename" ? "E1" : null));
    const cat = new Catalog(fake(V11, [
      [/_v_schema/, SCHEMA],
      [/_v_external/, { columns: ext, rows: [extRow] }],
      [/_v_relation_column/, { columns: rowOf("columns").columns, rows: [rowOf("columns").columns.map(() => "ID")] }],
      [/FROM _v_table WHERE/, { columns: ["DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID"], rows: [["DB1", "MY_S", "E1", "EXTERNAL TABLE", "ADMIN", null, "8"]] }],
    ]));
    await assert.rejects(cat.exportDdl("MY_S", { objects: ["external_table"] }),
      (e: unknown) => e instanceof CatalogError && /DDL export of external_table .*relation="E1"/.test(e.message) && /FIXED/.test(e.message));
  });

  it("a kind whose row needs NPS 11 is not in a 7.2 export (the rows decide, not the code)", async () => {
    const d = doc();
    const row = d.ddl.export.order.find((r) => r.object === "external_table")!;
    row.min_nps = "11";
    const cat = new Catalog(fake(V72, [[/_v_schema/, SCHEMA]]), d);
    await assert.rejects(cat.exportDdl("MY_S", { objects: ["external_table"] }), /no active row for external_table on NPS 7\.2/);
  });
});

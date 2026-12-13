// The catalog API and the DDL reconstruction, after the design of #943 and
// #944: the driver reads catalog-queries.json; it holds no catalog SQL of
// its own. The fixture holds the catalog rows of one run on NPS 11.2 and
// one run on NPS 7.2 (names replaced), and the DDL that the reference
// reader packaging/catalog_queries.py makes from the same rows.

import { strict as assert } from "node:assert";
import * as fs from "node:fs";
import * as path from "node:path";
import { describe, it } from "node:test";
import { Catalog, SmartWireError } from "../src/index";
import { buildQuery, checkCatalogDoc, parseNpsVersion, quoteIdent, shippedCatalogQueriesPath, unsafeFragment, type CatalogHost } from "../src/catalog";

interface Call { sql: string; values: unknown[]; columns: string[]; rows: unknown[][] }
interface Recorded { version: string; calls: Call[]; ddl: { kind: string; params: Record<string, string>; statements: string[] }[] }

const pkg = path.dirname(shippedCatalogQueriesPath());
const recorded = JSON.parse(fs.readFileSync(path.join(pkg, "test", "fixtures", "catalog-recorded.json"), "utf8")) as Recorded[];
const shipped = (): { queries: Record<string, unknown>[]; ddl: { objects: Record<string, unknown>[] } } =>
  JSON.parse(fs.readFileSync(shippedCatalogQueriesPath(), "utf8"));

/** A host that answers only the recorded statements. A statement that is not recorded is an error. */
function replay(rec: Recorded, seen: string[] = []): CatalogHost {
  return {
    query: (sql, params) => {
      seen.push(sql);
      const c = rec.calls.find((x) => x.sql === sql && JSON.stringify(x.values) === JSON.stringify(params ?? []));
      if (c === undefined) return Promise.reject(new Error(`not recorded: ${sql} ${JSON.stringify(params)}`));
      return Promise.resolve({ columns: c.columns.map((name) => ({ name })), rows: c.rows });
    },
  };
}

/** A host that gives the version and then the rows that `answer` chooses. */
function host(version: string, answer: (sql: string, params: readonly unknown[]) => { columns: string[]; rows: unknown[][] }, seen: string[] = []): CatalogHost {
  return {
    query: (sql, params) => {
      if (sql === "SELECT identifier_case") return Promise.resolve({ columns: [{ name: "IDENTIFIER_CASE" }], rows: [["UPPERCASE"]] });
      seen.push(sql);
      const r = /version\(\)/i.test(sql) ? { columns: ["VERSION"], rows: [[version]] } : answer(sql, params ?? []);
      return Promise.resolve({ columns: r.columns.map((name) => ({ name })), rows: r.rows });
    },
  };
}

const isCatalogError = (re: RegExp) => (e: unknown): boolean => e instanceof SmartWireError && re.test(e.message);

describe("catalog: the shipped file", () => {
  it("is a byte-equal copy of the master file of the repository", (t) => {
    const master = path.join(pkg, "..", "catalog-queries.json");
    if (!fs.existsSync(master)) return t.skip("no master file: this is not a checkout of the repository");
    assert.ok(fs.readFileSync(master).equals(fs.readFileSync(shippedCatalogQueriesPath())));
  });

  it("is in the files of the npm package", () => {
    const p = JSON.parse(fs.readFileSync(path.join(pkg, "package.json"), "utf8")) as { files: string[] };
    assert.ok(p.files.includes("catalog-queries.json"));
  });

  it("refuses a file of another version, and a file without its parts", () => {
    assert.throws(() => checkCatalogDoc({ ...shipped(), version: 2 }, "x"), isCatalogError(/version 2/));
    assert.throws(() => checkCatalogDoc({ version: 1, queries: [] }, "x"), isCatalogError(/not a catalog-queries file/));
    assert.throws(() => new Catalog(replay(recorded[0]), { version: 1 }), isCatalogError(/not a catalog-queries file/));
  });
});

describe("catalog: the recorded rows of NPS 11.2 and NPS 7.2", () => {
  for (const rec of recorded) {
    const v = parseNpsVersion(rec.version).join(".");
    it(`NPS ${v}: each DDL equals the DDL of the reference reader`, async () => {
      const cat = new Catalog(replay(rec));
      assert.equal((await cat.version()).join("."), v);
      for (const d of rec.ddl) assert.deepEqual(await cat.ddl(d.kind, d.params), d.statements, `${d.kind} ${JSON.stringify(d.params)}`);
    });

    it(`NPS ${v}: the list calls give rows with lower-case keys`, async () => {
      const cat = new Catalog(replay(rec));
      const tables = await cat.tables({ schemaPattern: "ADMIN", tablePattern: "I970C\\_%" });
      assert.deepEqual(tables.map((r) => r.tablename), ["I970C_P", "I970C_T"]);
      assert.equal(tables[1].description, "issue 970 catalog table");
      const cols = await cat.columns({ schema: "ADMIN", relation: "I970C_T" });
      assert.deepEqual(cols.map((r) => r.attname), ["ID", "NAME", "AMT", "D", "N", "PID", "Mixed Col"]);
      const keys = await cat.keys({ schema: "ADMIN", relation: "I970C_T" });
      assert.deepEqual(keys.primaryKey.map((r) => r.attname), ["ID"]);
      assert.deepEqual(keys.foreignKeys.map((r) => r.pkrelation), ["I970C_P"]);
      assert.deepEqual((await cat.distributionColumns({ schema: "ADMIN", relation: "I970C_T" })).map((r) => r.attname), ["ID"]);
    });

    it(`NPS ${v}: an object that does not exist raises; it is never an empty list`, async () => {
      const cat = new Catalog(replay(rec));
      await assert.rejects(cat.columns({ schema: "ADMIN", relation: "I970C_NO_SUCH" }), isCatalogError(/found no row: no such object/));
      await assert.rejects(cat.ddl("table", { schema: "ADMIN", relation: "I970C_NO_SUCH" }), isCatalogError(/no table .*no such object/));
    });
  }

  it("a failed read raises, and the next call reads the version again", async () => {
    let fail = true;
    const seen: string[] = [];
    const inner = replay(recorded[0], seen);
    const cat = new Catalog({ query: (sql, params, options) => (fail ? Promise.reject(new Error("the link is down")) : inner.query(sql, params, options)) });
    await assert.rejects(cat.tables(), /the link is down/);
    fail = false;
    assert.equal((await cat.version())[0], 11);
    await cat.version();
    assert.equal(seen.filter((s) => /version\(\)/i.test(s)).length, 1, "a good version is read one time");
  });
});

describe("catalog: the rules of the file decide", () => {
  it("an inserted row with a version range wins on that version only", async () => {
    const doc = shipped();
    const base = doc.queries.find((q) => q.key === "databases") as Record<string, unknown>;
    doc.queries.push({ ...base, rule_order: 5, min_nps: "11", max_nps: null, sql: "SELECT database FROM _v_new_database WHERE database LIKE :database_pattern" });
    for (const [version, view] of [["Release 11.2.1.10 [Build 300]", "_v_new_database"], ["Release 7.2.1.11-P2 [Build 7]", "_v_database"]]) {
      const seen: string[] = [];
      const cat = new Catalog(host(version, () => ({ columns: ["DATABASE"], rows: [["A"]] }), seen), doc);
      assert.deepEqual(await cat.databases(), [{ database: "A" }]);
      assert.ok(seen[1].includes(`FROM ${view} `), seen[1]);
    }
  });

  it("a max_nps bound compares on its own length: '7.2' holds 7.2.1.11", async () => {
    const doc = shipped();
    const base = doc.queries.find((q) => q.key === "databases") as Record<string, unknown>;
    doc.queries.push({ ...base, rule_order: 5, max_nps: "7.2", sql: "SELECT database FROM _v_old WHERE database LIKE :database_pattern" });
    const seen: string[] = [];
    await new Catalog(host("Release 7.2.1.11-P2 [Build 7]", () => ({ columns: ["DATABASE"], rows: [] }), seen), doc).databases();
    assert.ok(seen[1].includes("_v_old"), seen[1]);
    const seen11: string[] = [];
    await new Catalog(host("Release 11.2.1.10", () => ({ columns: ["DATABASE"], rows: [] }), seen11), doc).databases();
    assert.ok(seen11[1].includes("_v_database"), seen11[1]);
  });

  it("a row that is not active is not used; no active row raises", async () => {
    const doc = shipped();
    for (const q of doc.queries) if (q.key === "synonyms") q.is_active = false;
    const cat = new Catalog(host("Release 11.2.1.10", () => ({ columns: [], rows: [] })), doc);
    await assert.rejects(cat.synonyms(), isCatalogError(/no active row for query 'synonyms' on NPS 11\.2\.1\.10/));
    await assert.rejects(cat.run("no_such_key"), isCatalogError(/no active row/));
    await assert.rejects(cat.ddl("index", {}), isCatalogError(/no active row for DDL object 'index'/));
  });

  it("a guard of the file refuses the DDL of an external table", async () => {
    const rec = recorded[0];
    const inner = replay(rec);
    const cat = new Catalog({
      query: async (sql, params, options) => {
        const r = await inner.query(sql, params, options);
        const i = r.columns.findIndex((c) => c.name === "OBJTYPE");
        return i < 0 ? r : { columns: r.columns, rows: (r.rows as unknown[][]).map((row) => row.map((x, j) => (j === i ? "EXTERNAL TABLE" : x))) };
      },
    });
    await assert.rejects(cat.ddl("table", { schema: "ADMIN", relation: "I970C_P" }), isCatalogError(/objtype is "?'?EXTERNAL TABLE.*only a permanent table/));
  });

  it("two object rows never give the DDL of one of them", async () => {
    const inner = replay(recorded[0]);
    const cat = new Catalog({
      query: async (sql, params, options) => {
        const r = await inner.query(sql, params, options);
        return / FROM _v_synonym WHERE schema = \?/.test(sql) ? { columns: r.columns, rows: [...r.rows, ...r.rows] } : r;
      },
    });
    await assert.rejects(cat.ddl("synonym", { schema: "ADMIN", synonym: "I970C_S" }), isCatalogError(/2 object rows, not 1/));
  });
});

describe("catalog: a catalog value never ends its place in the DDL text", () => {
  /** The recorded host, with one cell of the answer of one view replaced. */
  const withCell = (view: RegExp, column: string, value: string, where?: (row: unknown[], columns: string[]) => boolean): CatalogHost => {
    const inner = replay(recorded[0]);
    return {
      query: async (sql, params, options) => {
        const r = await inner.query(sql, params, options);
        const names = r.columns.map((c) => c.name);
        const i = names.indexOf(column);
        if (!view.test(sql) || i < 0) return r;
        return { columns: r.columns, rows: (r.rows as unknown[][]).map((row) => (where === undefined || where(row, names) ? row.map((x, j) => (j === i ? value : x)) : row)) };
      },
    };
  };
  const refused = isCatalogError(/is refused: .*could end its place in the DDL text/);
  const t = recorded[0].ddl[1].params; // the table I970C_T, with its database

  it("a column default with a second statement is refused", async () => {
    const def = (value: string): Catalog => new Catalog(withCell(/_v_relation_column/, "COLDEFAULT", value, (row, names) => row[names.indexOf("ATTNAME")] === "NAME"));
    await assert.rejects(def("0); DROP TABLE X; --").ddl("table", t), refused);
    await assert.rejects(def("0;").ddl("table", t), refused, "a default is not the end of a statement: no ';' at its end");
    await assert.rejects(def("'open").ddl("table", t), refused);
    await assert.rejects(def("1 -- rest").ddl("table", t), refused);
    await assert.rejects(def("1 /* rest").ddl("table", t), refused);
    // A ';' inside a literal is text, and stays.
    const ok = await def("'a;b''c'").ddl("table", t);
    assert.ok(ok[0].includes(`"NAME" CHARACTER VARYING(40) DEFAULT 'a;b''c',`), ok[0]);
  });

  it("a type text with a second statement is refused", async () => {
    const cat = new Catalog(withCell(/_v_relation_column/, "FORMAT_TYPE", "INTEGER); DROP TABLE X; CREATE TABLE Y (A INTEGER"));
    await assert.rejects(cat.ddl("table", t), refused);
  });

  it("a view definition can end with one ';', and no second statement follows it", async () => {
    const v = { schema: "ADMIN", view: "I970C_V" };
    const view = (value: string): Catalog => new Catalog(withCell(/_v_view/, "DEFINITION", value));
    assert.deepEqual(await view("SELECT ';' AS A; \n").ddl("view", v), ['CREATE OR REPLACE VIEW "ADMIN"."I970C_V" AS\nSELECT \';\' AS A; \n']);
    await assert.rejects(view("SELECT 1; DROP TABLE X;").ddl("view", v), refused);
    await assert.rejects(view("SELECT 1; DROP TABLE X").ddl("view", v), refused);
  });

  it("a materialized, system or management view is refused: no CREATE VIEW for it", async () => {
    // _v_view lists these kinds for an ADMIN user (live 2026-12-13).
    for (const objtype of ["MATERIALIZED VIEW", "SYSTEM VIEW", "MANAGEMENT VIEW"]) {
      const cat = new Catalog(withCell(/_v_view/, "OBJTYPE", objtype));
      await assert.rejects(cat.ddl("view", { schema: "ADMIN", view: "I970C_V" }), /not rendered as CREATE VIEW/);
    }
  });

  it("a procedure body with END_PROC is refused; a ';' in a body is not", async () => {
    const proc = (body: string): Catalog => new Catalog(host("Release 11.2.1.10", () => ({
      columns: ["DATABASE", "SCHEMA", "PROCEDURE", "PROCEDURESIGNATURE", "ARGUMENTS", "RETURNS", "EXECUTEDASOWNER", "DESCRIPTION", "PROCEDURESOURCE", "OWNER", "OBJID", "VARARGS"],
      rows: [["DB1", "ADMIN", "P1", "P1(INTEGER)", "(INTEGER)", "INTEGER", false, null, body, "OWNER1", 300001, false]],
    })));
    const p = { schema: "ADMIN", procedure: "P1", arguments: "(INTEGER)" };
    const ddl = await proc("\nBEGIN\n  RETURN 1;\nEND;\n").ddl("procedure", p);
    assert.ok(/BEGIN_PROC\nBEGIN\n {2}RETURN 1;\nEND;\nEND_PROC;$/.test(ddl[0]), ddl[0]);
    await assert.rejects(proc("\nBEGIN RETURN 1; END;\nend_proc; DROP TABLE X; BEGIN_PROC\n").ddl("procedure", p), refused);
  });

  it("the rules of the check", () => {
    assert.equal(unsafeFragment("'a;b' \"c;d\" /* e;f */ -- g;h\n 1", false), undefined);
    assert.equal(unsafeFragment("'it''s' \"a\"\"b\"", false), undefined);
    assert.equal(unsafeFragment("SELECT 1 ;  \n", true), undefined);
    assert.match(unsafeFragment("SELECT 1;", false) ?? "", /second statement/);
    assert.match(unsafeFragment("SELECT 1; SELECT 2", true) ?? "", /second statement/);
    assert.match(unsafeFragment("\"open", false) ?? "", /quoted name with no end/);
    assert.match(unsafeFragment("'open''", false) ?? "", /string literal with no end/);
    // Block comments nest on NPS: the text after the inner "*/" is still comment.
    assert.equal(unsafeFragment("1 /* a /* b */ ; */ + 2", false), undefined);
    assert.match(unsafeFragment("1 /* a /* b */ ;", false) ?? "", /block comment with no end/);
    assert.match(unsafeFragment("1 /* a /* b */ */ ; 2", false) ?? "", /second statement/);
    assert.match(unsafeFragment("1 -- x", false) ?? "", /comment that runs to the end/);
    assert.match(unsafeFragment("a\0b", false) ?? "", /NUL/);
  });
});

describe("catalog: the SQL of a query row", () => {
  const row = (key: string): Parameters<typeof buildQuery>[0] => checkCatalogDoc(shipped(), "t").queries.find((q) => q.key === key) as Parameters<typeof buildQuery>[0];

  it("a parameter that is not given takes its default; it is never a NULL bind", () => {
    const { sql, values } = buildQuery(row("tables"), { schemaPattern: null, tablePattern: undefined });
    assert.ok(!sql.includes(":") && sql.includes(" FROM _v_table "), sql);
    assert.deepEqual(values, ["%", "%", "%", 200000]);
  });

  it("the database is a quoted identifier in the text; the values are bound", () => {
    const { sql, values } = buildQuery(row("columns"), { database: 'My"Db', schema: "S'1", relation: "T" });
    assert.ok(sql.includes(' FROM "My""Db".._v_relation_column '), sql);
    assert.deepEqual(values, ["S'1", "T"]);
    assert.ok(!sql.includes("S'1"));
    assert.equal(quoteIdent('a"b'), '"a""b"');
    assert.throws(() => quoteIdent("a\0b"), isCatalogError(/./));
  });

  it("camelCase and snake_case names are the same parameter", () => {
    assert.deepEqual(buildQuery(row("tables"), { schema_pattern: "A" }), buildQuery(row("tables"), { schemaPattern: "A" }));
  });

  it("a missing required parameter, an unknown parameter and an empty database raise", () => {
    assert.throws(() => buildQuery(row("columns"), { schema: "A" }), isCatalogError(/needs the parameter 'relation'/));
    assert.throws(() => buildQuery(row("columns"), { schema: "A", relation: "T", table: "T" }), isCatalogError(/has no parameter table/));
    assert.throws(() => buildQuery(row("columns"), { database: "", schema: "A", relation: "T" }), isCatalogError(/identifier 'database' is empty/));
    assert.throws(() => buildQuery(row("tables"), { minObjid: "1; DROP TABLE T" }), isCatalogError(/must be an integer/));
    assert.throws(() => buildQuery(row("tables"), { schemaPattern: {} as unknown as string }), isCatalogError(/must be a string or a number/));
  });

  it("allDatabases reads the cross-database view; with a database it raises", () => {
    assert.ok(buildQuery(row("tables"), {}, true).sql.includes(" FROM _v_table_xdb "));
    assert.throws(() => buildQuery(row("tables"), { database: "D" }, true), isCatalogError(/not both/));
    assert.throws(() => buildQuery(row("columns"), { schema: "A", relation: "T" }, true), isCatalogError(/no cross-database view/));
  });

  it("the version text of both appliances", () => {
    assert.deepEqual(parseNpsVersion("Release 7.2.1.11-P2 [Build 7]"), [7, 2, 1, 11]);
    assert.deepEqual(parseNpsVersion("Release 11.2.1.10 [Build 300]"), [11, 2, 1, 10]);
    assert.throws(() => parseNpsVersion("no number"), isCatalogError(/no NPS version/));
  });
});

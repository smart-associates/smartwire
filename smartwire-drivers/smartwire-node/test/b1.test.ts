// Batch B1 of CATALOG-AND-LOAD.md: names (5.1), render hardening (#944) with
// nested block comments, the NULL literal, and the small API of section 6
// (transaction(), onConnect, pool stats). Every guard has a test that makes
// it fire.

import { strict as assert } from "node:assert";
import * as fs from "node:fs";
import { describe, it } from "node:test";
import { Catalog, CatalogError, CatalogNotFoundError, connect, Pool, SmartWireError, TransactionRolledBackError, type Connection } from "../src/index";
import { foldName, renderDdl, shippedCatalogQueriesPath, unsafeFragment, type CatalogDoc, type CatalogHost } from "../src/catalog";
import { endsTransaction, firstKeyword, renderParams, setsDatestyle, statementCount, txEndStatements } from "../src/sql";
import { C, E, FakeNps, T, D, Z, target, until, type FakeSession } from "./fakenps";

const doc = (): CatalogDoc => JSON.parse(fs.readFileSync(shippedCatalogQueriesPath(), "utf8")) as CatalogDoc;
const quiet = { warn: (): void => undefined };

// ---- names -----------------------------------------------------------------------

interface Seen { sql: string; values: unknown[] }
const V11 = "Release 11.2.1.10 [Build 300]";

/** Answers the version, identifier_case (as given), and then the first rule whose regex matches the SQL. */
function host(identifierCase: string, rules: [RegExp, { columns: string[]; rows: unknown[][] }][], seen: Seen[]): CatalogHost {
  return {
    query: (sql, params) => {
      seen.push({ sql, values: [...(params ?? [])] });
      let r: { columns: string[]; rows: unknown[][] } | undefined;
      if (/version\(\)/i.test(sql)) r = { columns: ["VERSION"], rows: [[V11]] };
      else if (sql === "SELECT identifier_case") r = { columns: ["IDENTIFIER_CASE"], rows: [[identifierCase]] };
      else r = rules.find(([re]) => re.test(sql))?.[1];
      if (r === undefined) return Promise.reject(new Error(`no answer for: ${sql}`));
      return Promise.resolve({ columns: r.columns.map((name) => ({ name })), rows: r.rows });
    },
  };
}
const q = (key: string): { columns: string[] } => ({ columns: (doc().queries.find((x) => x.key === key) as unknown as { columns: string[] }).columns });
const empty = (key: string): { columns: string[]; rows: unknown[][] } => ({ ...q(key), rows: [] });
const oneRow = (key: string): { columns: string[]; rows: unknown[][] } => ({ ...q(key), rows: [q(key).columns.map(() => "x")] });
const idQueries = (seen: Seen[]): number => seen.filter((s) => s.sql === "SELECT identifier_case").length;

describe("names: foldName", () => {
  const d = doc();
  it("a plain name folds to the case of the server", () => {
    assert.equal(foldName(d, "UPPERCASE", "admin"), "ADMIN");
    assert.equal(foldName(d, "LOWERCASE", "ADMIN_T"), "admin_t");
    assert.equal(foldName(d, "UPPERCASE", "i943_t%"), "I943_T%");
  });

  it("a character with no single-character form stays: ß is not SS", () => {
    assert.equal(foldName(d, "UPPERCASE", "icx_straße"), "ICX_STRAßE");
    assert.equal(foldName(d, "LOWERCASE", "İX"), "İx"); // the lower case of a dotted capital I has two characters
  });

  it("a name in double quotes keeps its case; \"\" is one quote; a single quote is a normal character", () => {
    assert.equal(foldName(d, "UPPERCASE", '"MixedCase"'), "MixedCase");
    assert.equal(foldName(d, "UPPERCASE", '"a""b"'), 'a"b');
    assert.equal(foldName(d, "UPPERCASE", "\"O'Brien\""), "O'Brien");
    assert.equal(foldName(d, undefined, '"x y"'), "x y", "a quoted name needs no identifier_case");
  });

  it("a name that starts with a double quote and is not complete is an error", () => {
    for (const bad of ['"abc', '"a"b"', '"', '"abc""']) assert.throws(() => foldName(d, "UPPERCASE", bad), /not complete/, bad);
  });

  it("an unknown identifier_case is an error, never a guess; a name that is not text is an error", () => {
    assert.throws(() => foldName(d, "MIXEDCASE", "abc"), /no active identifier_folds row/);
    assert.throws(() => foldName(d, undefined, "abc"), /no active identifier_folds row/);
    assert.throws(() => foldName(d, "UPPERCASE", 5), /must be text/);
    assert.throws(() => foldName(d, "UPPERCASE", null), /must be text/);
  });

  it("the fold is data: an inactive row is not used, a new row changes the result", () => {
    const x = doc();
    for (const r of x.identifier_folds!.rows) if (r.identifier_case === "UPPERCASE") r.is_active = false;
    assert.throws(() => foldName(x, "UPPERCASE", "abc"), /no active identifier_folds row/);
    x.identifier_folds!.rows.push({ rule_order: 5, is_active: true, identifier_case: "UPPERCASE", fold: "lower" });
    assert.equal(foldName(x, "UPPERCASE", "ABC"), "abc");
  });
});

describe("names: the named functions of the catalog", () => {
  it("a plain lower-case name finds the upper-case object: the values bound are folded", async () => {
    const seen: Seen[] = [];
    const cat = new Catalog(host("UPPERCASE", [[/_v_relation_column/, empty("columns")]], seen));
    await assert.rejects(cat.columns({ schema: "admin", relation: "icx_straße" }), CatalogNotFoundError);
    const sent = seen.find((s) => /_v_relation_column/.test(s.sql))!;
    assert.deepEqual(sent.values, ["ADMIN", "ICX_STRAßE"]);
  });

  it("the identifier_case is read once for each connection, and a quoted call reads none", async () => {
    const seen: Seen[] = [];
    const h = host("UPPERCASE", [[/_v_database/, empty("databases")], [/_v_table /, empty("tables")]], seen);
    const cat = new Catalog(h);
    await cat.databases({ databasePattern: "sales%" });
    await cat.tables({ tablePattern: "t%" });
    assert.equal(idQueries(seen), 1);
    await new Catalog(h).databases({ databasePattern: "x" }); // the same connection, another Catalog object
    assert.equal(idQueries(seen), 1, "one read for the connection, not for the Catalog object");
    const seen2: Seen[] = [];
    await new Catalog(host("UPPERCASE", [[/_v_table /, empty("tables")]], seen2)).tables({ schemaPattern: '"Mixed"', tablePattern: '"t_1"', objtypePattern: "table" });
    assert.equal(idQueries(seen2), 0, "a fully quoted call sends no identifier_case query");
    const sent = seen2.find((s) => /_v_table /.test(s.sql))!;
    assert.ok(sent.values.includes("Mixed") && sent.values.includes("t_1"), JSON.stringify(sent.values));
    assert.ok(sent.values.includes("table"), "an object type is not a name: it stays as it is");
  });

  it("a LOWERCASE server folds to lower case", async () => {
    const seen: Seen[] = [];
    await new Catalog(host("LOWERCASE", [[/_v_table /, empty("tables")]], seen)).tables({ tablePattern: "ABC%" });
    assert.ok(seen.find((s) => /_v_table /.test(s.sql))!.values.includes("abc%"));
  });

  it("an unknown identifier_case is an error and sends no catalog query; the failed read is not cached", async () => {
    const seen: Seen[] = [];
    const cat = new Catalog(host("MIXEDCASE", [[/_v_table /, empty("tables")]], seen));
    await assert.rejects(cat.tables({ tablePattern: "abc" }), /no active identifier_folds row/);
    assert.equal(seen.filter((s) => /_v_table /.test(s.sql)).length, 0);
    await assert.rejects(cat.tables({ tablePattern: "abc" }), /no active identifier_folds row/);
    assert.equal(idQueries(seen), 2, "a failed read is read again");
  });

  it("the generic run() does not fold", async () => {
    const seen: Seen[] = [];
    await new Catalog(host("UPPERCASE", [[/_v_table /, empty("tables")]], seen)).run("tables", { tablePattern: "abc" });
    assert.equal(idQueries(seen), 0);
    assert.ok(seen.find((s) => /_v_table /.test(s.sql))!.values.includes("abc"));
  });

  it("every named list function folds its name and pattern parameters", async () => {
    const calls: [string, (c: Catalog) => Promise<unknown>, string][] = [
      ["databases", (c) => c.databases({ databasePattern: "a" }), "A"],
      ["schemas", (c) => c.schemas({ schemaPattern: "a" }), "A"],
      ["tables", (c) => c.tables({ tablePattern: "a" }), "A"],
      ["views", (c) => c.views({ viewPattern: "a" }), "A"],
      ["procedures", (c) => c.procedures({ procedurePattern: "a" }), "A"],
      ["synonyms", (c) => c.synonyms({ synonymPattern: "a" }), "A"],
      ["sequences", (c) => c.sequences({ sequencePattern: "a" }), "A"],
      ["table_sizes", (c) => c.tableSizes({ tablePattern: "a" }), "A"],
      ["sessions", (c) => c.sessions({ userPattern: "a" }), "A"],
      ["query_history", (c) => c.queryHistory({ userPattern: "a" }), "A"],
      ["users", (c) => c.users({ userPattern: "a" }), "A"],
      ["groups", (c) => c.groups({ groupPattern: "a" }), "A"],
      ["group_members", (c) => c.groupMembers({ groupPattern: "a" }), "A"],
      ["functions", (c) => c.functions({ functionPattern: "a" }), "A"],
      ["aggregates", (c) => c.aggregates({ aggregatePattern: "a" }), "A"],
      ["objects", (c) => c.objects({ objectPattern: "a" }), "A"],
      ["external_table", (c) => c.externalTable({ schema: "a", relation: "e" }), "A"],
      ["distribution_columns", (c) => c.distributionColumns({ schema: "a", relation: "e" }), "A"],
      ["organize_columns", (c) => c.organizeColumns({ schema: "a", relation: "e" }), "A"],
    ];
    for (const [key, call, want] of calls) {
      const seen: Seen[] = [];
      const cat = new Catalog(host("UPPERCASE", [[/./, { ...q(key), rows: [q(key).columns.map(() => "x")] }]], seen));
      await call(cat);
      const sent = seen[seen.length - 1];
      assert.ok(sent.values.includes(want), `${key}: ${JSON.stringify(sent.values)}`);
      assert.ok(!sent.values.includes("a"), `${key}: the plain value must not reach the server: ${JSON.stringify(sent.values)}`);
    }
  });

  it("a name with an incomplete quote is an error before any query of the object", async () => {
    const seen: Seen[] = [];
    const cat = new Catalog(host("UPPERCASE", [[/./, oneRow("columns")]], seen));
    await assert.rejects(cat.columns({ schema: '"abc', relation: "t" }), /not complete/);
    assert.equal(seen.filter((s) => /_v_relation_column/.test(s.sql)).length, 0);
  });

  it("ddl() folds the name, the schema and the database; the ARGUMENTS of a procedure stay", async () => {
    const seen: Seen[] = [];
    const cat = new Catalog(host("UPPERCASE", [[/_v_procedure/, empty("procedure_definition")]], seen));
    await assert.rejects(cat.ddl("procedure", { database: "db1", schema: "admin", procedure: "p1", arguments: "(integer)" }), CatalogNotFoundError);
    const sent = seen.find((s) => /_v_procedure/.test(s.sql))!;
    assert.ok(sent.values.includes("ADMIN") && sent.values.includes("P1") && sent.values.includes("(integer)"), JSON.stringify(sent.values));
    assert.ok(/"DB1"\.\._v_procedure/.test(sent.sql), sent.sql);
  });

  it("resolveName() is the one name parser for other readers (the load)", async () => {
    const cat = new Catalog(host("UPPERCASE", [], []));
    assert.equal(await cat.resolveName("my_t"), "MY_T");
    assert.equal(await cat.resolveName('"my_t"'), "my_t");
    await assert.rejects(cat.resolveName('"my_t'), /not complete/);
  });
});

describe("names: exportDdl", () => {
  const schemaRow = (name: string): { columns: string[]; rows: unknown[][] } => ({ columns: ["DATABASE", "SCHEMA", "OWNER", "SCHEMAID"], rows: [["DB1", name, "ADMIN", "300000"]] });
  const rules = (name: string): [RegExp, { columns: string[]; rows: unknown[][] }][] => [[/_v_schema/, schemaRow(name)], [/./, { columns: ["DATABASE"], rows: [] }]];

  it("a plain lower-case schema exports the upper-case one; the quoted form is not found", async () => {
    const seen: Seen[] = [];
    // The list queries answer empty rows with their own columns.
    const h = host("UPPERCASE", [[/_v_schema/, schemaRow("ADMIN")], [/_v_sequence/, empty("sequences")], [/_v_table /, empty("tables")], [/_v_view/, empty("plain_views")],
      [/_v_procedure/, empty("procedures")], [/_v_synonym/, empty("synonyms")]], seen);
    assert.deepEqual(await new Catalog(h).exportDdl("admin"), []);
    assert.ok(seen.find((s) => /_v_schema/.test(s.sql))!.values.includes("ADMIN"));
    await assert.rejects(new Catalog(h).exportDdl('"admin"'), (e: unknown) => e instanceof CatalogNotFoundError && /no schema "admin"/.test(e.message));
  });

  it("the schema check needs the exact name: LIKE can match another schema", async () => {
    const cat = new Catalog(host("UPPERCASE", rules("ADMIN2"), []));
    await assert.rejects(cat.exportDdl("admin"), CatalogNotFoundError);
  });
});

describe("names: keys() of a table that does not exist", () => {
  it("is a not-found error, read from the table query, and no key query is sent", async () => {
    const seen: Seen[] = [];
    const cat = new Catalog(host("UPPERCASE", [[/_v_table /, empty("table")]], seen));
    await assert.rejects(cat.keys({ schema: "admin", relation: "no_such" }), (e: unknown) => e instanceof CatalogNotFoundError && e instanceof CatalogError);
    assert.equal(seen.filter((s) => /_v_relation_keydata/.test(s.sql)).length, 0, "no key query: 'no keys' must not hide a wrong name");
  });

  it("a table with no key gives empty lists, not an error", async () => {
    const cat = new Catalog(host("UPPERCASE", [[/_v_table /, oneRow("table")], [/_v_relation_keydata/, empty("primary_key")]], []));
    assert.deepEqual(await cat.keys({ schema: "admin", relation: "t" }), { primaryKey: [], uniqueKeys: [], foreignKeys: [], referencingKeys: [] });
  });
});

// ---- the NULL literal -------------------------------------------------------------

describe("a NULL value in {f:literal} or {f:ident} is an error", () => {
  const version = [11, 2, 1, 10];
  const row = (over: Record<string, unknown>): Record<string, unknown> => ({ database: "DB1", schema: "S1", viewname: "V1", owner: "O", description: "d", definition: "SELECT 1", objtype: "VIEW", ...over });

  const render = (d: CatalogDoc, over: Record<string, unknown>): Promise<string[]> =>
    renderDdl(d, "view", version, { schema: "S1", view: "V1" }, async () => [row(over)] as never);

  it("a NULL literal is an error, never empty text", async () => {
    const d = doc();
    const rule = d.ddl.objects.find((o) => o.object === "view")!;
    delete (rule.clauses.comment as { if_set?: string }).if_set; // a rule with no if_set meets the NULL
    await assert.rejects(render(d, { description: null }), /DDL field 'description' is NULL and cannot be a literal/);
    assert.match((await render(d, { description: "x" })).join("\n"), /IS 'x'/);
  });

  it("a NULL identifier is an error, never the name \"null\"", async () => {
    await assert.rejects(render(doc(), { viewname: null }), /DDL field 'viewname' is NULL and cannot be an identifier/);
  });

  it("with if_set the clause is left out for a NULL (the rule decides)", async () => {
    const out = await render(doc(), { description: null });
    assert.equal(out.length, 1);
  });
});

// ---- render hardening (#944), nested block comments --------------------------------

describe("render hardening: the fragment check", () => {
  const view = (definition: string): Promise<string[]> =>
    renderDdl(doc(), "view", [11, 2, 1, 10], { schema: "S1", view: "V1" }, async () => [{ database: "DB1", schema: "S1", viewname: "V1", owner: "O", description: null, definition, objtype: "VIEW" }] as never);

  it("refuses a ';' outside literals, text that does not end, a trailing -- comment and a NUL", async () => {
    await assert.rejects(view("SELECT 1; DROP TABLE X;"), /could end its place/);
    await assert.rejects(view("SELECT 1;;"), /could end its place/);
    await assert.rejects(view("SELECT 'a"), /string literal with no end/);
    await assert.rejects(view('SELECT "a'), /quoted name with no end/);
    await assert.rejects(view("SELECT 1 /* x"), /block comment with no end/);
    await assert.rejects(view("SELECT 1 -- x"), /comment that runs to the end/);
    await assert.rejects(view("SELECT 1\0"), /NUL/);
  });

  it("nested block comments are counted: a ';' in the comment is text, a ';' after it is a second statement", async () => {
    const ok = "SELECT 1 /* a /* b */ ; DROP TABLE X; */";
    assert.ok((await view(ok))[0].endsWith(ok + ";") || (await view(ok))[0].includes(ok));
    await assert.rejects(view("SELECT 1 /* a /* b */ */ ; DROP TABLE X;"), /could end its place/);
    // The inner end does not close the comment: the text has no end.
    await assert.rejects(view("SELECT 1 /* a /* b */ ; x"), /block comment with no end/);
  });

  it("unsafeFragment: a trailing -- comment is refused also after a nested comment", () => {
    assert.match(unsafeFragment("1 /* a /* b */ */ -- x", false) ?? "", /comment that runs to the end/);
    assert.equal(unsafeFragment("1 /* a /* b */ */ -- x\n+ 2", false), undefined);
  });

  it("END_PROC in a procedure body is refused in any case and place", async () => {
    const proc = (body: string): Promise<string[]> =>
      renderDdl(doc(), "procedure", [11, 2, 1, 10], { schema: "S1", procedure: "P1", arguments: "(INTEGER)" }, async () => [{
        database: "DB1", schema: "S1", procedure: "P1", proceduresignature: "P1(INTEGER)", arguments: "(INTEGER)", returns: "INTEGER", executedasowner: false,
        description: null, proceduresource: body, owner: "O", objid: 3, varargs: false,
      }] as never);
    for (const bad of ["\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; BEGIN_PROC\n", "\n-- end_proc\n", "\nx := 'End_Proc';\n"]) {
      await assert.rejects(proc(bad), /END_PROC/);
    }
    assert.ok((await proc("\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n"))[0].includes("BEGIN_PROC"));
  });
});

describe("SQL scanners count nested block comments", () => {
  it("firstKeyword reads the word after a nested comment", () => {
    assert.equal(firstKeyword("/* a /* b */ COMMIT */ select 1"), "SELECT");
    assert.equal(firstKeyword("/* a /* b */"), "", "an unterminated comment holds the rest");
  });

  it("codePositions: a '?' and a ';' inside a nested comment are no code", () => {
    assert.equal(renderParams("SELECT /* a /* ? */ ? */ ?", [7]).replace(/\s+/g, " "), "SELECT /* a /* ? */ ? */ 7");
    assert.equal(statementCount("SELECT 1 /* a /* b */ ; */ ; SELECT 2"), 2);
  });

  it("txEndStatements and endsTransaction: a COMMIT inside a nested comment is no COMMIT", () => {
    assert.deepEqual(txEndStatements("SELECT 1 /* a /* b */ COMMIT; */"), [0, 0]);
    assert.deepEqual(txEndStatements("SELECT 1 /* a /* b */ */ ; COMMIT"), [1, 0]);
    assert.equal(endsTransaction("SELECT 1 /* a /* b */ ROLLBACK; */"), false);
    assert.equal(endsTransaction("SELECT 1; ROLLBACK"), true);
  });

  it("setsDatestyle: SET DATESTYLE after a nested comment counts, inside it does not", () => {
    assert.equal(setsDatestyle("/* a /* b */ */ SET DATESTYLE TO SQL"), true);
    assert.equal(setsDatestyle("/* a /* b */ SET DATESTYLE TO SQL */ SELECT 1"), false);
  });
});

// ---- transaction() ------------------------------------------------------------------

/** A fake that answers by the first word, as NPS does in a transaction. */
function txServer(overrides: Record<string, (s: FakeSession) => void> = {}): (sql: string, s: FakeSession) => void {
  let failed = false;
  return (sql, s) => {
    const kw = sql.trim().split(/\s+/)[0].toUpperCase();
    const o = overrides[kw];
    if (o) return o(s);
    if (kw === "BEGIN") { failed = false; return s.write(Buffer.concat([C("BEGIN"), Z()])); }
    if (kw === "ROLLBACK") { failed = false; return s.write(Buffer.concat([C("ROLLBACK"), Z()])); }
    if (kw === "COMMIT") return s.write(Buffer.concat([C(failed ? "ROLLBACK" : "COMMIT"), Z()]));
    if (kw === "BAD") { failed = true; return s.write(Buffer.concat([E("ERROR:  bad statement"), Z()])); }
    if (failed) return s.write(Buffer.concat([C("*ABORT STATE*"), Z()]));
    s.write(Buffer.concat([C("INSERT 0 1"), Z()]));
  };
}
const sent = (f: FakeNps): string[] => f.sessions[0].queries.slice(3);

async function withTx(fn: (c: Connection, f: FakeNps, warns: string[]) => Promise<void>, overrides = {}): Promise<void> {
  const f = await new FakeNps({ onQuery: txServer(overrides) }).start();
  const warns: string[] = [];
  const c = await connect({ ...target(f), logger: { warn: (m) => { warns.push(m); } } });
  try {
    await fn(c, f, warns);
  } finally {
    await c.close();
    await f.stop();
  }
}

describe("transaction()", () => {
  it("commits when the block ends, and gives the value back", async () => {
    await withTx(async (c, f) => {
      const v = await c.transaction(async (t) => { assert.equal(t, c); await t.execute("INSERT INTO t VALUES (1)"); return 42; });
      assert.equal(v, 42);
      assert.deepEqual(sent(f), ["BEGIN", "INSERT INTO t VALUES (1)", "COMMIT"]);
      assert.equal(c.inTransaction, false);
    });
  });

  it("rolls back when the block throws, and the error of the block is the one that the caller gets", async () => {
    await withTx(async (c, f) => {
      await assert.rejects(c.transaction(async (t) => { await t.execute("INSERT INTO t VALUES (1)"); throw new Error("block failed"); }), /block failed/);
      assert.deepEqual(sent(f), ["BEGIN", "INSERT INTO t VALUES (1)", "ROLLBACK"]);
      assert.equal(c.inTransaction, false);
    });
  });

  it("refuses a nested block and sends nothing for it", async () => {
    await withTx(async (c, f) => {
      await c.transaction(async (t) => {
        await assert.rejects(t.transaction(async () => undefined), (e: SmartWireError) => e.sqlstate === "25001" && /nested/.test(e.message));
        assert.deepEqual(sent(f), ["BEGIN"]);
      });
    });
  });

  it("refuses a block while a transaction is open, and sends nothing", async () => {
    await withTx(async (c, f) => {
      await c.begin();
      await assert.rejects(c.transaction(async () => undefined), (e: SmartWireError) => e.sqlstate === "25001" && /already open/.test(e.message));
      assert.deepEqual(sent(f), ["BEGIN"]);
      await c.rollback();
    });
  });

  it("refuses commit(), rollback(), begin() and COMMIT or ROLLBACK text inside the block", async () => {
    await withTx(async (c, f) => {
      await assert.rejects(c.transaction(async (t) => {
        for (const call of [() => t.commit(), () => t.rollback(), () => t.begin(), () => t.execute("COMMIT"), () => t.execute("rollback;"),
          () => t.queryAll("SELECT 1; END"), () => t.execute("/* x */ ABORT")]) {
          await assert.rejects(call(), (e: SmartWireError) => e.sqlstate === "25001", String(call));
        }
        throw new Error("done");
      }), /done/);
      // The only statements on the wire: the block's own BEGIN and its ROLLBACK.
      assert.deepEqual(sent(f), ["BEGIN", "ROLLBACK"]);
    });
  });

  it("a nested-comment COMMIT is only a comment and is not refused", async () => {
    await withTx(async (c) => {
      await c.transaction(async (t) => { await t.execute("INSERT INTO t VALUES (1) /* a /* b */ COMMIT; */"); });
    });
  });

  it("a block that swallowed a failed statement does not commit: TransactionRolledBackError", async () => {
    await withTx(async (c, f) => {
      await assert.rejects(c.transaction(async (t) => { await t.execute("BAD").catch(() => undefined); }),
        (e: unknown) => e instanceof TransactionRolledBackError && e instanceof SmartWireError && e.sqlstate === "40000");
      assert.deepEqual(sent(f), ["BEGIN", "BAD", "ROLLBACK"]);
      assert.equal(c.inTransaction, false);
    });
  });

  it("a failed ROLLBACK after an exception is a warning, and the exception of the block propagates", async () => {
    await withTx(async (c, _f, warns) => {
      await assert.rejects(c.transaction(async () => { throw new Error("block failed"); }), /block failed/);
      assert.equal(warns.filter((w) => /ROLLBACK after a failed transaction block failed/.test(w)).length, 1, warns.join("|"));
    }, { ROLLBACK: (s: FakeSession) => s.write(Buffer.concat([E("ERROR:  rollback refused"), Z()])) });
  });

  it("the block can run again after a block ended (the flag is not stuck)", async () => {
    await withTx(async (c) => {
      await assert.rejects(c.transaction(async () => { throw new Error("one"); }), /one/);
      await c.transaction(async (t) => { await t.execute("INSERT INTO t VALUES (1)"); });
      await c.commit(); // outside a block: allowed again
    });
  });

  it("needs a function and sends nothing otherwise", async () => {
    await withTx(async (c, f) => {
      await assert.rejects(c.transaction(undefined as never), /needs an async function/);
      assert.deepEqual(sent(f), []);
    });
  });

  it("on a pooled connection the block gets the lease, not the raw connection", async () => {
    const f = await new FakeNps({ onQuery: txServer() }).start();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1 });
    try {
      const lease = await pool.acquire();
      let given: Connection | undefined;
      await lease.transaction(async (t) => { given = t; await t.execute("INSERT INTO t VALUES (1)"); });
      assert.equal(given, lease, "the block gets the lease");
      await pool.release(lease);
      // A kept reference to the block's connection is revoked with the lease.
      await assert.rejects(given!.execute("SELECT 1"), /released to its pool/);
    } finally {
      await pool.end();
      await f.stop();
    }
  });
});

// ---- onConnect ----------------------------------------------------------------------

describe("onConnect", () => {
  it("a value that is no function is refused before any network I/O", async () => {
    // Port 1 would refuse a connection: the message proves that no I/O was tried.
    await assert.rejects(connect({ host: "127.0.0.1", port: 1, database: "D", user: "u", onConnect: 5 as never }), /onConnect must be a function.*no connection was opened/);
  });

  it("runs after the login and before connect() returns, with the connection", async () => {
    const f = await new FakeNps({ onQuery: txServer() }).start();
    try {
      let got: Connection | undefined;
      const c = await connect({ ...target(f), logger: quiet, onConnect: async (conn) => { got = conn; await conn.execute("INSERT INTO setup VALUES (1)"); } });
      assert.equal(got, c);
      assert.equal(sent(f)[0], "INSERT INTO setup VALUES (1)");
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("a failure closes the connection and the error goes to the caller", async () => {
    const f = await new FakeNps({ onQuery: txServer() }).start();
    try {
      await assert.rejects(connect({ ...target(f), logger: quiet, onConnect: () => { throw new Error("setup failed"); } }), /setup failed/);
      await until(() => f.sessions[0].closed);
      await assert.rejects(connect({ ...target(f), logger: quiet, onConnect: async () => { throw new Error("async setup failed"); } }), /async setup failed/);
      await until(() => f.sessions[1].closed);
    } finally {
      await f.stop();
    }
  });

  it("a transaction left open is refused, and the connection closes", async () => {
    const f = await new FakeNps({ onQuery: txServer() }).start();
    try {
      await assert.rejects(connect({ ...target(f), logger: quiet, onConnect: (conn) => conn.begin() }),
        (e: SmartWireError) => e.sqlstate === "25001" && /left a transaction open/.test(e.message));
      await until(() => f.sessions[0].closed);
    } finally {
      await f.stop();
    }
  });

  it("a transaction that onConnect ended is fine", async () => {
    const f = await new FakeNps({ onQuery: txServer() }).start();
    try {
      const c = await connect({ ...target(f), logger: quiet, onConnect: async (conn) => { await conn.begin(); await conn.commit(); } });
      assert.equal(c.inTransaction, false);
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("a pool runs it for each connection that it opens", async () => {
    const f = await new FakeNps({ onQuery: txServer() }).start();
    let n = 0;
    const pool = new Pool({ ...target(f), logger: quiet, max: 2, onConnect: () => { n++; } });
    try {
      const a = await pool.acquire();
      const b = await pool.acquire();
      assert.equal(n, 2);
      await pool.release(a);
      await pool.release(b);
      assert.equal(n, 2);
    } finally {
      await pool.end();
      await f.stop();
    }
  });
});

// ---- pool stats ---------------------------------------------------------------------

describe("Pool.stats()", () => {
  const server = (): Promise<FakeNps> => new FakeNps({
    onQuery: (sql, s) => {
      const kw = sql.split(" ")[0].toUpperCase();
      if (kw === "BEGIN" || kw === "ROLLBACK") return s.write(Buffer.concat([C(kw), Z()]));
      s.write(Buffer.concat([T([{ name: "X", oid: 23 }]), D(["1"]), C("SELECT 1"), Z()]));
    },
  }).start();

  it("counts size, idle, in use, waits, timeouts and discarded connections", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1, acquireTimeout: 60 });
    try {
      assert.deepEqual(pool.stats(), { size: 0, idle: 0, inUse: 0, max: 1, waits: 0, timeouts: 0, discarded: 0, ended: false });
      const a = await pool.acquire();
      assert.deepEqual({ ...pool.stats() }, { size: 1, idle: 0, inUse: 1, max: 1, waits: 0, timeouts: 0, discarded: 0, ended: false });
      await assert.rejects(pool.acquire(), /no pool connection was free/);
      assert.equal(pool.stats().waits, 1);
      assert.equal(pool.stats().timeouts, 1);
      await pool.release(a);
      assert.deepEqual({ ...pool.stats() }, { size: 1, idle: 1, inUse: 0, max: 1, waits: 1, timeouts: 1, discarded: 0, ended: false });
      const b = await pool.acquire();
      await b.close(); // a closed connection cannot go back to the pool
      await pool.release(b);
      assert.equal(pool.stats().discarded, 1);
      assert.equal(pool.stats().size, 0);
      await pool.end();
      assert.equal(pool.stats().ended, true);
    } finally {
      await pool.end();
      await f.stop();
    }
  });

  it("a wait that gets a connection is a wait and not a timeout", async () => {
    const f = await server();
    const pool = new Pool({ ...target(f), logger: quiet, max: 1, acquireTimeout: 2000 });
    try {
      const a = await pool.acquire();
      const waiter = pool.acquire();
      await new Promise((r) => setTimeout(r, 20));
      await pool.release(a);
      const b = await waiter;
      assert.equal(pool.stats().waits, 1);
      assert.equal(pool.stats().timeouts, 0);
      await pool.release(b);
    } finally {
      await pool.end();
      await f.stop();
    }
  });
});

// ---- the command tag ------------------------------------------------------------------

describe("status message", () => {
  it("Result.command carries the last command tag, for example INSERT 0 5", async () => {
    const f = await new FakeNps({ onQuery: (_sql, s) => s.write(Buffer.concat([C("INSERT 0 5"), Z()])) }).start();
    const c = await connect({ ...target(f), logger: quiet });
    try {
      const r = await c.query("INSERT INTO t SELECT 1");
      assert.equal(r.command, "INSERT 0 5");
      assert.equal(r.rowCount, 5);
    } finally {
      await c.close();
      await f.stop();
    }
  });
});

// Batch B2 of CATALOG-AND-LOAD.md, must-fix first: NPS ends a '--' comment at
// the first CR or LF (live on NPS 7.2 and 11.2: 'SELECT 1 AS a --x' CR
// ', 2 AS b' gives two columns). Every statement scanner of the driver must
// read the text the way the server reads it. Each test below fails when its
// scanner ends a '--' comment at LF only.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { connect, SmartWireError } from "../src/index";
import { buildQuery, unsafeFragment } from "../src/catalog";
import { changesSession, endsTransaction, firstKeyword, lineCommentEnd, renderParams, setsDatestyle, statementCount, txEndStatements } from "../src/sql";
import { C, FakeNps, target, Z } from "./fakenps";

describe("B2: a '--' comment ends at CR", () => {
  it("lineCommentEnd stops after a bare CR, after LF, or at the end", () => {
    assert.equal(lineCommentEnd("--a\rb", 0), 4);
    assert.equal(lineCommentEnd("--a\nb", 0), 4);
    assert.equal(lineCommentEnd("--a\r\nb", 0), 4);
    assert.equal(lineCommentEnd("--a", 0), 3);
  });

  it("(a) the DDL fragment check refuses 'x --c' CR '; DROP TABLE t' (this scanner already ended at CR)", () => {
    assert.match(unsafeFragment("x --c\r; DROP TABLE t", false) ?? "", /';' outside literals/);
    assert.match(unsafeFragment("x --c\r; DROP TABLE t", true) ?? "", /second statement/);
  });

  it("(b) the placeholder scan binds a '?' after '--c' CR", () => {
    assert.match(renderParams("SELECT --c\r ?", [7]), /^SELECT --c\r +7$/);
    assert.throws(() => renderParams("SELECT --c\r ?", []), /parameter 1 not supplied/);
  });

  it("(c) the injection case: \"SELECT 1 --'\" CR \", '\" LF \" ?\" is an unterminated literal, never a bound value", () => {
    // After the CR the server reads ", '" LF " ?" as code: a literal starts
    // and never ends. A scanner that waits for LF puts the value where the
    // server reads it as SQL.
    const sql = "SELECT 1 --'\r, '\n ?";
    assert.throws(() => renderParams(sql, ["x' OR 1=1 --"]), (e: unknown) => e instanceof SmartWireError && /unterminated string literal/.test(e.message));
  });

  it("(c) through query(): no statement reaches the server", async () => {
    const f = await new FakeNps({ onQuery: (_sql, s) => s.write(Buffer.concat([C("SELECT 1"), Z()])) }).start();
    try {
      const c = await connect({ ...target(f), logger: { warn: (): void => undefined } });
      try {
        const before = f.sessions[0].queries.length;
        await assert.rejects(c.query("SELECT 1 --'\r, '\n ?", ["v"]), /unterminated string literal/);
        assert.equal(f.sessions[0].queries.length, before, "the refused statement must not be sent");
      } finally {
        await c.close();
      }
    } finally {
      await f.stop();
    }
  });

  it("the catalog :name scan binds a parameter after '--c' CR", () => {
    const row = {
      key: "t", view: null, xdb_view: null, empty_means: "empty" as const, min_nps: "7.2", max_nps: null, rule_order: 10, is_active: true,
      sql: "SELECT 1 FROM t --c\r WHERE a = :name", params: [{ name: "name", kind: "value" }], columns: ["A"],
    };
    const q = buildQuery(row as unknown as Parameters<typeof buildQuery>[0], { name: "v" });
    assert.equal(q.sql, "SELECT 1 FROM t --c\r WHERE a = ?");
    assert.deepEqual(q.values, ["v"]);
  });

  it("the first-keyword scan reads the word after '--x' CR", () => {
    assert.equal(firstKeyword("--x\rCOMMIT"), "COMMIT");
  });

  it("the statement splitter sees the ';' after '--x' CR", () => {
    assert.equal(statementCount("SELECT 1 --x\r; SELECT 2"), 2);
  });

  it("the transaction text check sees a COMMIT after '--x' CR", () => {
    assert.ok(endsTransaction("SELECT 1 --x\r; COMMIT"));
    assert.deepEqual(txEndStatements("SELECT 1 --x\r; COMMIT"), [1, 0]);
  });

  it("the SET DATESTYLE guard sees the statement after '--x' CR", () => {
    assert.ok(setsDatestyle("--x\rSET DATESTYLE TO 'DMY'"));
  });

  it("the session-change scan sees a SET after '--x' CR", () => {
    assert.ok(changesSession("SELECT 1 --x\r; SET x = 1"));
  });
});

// QUOTED SET NAME (review of #1126, live on NPS 7.2 and 11.2): NPS takes the
// parameter name in double quotes, in any case, and the date style changes.
describe("B2: the SET DATESTYLE guard reads a quoted parameter name", () => {
  it("SET \"DATESTYLE\" and SET \"datestyle\" are SET DATESTYLE; another quoted name is not", () => {
    assert.ok(setsDatestyle(`SET "DATESTYLE" TO 'SQL'`));
    assert.ok(setsDatestyle(`SET "datestyle" TO 'SQL'`));
    assert.ok(setsDatestyle(`SELECT 1; SET SESSION "DateStyle" TO 'SQL'`));
    assert.ok(setsDatestyle(`SET DATESTYLE TO 'SQL'`));
    assert.equal(setsDatestyle(`SET "DATESTYLE""x" TO 'SQL'`), false);
    assert.equal(setsDatestyle(`SET "DATESTYLEX" TO 'SQL'`), false);
    assert.equal(setsDatestyle(`SELECT 'SET "DATESTYLE" TO 1'`), false);
  });

  for (const sql of [`SET "DATESTYLE" TO 'SQL'`, `SET "datestyle" TO 'SQL'`]) {
    it(`query() refuses ${sql} and sends nothing`, async () => {
      const f = await new FakeNps({ onQuery: (_q, s) => s.write(Buffer.concat([C("SELECT 0"), Z()])) }).start();
      const c = await connect({ ...target(f), logger: { warn: (): void => undefined } });
      try {
        const before = f.sessions[0].queries.length;
        await assert.rejects(c.query(sql), (e: SmartWireError) => /SET DATESTYLE is refused/.test(e.message));
        assert.equal(f.sessions[0].queries.length, before);
      } finally {
        await c.close();
        await f.stop();
      }
    });
  }
});

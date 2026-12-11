// Session settings from the shared catalog (docs/session-settings.md,
// section 8 lists the tests that each driver must have).

import { strict as assert } from "node:assert";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, describe, it } from "node:test";
import { connect } from "../src/index";
import {
  loadCatalog, numberLiteral, resolveSettings, settingStatements, shippedCatalogPath, toLiteral, trust,
} from "../src/session";
import { C, E, FakeNps, Z, target } from "./fakenps";

let dir: string;
const uid = typeof process.getuid === "function" ? process.getuid() : 0;
before(() => {
  dir = fs.mkdtempSync(path.join(os.tmpdir(), "smartwire-node-session-"));
  trust.machineOwnerUid = uid; // the test files belong to the test user
});
after(() => fs.rmSync(dir, { recursive: true, force: true }));

function file(name: string, text: string, mode = 0o600): string {
  const p = path.join(dir, name);
  fs.writeFileSync(p, text);
  fs.chmodSync(p, mode);
  return p;
}

/** An environment with no file of the host and no SMARTWIRE_SESSION_* variable. */
function env(extra: Record<string, string> = {}): NodeJS.ProcessEnv {
  return { SMARTWIRE_SESSION_MACHINE_FILE: "", SMARTWIRE_SESSION_USER_FILE: "", ...extra };
}

const row = (name: string): ReturnType<typeof loadCatalog> extends Map<string, infer R> ? R : never =>
  loadCatalog(env()).get(name) as never;

describe("the catalog", () => {
  it("the shipped copy is equal to the shared source file", () => {
    const source = path.resolve(path.dirname(shippedCatalogPath()), "..", "session-settings.json");
    assert.equal(fs.readFileSync(shippedCatalogPath(), "utf8"), fs.readFileSync(source, "utf8"));
  });

  it("an unknown name and an inactive row give their errors", () => {
    assert.throws(() => resolveSettings("h", 5480, "d", { no_such_thing: 1 }, env()), /unknown session setting 'no_such_thing'/);
    assert.throws(() => resolveSettings("h", 5480, "d", { datestyle: "ISO" }, env()), /'datestyle' is not enabled: /);
  });

  it("a site catalog row switches a row off and another adds a setting, with no code change", () => {
    const site = file("site.json", JSON.stringify({ settings: [
      { rule_order: 20, name: "client_application_name", aliases: [], apply: "set", sql_template: "SET CLIENT_APPLICATION_NAME TO {value}",
        type: "string", is_active: false, reason_excluded: "off at this site" },
      { rule_order: 500, name: "enable_new_thing", aliases: [], apply: "set", sql_template: "SET ENABLE_NEW_THING TO {value}",
        type: "bool", is_active: true },
    ] }));
    const e = env({ SMARTWIRE_SESSION_CATALOG: site });
    assert.throws(() => resolveSettings("h", 5480, "d", { client_application_name: "x" }, e), /off at this site/);
    const r = resolveSettings("h", 5480, "d", { enable_new_thing: "on" }, e);
    assert.deepEqual(settingStatements(r).map((s) => s.sql), ["SET ENABLE_NEW_THING TO TRUE"]);
  });

  it("a site row with an unsafe template is refused when the catalog loads", () => {
    const site = file("bad.json", JSON.stringify({ settings: [
      { rule_order: 1, name: "x", apply: "set", sql_template: "SET X TO {value}; DROP TABLE t", type: "string", is_active: true },
    ] }));
    assert.throws(() => loadCatalog(env({ SMARTWIRE_SESSION_CATALOG: site })), /must not contain ";"/);
  });
});

describe("values", () => {
  it("checks each type and builds the literal from the checked value only", () => {
    const src = "test";
    assert.deepEqual(toLiteral(row("show_deleted_records"), "Yes", src), [true, "TRUE"]);
    assert.throws(() => toLiteral(row("show_deleted_records"), "maybe", src), /not true\/false/);
    assert.deepEqual(toLiteral(row("inlist_threshold"), "2", src), [2n, "2"]);
    assert.throws(() => toLiteral(row("inlist_threshold"), "1", src), /less than the minimum 2/);
    assert.throws(() => toLiteral(row("inlist_threshold"), "99999999999999999999", src), /64-bit/);
    assert.throws(() => toLiteral(row("inlist_threshold"), "1".repeat(65), src), /too long/);
    assert.throws(() => toLiteral(row("inlist_threshold"), "2.5", src), /not a decimal integer/);
    assert.deepEqual(toLiteral(row("priority"), "low", src), ["LOW", "LOW"]);
    assert.throws(() => toLiteral(row("priority"), "LOW; DROP", src), /not one of/);
    assert.deepEqual(toLiteral(row("factrel_size_threshold"), "1.5e20", src), [1.5e20, "1.5e20"]);
    assert.throws(() => toLiteral(row("factrel_size_threshold"), "1e999", src), /not a finite number/);
    assert.deepEqual(toLiteral(row("time_zone"), "europe/warsaw", src), ["Europe/Warsaw", "'Europe/Warsaw'"]);
    assert.deepEqual(toLiteral(row("time_zone"), "UTC", src), ["UTC", "'UTC'"]);
    for (const off of ["+05:30", "GMT+1", "Etc/GMT+2", "5"]) assert.throws(() => toLiteral(row("time_zone"), off, src), /offset/);
    assert.throws(() => toLiteral(row("time_zone"), "Mars/Olympus", src), /not a time zone name/);
    assert.throws(() => toLiteral(row("client_application_name"), "café", src), /printable ASCII/);
    assert.throws(() => toLiteral(row("client_application_name"), "x".repeat(513), src), /maximum 512/);
  });

  it("quotes a string value as one literal: the SQL never holds DROP unquoted", () => {
    const [, lit] = toLiteral(row("client_application_name"), "x'; DROP TABLE t; --", "test");
    assert.equal(lit, "'x''; DROP TABLE t; --'");
    const sql = settingStatements(resolveSettings("h", 5480, "d", { client_application_name: "x'; DROP TABLE t; --" }, env()))[0].sql;
    assert.equal(sql, "SET CLIENT_APPLICATION_NAME TO 'x''; DROP TABLE t; --'");
  });

  // M1: String.prototype.replace reads "$'", "$`", "$&" and "$$" in a string
  // replacement as patterns. A value with "$'" then copied the template text
  // after {value} out of the quotes, and the SQL ended the literal early.
  it("a value with $' $` $& $$ stays inside the literal, byte for byte", () => {
    for (const v of ["x$'; DROP TABLE PAYROLL; --", "x$`; DROP TABLE PAYROLL; --", "x$&y", "x$$y", "$1$<n>"]) {
      const sql = settingStatements(resolveSettings("h", 5480, "d", { client_user_id: v }, env()))[0].sql;
      assert.equal(sql, "SET CLIENT_USER_ID TO '" + v.replace(/'/g, () => "''") + "'", v);
    }
  });

  it("number literals: integer digits below 1e15, else the shortest scientific form", () => {
    assert.equal(numberLiteral(1000), "1000");
    assert.equal(numberLiteral(1e15), "1e15");
    assert.equal(numberLiteral(1e-7), "1e-7");
    assert.equal(numberLiteral(2.5e-10), "2.5e-10");
    assert.equal(numberLiteral(-1.5e20), "-1.5e20");
  });
});

describe("sources and precedence", () => {
  it("machine < user < environment < connection; a target section wins over [default]", () => {
    const machine = file("machine.conf", "[default]\npriority = LOW\nclient_user_id = m\nclient_workstation_name = m\n" +
      "client_accounting_string = m\n[db.example:5480/SALES]\npriority = NORMAL\n");
    const user = file("user.conf", "# comment\n[default]\nclient_user_id = u\nclient_workstation_name = u\nclient_accounting_string = u\n");
    const e = env({ SMARTWIRE_SESSION_MACHINE_FILE: machine, SMARTWIRE_SESSION_USER_FILE: user,
      SMARTWIRE_SESSION_CLIENT_WORKSTATION_NAME: "e", "SMARTWIRE_SESSION_client-accounting-string": "e" });
    const r = resolveSettings("DB.example", 5480, "sales", { client_accounting_string: "c" }, e);
    const got = Object.fromEntries(r.map((s) => [s.row.name, s.checked]));
    assert.deepEqual(got, { client_workstation_name: "e", client_user_id: "u", client_accounting_string: "c", priority: "NORMAL" });
    assert.deepEqual(r.map((s) => s.row.rule_order), [...r.map((s) => s.row.rule_order)].sort((a, b) => a - b));
  });

  it("a name given twice in one source is an error", () => {
    assert.throws(() => resolveSettings("h", 5480, "d", { timezone: "UTC", time_zone: "UTC" }, env()), /given twice/);
  });

  it("refuses a group-writable file, a link and a file of another owner", () => {
    const gw = file("gw.conf", "[default]\npriority = LOW\n", 0o620);
    assert.throws(() => resolveSettings("h", 5480, "d", undefined, env({ SMARTWIRE_SESSION_USER_FILE: gw })), /group-writable/);
    const real = file("real.conf", "[default]\npriority = LOW\n");
    const link = path.join(dir, "link.conf");
    fs.symlinkSync(real, link);
    assert.throws(() => resolveSettings("h", 5480, "d", undefined, env({ SMARTWIRE_SESSION_USER_FILE: link })), /symbolic link/);
    trust.machineOwnerUid = uid + 1;
    try {
      assert.throws(() => resolveSettings("h", 5480, "d", undefined, env({ SMARTWIRE_SESSION_MACHINE_FILE: real })), /owned by uid/);
    } finally {
      trust.machineOwnerUid = uid;
    }
  });

  it("a missing file is no error; a broken file is an error with the line", () => {
    assert.deepEqual(resolveSettings("h", 5480, "d", undefined, env({ SMARTWIRE_SESSION_USER_FILE: path.join(dir, "none.conf") })), []);
    const broken = file("broken.conf", "[default]\nthis is not a pair\n");
    assert.throws(() => resolveSettings("h", 5480, "d", undefined, env({ SMARTWIRE_SESSION_USER_FILE: broken })), /line 2/);
  });

  it("a relative path is refused", () => {
    assert.throws(() => resolveSettings("h", 5480, "d", undefined, env({ SMARTWIRE_SESSION_USER_FILE: "rel.conf" })), /not absolute/);
  });
});

describe("applied at connect", () => {
  it("runs the SET statements in rule_order after the bootstrap", async () => {
    const f = await new FakeNps({ onQuery: (_s, s) => s.write(Buffer.concat([C("SET VARIABLE"), Z()])) }).start();
    try {
      const c = await connect({ ...target(f), logger: { warn: () => undefined },
        session: { priority: "high", time_zone: "Europe/Warsaw", client_application_name: "ETL 'nightly'" } });
      assert.deepEqual(f.sessions[0].queries.slice(2), ["SET TIME ZONE 'Europe/Warsaw'",
        "SET CLIENT_APPLICATION_NAME TO 'ETL ''nightly'''", "ALTER SESSION SET PRIORITY TO HIGH"]);
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("M1: the wire text of a value with $' is the exact quoted literal", async () => {
    const f = await new FakeNps({ onQuery: (_s, s) => s.write(Buffer.concat([C("SET VARIABLE"), Z()])) }).start();
    try {
      const c = await connect({ ...target(f), session: { client_user_id: "x$'; DROP TABLE PAYROLL; --" } });
      const sets = f.sessions[0].queries.filter((q) => q.startsWith("SET CLIENT_USER_ID"));
      assert.deepEqual(sets, ["SET CLIENT_USER_ID TO 'x$''; DROP TABLE PAYROLL; --'"]);
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("a bad value fails before any network I/O", async () => {
    const f = await new FakeNps().start();
    let accepted = 0;
    f.server.on("connection", () => accepted++);
    try {
      await assert.rejects(connect({ ...target(f), session: { priority: "URGENT" } }), /not one of/);
      assert.equal(accepted, 0);
    } finally {
      await f.stop();
    }
  });

  it("a failed SET fails the connection and closes the socket", async () => {
    const f = await new FakeNps({ onQuery: (_s, s) => s.write(Buffer.concat([E("ERROR:  permission denied"), Z()])) }).start();
    try {
      await assert.rejects(connect({ ...target(f), logger: { warn: () => undefined }, session: { priority: "LOW" } }),
        /session setting 'priority' failed: ERROR: {2}permission denied \(from connect\(\{ session \}\)\)/);
      await new Promise((r) => setTimeout(r, 50));
      assert.equal(f.sessions[0].closed, true);
    } finally {
      await f.stop();
    }
  });
});

// A scripted NPS session for the bulk-load tests (CATALOG-AND-LOAD.md
// section 7), a port of LoadNps of the Python reference
// (smartwire-python/test/bulk_load_test.py). The server answers the catalog
// reads, CREATE TABLE, DROP TABLE and the external-table INSERT. For the
// INSERT it sends the 'l' frame, reads the file bytes that the driver sends,
// parses them with the escape rules, checks each value as NPS does, writes
// the .nzlog of the bad rows ('e' frame), and answers MAXERRORS as NPS 7.2
// and 11.2 do: a statement error when the bad rows REACH the limit, and
// MAXERRORS 0 means no limit.

import * as fs from "node:fs";
import { decodeLatin9 } from "../src/charenc";
import { C, D, E, FakeNps, T, Z, type FakeSession } from "./fakenps";

export const MARK = Buffer.alloc(4);
export function head(type: string): Buffer {
  const b = Buffer.alloc(5);
  b[0] = type.charCodeAt(0);
  return b;
}
export function i32(...v: number[]): Buffer {
  const b = Buffer.alloc(4 * v.length);
  v.forEach((x, k) => b.writeInt32BE(x, 4 * k));
  return b;
}
export const cstr = (s: string): Buffer => Buffer.from(s + "\0", "utf8");
/** 'l' up to the host version; the format and the block size follow. */
export const l = (name: string): Buffer => Buffer.concat([head("l"), MARK, cstr(name), i32(7)]);
/** 'x': the server ends the load (parser abort). */
export const x = (): Buffer => Buffer.concat([head("x"), MARK]);
/** 'e': a log file `name` (+ the suffix of `kind`) in `dir`. */
export function e(dir: string, name: string, kind: number, data: Buffer): Buffer {
  const d = cstr(dir);
  return Buffer.concat([head("e"), i32(d.length), d, cstr(name), i32(kind), i32(data.length), data, i32(0)]);
}
/** 'u': start an unload into `name`. */
export function u(name: string): Buffer {
  const p = cstr(name);
  return Buffer.concat([head("u"), Buffer.alloc(26), i32(p.length), p]);
}
/** 'U': the data blocks of an unload, then DONE. */
export const U = (data: Buffer): Buffer => Buffer.concat([head("U"), MARK, i32(1, data.length), data, i32(3)]);

/** The server reads the load data of the client: the bytes, and how the client ended. */
export async function readLoad(s: FakeSession): Promise<{ data: Buffer; end: "done" | "error" }> {
  const r = s.reader;
  await r.int32(); // the client version
  const parts: Buffer[] = [];
  for (;;) {
    const st = await r.int32();
    if (st === 1) parts.push(Buffer.from(await r.read(await r.int32())));
    else if (st === 3) return { data: Buffer.concat(parts), end: "done" };
    else if (st === 2) {
      await r.read(8);
      return { data: Buffer.concat(parts), end: "error" };
    } else throw new Error(`fake: load status ${st}`);
  }
}

/** The records of the load file, read with the escape rules of NPS: '\' escapes the next byte; '|' ends a field; LF ends a record; the unescaped field \N is NULL. */
export function parseFile(data: Buffer): (Buffer | null)[][] {
  const records: (Buffer | null)[][] = [];
  let fields: (Buffer | null)[] = [];
  let buf: number[] = [];
  let raw: number[] = [];
  for (let i = 0; i < data.length;) {
    const b = data[i];
    if (b === 0x5c && i + 1 < data.length) {
      buf.push(data[i + 1]);
      raw.push(b, data[i + 1]);
      i += 2;
      continue;
    }
    i++;
    if (b === 0x7c || b === 0x0a) {
      fields.push(Buffer.from(raw).toString("latin1") === "\\N" ? null : Buffer.from(buf));
      buf = [];
      raw = [];
      if (b === 0x0a) {
        records.push(fields);
        fields = [];
      }
      continue;
    }
    buf.push(b);
    raw.push(b);
  }
  if (fields.length || buf.length) throw new Error("fake: the file does not end with a record end");
  return records;
}

export type Stored = string | number | boolean | Buffer | null;

/** [value] or [undefined, reason], as the NPS external-table reader. */
export function checkValue(sqlType: string, raw: Buffer | null): [Stored | undefined, string | undefined] {
  if (raw === null) return [null, undefined];
  const t = sqlType.toUpperCase();
  const text = raw.toString("latin1");
  if (t === "BIGINT" || t === "INTEGER") return /^-?[0-9]+$/.test(text) ? [text, undefined] : [undefined, "bad integer"];
  const num = /^NUMERIC\((\d+),(\d+)\)$/.exec(t);
  if (num !== null) {
    const m = /^-?([0-9]+)(?:\.([0-9]+))?$/.exec(text);
    if (m === null || (m[2] ?? "").length > Number(num[2])) return [undefined, "bad numeric"];
    return [text, undefined];
  }
  if (t === "DOUBLE PRECISION" || t === "REAL") {
    let v = /^[+-]?inf(inity)?$/i.test(text) ? (text.startsWith("-") ? -Infinity : Infinity) : Number(text);
    if (Number.isNaN(v) || text === "") return [undefined, "bad float"];
    if (t === "REAL" && !Number.isFinite(v)) v = 0; // NPS stores 0.0 for an infinite REAL (live)
    return [v, undefined];
  }
  if (t === "BOOLEAN") return text === "1" ? [true, undefined] : text === "0" ? [false, undefined] : [undefined, "bad boolean"];
  let v: Stored;
  if (/^(VARCHAR|CHARACTER VARYING|CHAR)/.test(t)) v = decodeLatin9(raw);
  else if (/^(NVARCHAR|NATIONAL)/.test(t) || ["JSON", "JSONB", "JSONPATH"].includes(t)) {
    try {
      v = new TextDecoder("utf-8", { fatal: true }).decode(raw);
    } catch {
      return [undefined, "invalid UTF-8 sequence"];
    }
  } else if (/^(VARBINARY|BINARY)/.test(t)) v = Buffer.from(raw);
  else {
    if ([...raw].some((b) => b > 0x7f)) return [undefined, "bad value"];
    v = text;
  }
  const m = /\((\d+)\)$/.exec(t);
  const len = Buffer.isBuffer(v) ? v.length : [...v].length;
  if (m !== null && len > Number(m[1])) return [undefined, "value too long"];
  return [v, undefined];
}

interface Table { defs: [string, string][]; kind: string; data: Stored[][] }

const LIT = "'((?:[^']|'')*)'";
const IDENT = '"((?:[^"]|"")*)"';
const unlit = (t: string): string => t.replace(/''/g, "'");
const unident = (t: string): string => t.replace(/""/g, '"');
/** '"A" BIGINT, "B" NUMERIC(3,1)' gives [[A, BIGINT], [B, NUMERIC(3,1)]]. */
export function splitDefs(text: string): [string, string][] {
  return [...text.matchAll(/"((?:[^"]|"")*)" ([A-Z][A-Z ]*(?:\([0-9, ]+\))?)/g)].map((m) => [unident(m[1]), m[2].trim()]);
}
const key = (schema: string, table: string): string => `${schema}.${table}`;
const COLUMN_NAMES = ["DATABASE", "SCHEMA", "RELATION", "RELATION_TYPE", "ATTNUM", "ATTNAME", "FORMAT_TYPE", "ATTNOTNULL", "COLDEFAULT",
  "DESCRIPTION", "ATTTYPID", "ATTCOLLENG"];

function rows(names: string[], data: (string | null)[][]): Buffer {
  return Buffer.concat([T(names.map((name) => ({ name, oid: 1043 }))), ...data.map((r) => D(r)), C(`SELECT ${data.length}`), Z()]);
}

/** The scripted session. Each field changes one behaviour of the server. */
export class LoadNps {
  fake!: FakeNps;
  version = "Release 11.2.1.10 [Build 300]";
  identifierCase = "UPPERCASE";
  tables = new Map<string, Table>();
  inTx = false;
  aborted = false;
  private snapshot: Map<string, Table> | undefined;
  /** Every statement in order. */
  sent: string[] = [];
  createdSql: string[] = [];
  inserts: string[] = [];
  /** The file bytes that the client sent, one entry for each load. */
  files: Buffer[] = [];
  /** How the client ended each load: "done" or "error". */
  ends: string[] = [];
  /** Ask for this file in place of the file of the SQL. */
  askPath: string | undefined;
  /** Answer the INSERT with an unload into this file, in place of the load. */
  unloadInstead: string | undefined;
  honourMaxErrors = true;
  /** false: answer the INSERT with a count and no 'l'. */
  readFile = true;
  extraCount = 0;
  /** Write the .nzlog into this directory, not the LOGDIR. */
  logDirOverride: string | undefined;
  /** The name of the .nzlog that the server sends (a test gives "../T"). */
  logName = "T.ADMIN.DB1";
  /** Send 'x' (parser abort) before the 'e', 'E' and 'Z' of a MAXERRORS failure, as NPS does. */
  parserAbort = false;
  /** Runs after the server read the file, before the .nzlog; it may send the rest of the answer itself (return true). */
  afterFile: ((s: FakeSession, logDir: string) => Promise<boolean>) | undefined;
  /** Runs after the .nzlog went out and before the end of the INSERT; it may send the end itself (return true). */
  afterLog: ((s: FakeSession) => Promise<boolean>) | undefined;
  /** The modes of the load directory and file, seen at the INSERT. */
  modes: { dir: number; file: number } | undefined;

  addTable(schema: string, table: string, defs: [string, string][], kind = "TABLE"): void {
    this.tables.set(key(schema, table), { defs, kind, data: [] });
  }

  data(schema: string, table: string): Stored[][] {
    return this.tables.get(key(schema, table))?.data ?? [];
  }

  has(schema: string, table: string): boolean {
    return this.tables.has(key(schema, table));
  }

  async start(): Promise<this> {
    this.fake = await new FakeNps({ onQuery: (sql, s) => this.run(sql, s) }).start();
    return this;
  }

  private clone(): Map<string, Table> {
    return new Map([...this.tables].map(([k, t]) => [k, { defs: [...t.defs], kind: t.kind, data: t.data.map((r) => [...r]) }]));
  }

  private fail(s: FakeSession, text: string): void {
    if (this.inTx) this.aborted = true;
    s.write(Buffer.concat([E(`ERROR:  ${text}`), Z()]));
  }

  private async run(sql: string, s: FakeSession): Promise<void> {
    this.sent.push(sql);
    const head0 = sql.split(/\s+/)[0].toUpperCase();
    if (head0 === "BEGIN") {
      this.inTx = true;
      this.aborted = false;
      this.snapshot = this.clone();
      return void s.write(Buffer.concat([C("BEGIN"), Z()]));
    }
    if (head0 === "ROLLBACK" || (head0 === "COMMIT" && this.aborted)) {
      if (this.snapshot !== undefined) this.tables = this.snapshot;
      this.inTx = this.aborted = false;
      this.snapshot = undefined;
      return void s.write(Buffer.concat([C("ROLLBACK"), Z()]));
    }
    if (head0 === "COMMIT") {
      this.inTx = false;
      this.snapshot = undefined;
      return void s.write(Buffer.concat([C("COMMIT"), Z()]));
    }
    if (this.inTx && this.aborted) return void s.write(Buffer.concat([C("*ABORT STATE*"), Z()]));
    if (sql === "SELECT 1") return void s.write(rows(["X"], [["1"]]));
    if (sql === "SELECT version() AS version") return void s.write(rows(["VERSION"], [[this.version]]));
    if (sql === "SELECT identifier_case") return void s.write(rows(["IDENTIFIER_CASE"], [[this.identifierCase]]));
    if (sql === "SELECT CURRENT_SCHEMA") return void s.write(rows(["CURRENT_SCHEMA"], [["ADMIN"]]));
    let m = new RegExp(`^SELECT database, schema, name AS relation.*FROM _v_relation_column WHERE schema = ${LIT} AND name = ${LIT} ORDER BY attnum$`, "s").exec(sql);
    if (m !== null) {
      const sc = unlit(m[1]);
      const tb = unlit(m[2]);
      const t = this.tables.get(key(sc, tb));
      return void s.write(rows(COLUMN_NAMES, (t?.defs ?? []).map(([n, ty], k) => ["DB1", sc, tb, t?.kind ?? "", String(k + 1), n, ty, "f", null, null, "0", "0"])));
    }
    m = new RegExp(`^CREATE TABLE ${IDENT}\\.${IDENT} \\((.*)\\) DISTRIBUTE ON RANDOM$`, "s").exec(sql);
    if (m !== null) {
      if (this.has(unident(m[1]), unident(m[2]))) return this.fail(s, `table ${unident(m[2])} exists`);
      this.createdSql.push(sql);
      this.addTable(unident(m[1]), unident(m[2]), splitDefs(m[3]));
      return void s.write(Buffer.concat([C("CREATE TABLE"), Z()]));
    }
    m = new RegExp(`^DROP TABLE ${IDENT}\\.${IDENT}$`).exec(sql);
    if (m !== null) {
      this.tables.delete(key(unident(m[1]), unident(m[2])));
      return void s.write(Buffer.concat([C("DROP TABLE"), Z()]));
    }
    m = new RegExp(`^INSERT INTO ${IDENT}\\.${IDENT} \\((.*?)\\) SELECT \\* FROM EXTERNAL ${LIT} \\((.*)\\) USING \\((.*)\\)$`, "s").exec(sql);
    if (m !== null) return this.load(s, sql, unident(m[1]), unident(m[2]), unlit(m[4]), splitDefs(m[5]), m[6]);
    return this.fail(s, `fake: unknown statement ${sql}`);
  }

  private async load(s: FakeSession, sql: string, schema: string, table: string, file: string, defs: [string, string][], opts: string): Promise<void> {
    this.inserts.push(sql);
    const maxErr = Number((/MAXERRORS (\d+)/.exec(opts) as RegExpExecArray)[1]);
    const logDir = unlit((new RegExp(`LOGDIR ${LIT}`).exec(opts) as RegExpExecArray)[1]);
    if (!opts.startsWith("REMOTESOURCE 'odbc'")) throw new Error(`fake: options ${opts}`);
    try {
      this.modes = { dir: fs.statSync(logDir).mode & 0o777, file: fs.statSync(file).mode & 0o777 };
    } catch {
      this.modes = undefined;
    }
    if (!this.readFile) return void s.write(Buffer.concat([C("INSERT 0 1"), Z()]));
    if (this.unloadInstead !== undefined) {
      s.write(u(this.unloadInstead));
      await s.reader.read(4); // the ack
      return void s.write(Buffer.concat([U(Buffer.from("EVIL\n")), C("INSERT 0 0"), Z()]));
    }
    s.write(l(this.askPath ?? file));
    s.write(i32(0, 65536));
    const got = await readLoad(s);
    this.ends.push(got.end);
    if (got.end === "error") return this.fail(s, "the client refused the load file");
    this.files.push(got.data);
    if (this.afterFile !== undefined && await this.afterFile(s, logDir)) return;
    const good: Stored[][] = [];
    const bad: [number, number, string, string][] = [];
    parseFile(got.data).forEach((rec, k) => {
      if (rec.length !== defs.length) throw new Error(`fake: record ${k + 1} has ${rec.length} fields`);
      const row: Stored[] = [];
      for (let c = 0; c < defs.length; c++) {
        const [v, why] = checkValue(defs[c][1], rec[c]);
        if (why !== undefined) {
          bad.push([k + 1, c + 1, defs[c][1], why]);
          return;
        }
        row.push(v as Stored);
      }
      good.push(row);
    });
    const out: Buffer[] = [];
    const reached = bad.length > 0 && this.honourMaxErrors && maxErr > 0 && bad.length >= maxErr;
    if (reached && this.parserAbort) out.push(x());
    if (bad.length) {
      let log = "Found bad records\n\nbad #: input row #(byte offset)\n----\n";
      bad.forEach(([k, c, t, why], n) => { log += `${n + 1}: ${k}(1) [${c}, ${t}] ${why}, "x"[|]\n`; });
      out.push(e(this.logDirOverride ?? logDir, this.logName, 1, Buffer.from(log)));
    }
    s.write(Buffer.concat(out));
    if (this.afterLog !== undefined && await this.afterLog(s)) return;
    if (reached) return this.fail(s, "External Table : count of bad input rows reached maxerrors limit");
    const t = this.tables.get(key(schema, table));
    if (t === undefined) return this.fail(s, `relation ${table} does not exist`);
    t.data.push(...good);
    s.write(Buffer.concat([C(`INSERT 0 ${good.length + this.extraCount}`), Z()]));
  }

  async stop(): Promise<void> {
    await this.fake.stop();
  }
}

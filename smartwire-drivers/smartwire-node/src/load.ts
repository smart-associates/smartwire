// Bulk load (CATALOG-AND-LOAD.md section 7): loadRows() and loadCsv().
//
//     import { connect, loadRows, loadCsv } from "smartwire";
//     const r = await loadRows(conn, "orders", [[1, "a"], [2, "b"]], { columns: ["id", "name"] });
//     r.inserted; r.rejected;
//     await loadCsv(conn, "orders", "/data/orders.csv");
//
// Both functions load through ONE external-table statement
// INSERT INTO t (...) SELECT * FROM EXTERNAL '<file>' (...) USING (...)
// from a private temporary client file, with the driver's own client-file
// code (REMOTESOURCE 'odbc'), so the load works on NPS 7.2 and NPS 11.2.
//
// Every rule is DATA: the file bulk-load.json of this package, a byte-equal
// copy of smartwire-drivers/bulk-load.json. The SQL text, the USING options,
// the type of a new column, the CSV reading of a value, the encoding of a
// column and the escaping of a value come from the file. The only list in
// this module is the map from a JavaScript value to a kind (valueKind()).
// The Python driver (smartwire/load.py) is the reference.
//
// Rules:
// - Names follow the SQL identifier rules of the catalog (contract section
//   5.1), through Catalog.resolveName, the ONE name function of the driver.
//   A plain name folds to the identifier_case of the server; a name in
//   double quotes keeps its case. The SQL quotes every resolved name.
// - inserted comes from the command tag of the INSERT, never from the
//   number of rows sent. rejected is sent - inserted; badRows names the
//   rows that the server logged.
// - maxErrors 0 (the default): one bad row fails the whole load. A row is
//   never dropped in silence.
// - With no open transaction the load runs CREATE TABLE and the INSERT in
//   one transaction of its own. In an open transaction of the caller the
//   load never commits. A table that the load created does not stay after a
//   failed load.
// - The temporary directory (mode 0700) and file (mode 0600) are removed in
//   every case. During the load statement the server may read only that
//   file and write its log files only into that directory.

import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { Catalog, CatalogNotFoundError, inRange, trimName, type Ranged } from "./catalog";
import { encodeLatin9 } from "./charenc";
import { SmartWireError } from "./errors";
import { normalPath, sqlPath } from "./exttab";
import type { Connection } from "./connection";
import type { LoadBadRow, Logger, Result } from "./types";

/** The file name of the shared load rules. */
export const BULK_LOAD_FILE = "bulk-load.json";
/** The 'version' of the file layout that this reader knows. */
export const SUPPORTED_BULK_LOAD_VERSION = 1;

/** A load that the caller asked for in a wrong way, or a value that the load file cannot carry. Nothing is loaded. */
export class LoadError extends SmartWireError {
  constructor(message: string, options: { sqlstate?: string; cause?: unknown } = {}) {
    super(message, options);
    this.name = "LoadError";
  }
}

/** bulk-load.json cannot be read, or it has no rule for a case (for example no type rule for the values of a new column). */
export class LoadRulesError extends LoadError {
  constructor(message: string, options: { cause?: unknown } = {}) {
    super(message, options);
    this.name = "LoadRulesError";
  }
}

/**
 * The server refused more rows than maxErrors allows. With maxErrors 0 one
 * bad row fails the load. badRows lists the rows that the server logged;
 * sent is the number of rows that the load sent.
 */
export class BadRowsError extends LoadError {
  readonly sent: number;
  constructor(message: string, badRows: LoadBadRow[], sent: number, options: { cause?: unknown } = {}) {
    super(message, options);
    this.name = "BadRowsError";
    this.badRows = badRows;
    this.sent = sent;
  }
}

/** The result of a load. */
export interface LoadResult {
  /** The target as "SCHEMA"."TABLE". */
  table: string;
  /** The rows written to the load file. */
  sent: number;
  /** The rows that the server inserted, from the command tag of the INSERT. */
  inserted: number;
  /** sent - inserted. */
  rejected: number;
  /** True when the load created the table. */
  created: boolean;
  /** The bad rows that the server logged (with maxErrors > 0). */
  badRows: LoadBadRow[];
}

/** A column name, or a name and its SQL type (for a new table). */
export type LoadColumn = string | readonly [string, string | null];

/** The options of both load functions. */
export interface LoadOptions {
  /** Names, or [name, type] pairs. For a new table a pair gives the type; a bare name takes it from the type rules. For an existing table its types decide. */
  columns?: readonly LoadColumn[];
  /** The schema; undefined or null is the current schema of the session. */
  schema?: string | null;
  /** "if_missing" (the default) creates a missing table; "never" makes a missing table an error. */
  create?: "if_missing" | "never";
  /** The number of bad rows that the load may leave out. Default 0: one bad row fails the load. */
  maxErrors?: number;
  /** The timeout in milliseconds of each statement of the load (as in query()). */
  timeout?: number;
  /** An AbortSignal that cancels the running statement of the load. */
  signal?: AbortSignal;
}

/** The options of loadCsv. */
export interface LoadCsvOptions extends LoadOptions {
  /** true (the default): the first record names the columns; `columns` replaces those names. */
  header?: boolean;
  /** One character, not CR or LF. Default ",". */
  delimiter?: string;
  /** One character, not CR or LF, or null for no quoting. Default '"'. */
  quote?: string | null;
}

/** A load row: an array of values, or an object whose keys name the columns. */
export type LoadRow = readonly unknown[] | Readonly<Record<string, unknown>>;

// ---- the file ----------------------------------------------------------------------

interface Row extends Ranged { [k: string]: unknown }
interface LoadDoc {
  version: number;
  statements: (Row & { key: string; sql: string })[];
  target_relation_types: string[];
  using_options: (Row & { option: string; value: string })[];
  kind_merge: { rule_order: number; is_active: boolean; kinds: string[]; result: string }[];
  null_kind: string;
  type_rules: (Row & { kind: string; template: string; limits: { stat: string; min?: number | string; max?: number | string }[] })[];
  text_rules: { rule_order: number; is_active: boolean; kind: string; pattern: string }[];
  csv_rules: { encoding: string; strip_bom: boolean; skip_empty_lines: boolean; conflict_kind: string; unquoted_empty: string; quoted_empty: string; record_ends: string[] };
  column_encodings: { rule_order: number; is_active: boolean; format_type_pattern: string; encoding: string }[];
  float_text_rules: { rule_order: number; is_active: boolean; format_type_pattern: string; form: string }[];
  value_refusals: (Row & { format_type_pattern: string; text_pattern: string; ignore_case: boolean; reason: string })[];
  escape_rules: { delimiter: string; escape: string; null_marker: string; record_end: string; escaped_characters: string[]; refused_characters: string[] };
}

/** The path of the shipped copy of bulk-load.json: next to package.json. */
export function shippedBulkLoadPath(): string {
  let dir = __dirname;
  for (let i = 0; i < 4; i++) {
    const candidate = path.join(dir, BULK_LOAD_FILE);
    if (fs.existsSync(candidate) && fs.existsSync(path.join(dir, "package.json"))) return candidate;
    dir = path.dirname(dir);
  }
  throw new LoadRulesError(`cannot find ${BULK_LOAD_FILE} of the smartwire package`);
}

/**
 * The parsed rules file. A limit beyond 2^53 (the BIGINT bounds) is read
 * exactly: JSON.parse would round 9223372036854775807 to 2^63, and a value
 * of 2^63 would then pass the BIGINT rule.
 */
export function parseBulkLoad(text: string, label: string): LoadDoc {
  let doc: unknown;
  try {
    doc = JSON.parse(text.replace(/("(?:min|max)"\s*:\s*)(-?\d{16,})(?=\s*[,}])/g, '$1"$2"'));
  } catch (e) {
    throw new LoadRulesError(`cannot read ${label}: ${(e as Error).message}`, { cause: e });
  }
  const d = doc as Partial<LoadDoc> | null;
  if (typeof d !== "object" || d === null || d.version !== SUPPORTED_BULK_LOAD_VERSION) {
    throw new LoadRulesError(`${label}: file version ${JSON.stringify((d as { version?: unknown } | null)?.version ?? null)} is not supported ` +
      `(this driver reads version ${SUPPORTED_BULK_LOAD_VERSION})`);
  }
  for (const k of ["statements", "using_options", "kind_merge", "type_rules", "text_rules", "column_encodings", "float_text_rules",
    "value_refusals", "target_relation_types"] as const) {
    if (!Array.isArray(d[k])) throw new LoadRulesError(`${label}: '${k}' must be a list`);
  }
  for (const k of ["escape_rules", "csv_rules"] as const) {
    if (typeof d[k] !== "object" || d[k] === null) throw new LoadRulesError(`${label}: '${k}' must be an object`);
  }
  checkRuleKeys(d as LoadDoc, label);
  return d as LoadDoc;
}

/** Keys that only document a section. */
const DOC_KEY = /^(_?about|proof|notes|.+_about)$/;

/**
 * RULE KEYS (review of jdbc #1117): every key of csv_rules and escape_rules,
 * and every encoding, form and text kind, is one that this reader
 * implements. A value that it does not know is an error, never a silent
 * default (an unknown encoding must never read as ASCII).
 */
function checkRuleKeys(d: LoadDoc, label: string): void {
  const refuse = (what: string): never => { throw new LoadRulesError(`${label}: ${what}; this driver does not implement it`); };
  const keysOf = (section: string, o: object, known: string[]): void => {
    for (const k of Object.keys(o)) if (!known.includes(k) && !DOC_KEY.test(k)) refuse(`${section} has the unknown key '${k}'`);
  };
  const csv = d.csv_rules as LoadDoc["csv_rules"] & Record<string, unknown>;
  keysOf("csv_rules", csv, ["encoding", "strip_bom", "unquoted_empty", "quoted_empty", "record_ends", "skip_empty_lines", "conflict_kind"]);
  try {
    new TextDecoder(String(csv.encoding), { fatal: true });
  } catch {
    refuse(`csv_rules.encoding '${String(csv.encoding)}' is no text encoding`);
  }
  for (const k of ["strip_bom", "skip_empty_lines"]) if (typeof csv[k] !== "boolean") refuse(`csv_rules.${k} must be true or false`);
  // The reader below implements exactly these: NULL for an unquoted empty
  // field, '' for a quoted one, and CR LF, LF and CR as record ends.
  if (csv.unquoted_empty !== "null") refuse(`csv_rules.unquoted_empty '${String(csv.unquoted_empty)}' is not 'null'`);
  if (csv.quoted_empty !== "empty_string") refuse(`csv_rules.quoted_empty '${String(csv.quoted_empty)}' is not 'empty_string'`);
  const ends = csv.record_ends;
  if (!Array.isArray(ends) || ends.length !== 3 || !["\r\n", "\n", "\r"].every((e) => ends.includes(e))) {
    refuse("csv_rules.record_ends is not CR LF, LF and CR");
  }
  const kinds = Array.isArray((d as unknown as { value_kinds?: unknown }).value_kinds)
    ? ((d as unknown as { value_kinds: { kind: string }[] }).value_kinds).map((r) => r.kind) : Object.keys(TEXT_CHECKS);
  if (!kinds.includes(csv.conflict_kind)) refuse(`csv_rules.conflict_kind '${String(csv.conflict_kind)}' is no value kind`);
  const esc = d.escape_rules as LoadDoc["escape_rules"] & Record<string, unknown>;
  keysOf("escape_rules", esc, ["delimiter", "escape", "null_marker", "record_end", "escaped_characters", "refused_characters"]);
  for (const k of ["delimiter", "escape"] as const) if (typeof esc[k] !== "string" || esc[k].length !== 1) refuse(`escape_rules.${k} must be one character`);
  for (const k of ["null_marker", "record_end"] as const) if (typeof esc[k] !== "string" || esc[k] === "") refuse(`escape_rules.${k} must be text`);
  for (const k of ["escaped_characters", "refused_characters"] as const) {
    if (!Array.isArray(esc[k]) || !esc[k].every((c) => typeof c === "string" && c.length === 1)) refuse(`escape_rules.${k} must be a list of characters`);
  }
  for (const r of d.column_encodings) {
    if (!["ascii", "latin9", "utf-8", "binary"].includes(r.encoding)) refuse(`column_encodings: the encoding '${r.encoding}' is unknown`);
  }
  for (const r of d.float_text_rules) {
    if (r.form !== "positional" && r.form !== "shortest") refuse(`float_text_rules: the form '${r.form}' is unknown`);
  }
  for (const r of d.text_rules) {
    if (!Object.prototype.hasOwnProperty.call(TEXT_CHECKS, r.kind)) refuse(`text_rules: the kind '${r.kind}' cannot come from CSV text`);
  }
}

let shipped: LoadDoc | undefined;

/** Test hooks: a test replaces document() to give the load another copy of the rules, or removeDir() to make the removal fail. */
export const loadHooks = {
  removeDir: (dir: string): void => fs.rmSync(dir, { recursive: true, force: true }),
  document: (): LoadDoc => {
    if (shipped === undefined) {
      const p = shippedBulkLoadPath();
      let text: string;
      try {
        text = fs.readFileSync(p, "utf8");
      } catch (e) {
        throw new LoadRulesError(`cannot read ${p}: ${(e as Error).message}`, { cause: e });
      }
      shipped = parseBulkLoad(text, p);
    }
    return shipped;
  },
};

/** The active rows in the version range, in rule_order. */
function active<R extends { rule_order: number; is_active: boolean }>(rows: R[], version: number[]): R[] {
  return [...rows].sort((a, b) => a.rule_order - b.rule_order)
    .filter((r) => r.is_active && inRange({ min_nps: null, max_nps: null, ...(r as object) } as Ranged, version));
}

function fill(template: string, values: Record<string, string>, what: string): string {
  return template.replace(/\{([a-z_]+)\}/g, (_m, k: string) => {
    if (!Object.prototype.hasOwnProperty.call(values, k)) throw new LoadRulesError(`${what}: unknown placeholder {${k}}`);
    return values[k];
  });
}

function statement(doc: LoadDoc, key: string, version: number[], values: Record<string, string>): string {
  const row = active(doc.statements, version).find((r) => r.key === key);
  if (row === undefined) throw new LoadRulesError(`bulk-load.json has no active statement '${key}' for NPS ${version.join(".")}`);
  return fill(row.sql, values, `statement '${key}'`);
}

/** Python re.match: the pattern must match at the start of the text ('.' matches a line end too). */
function matchStart(pattern: string, text: string, flags = ""): boolean {
  return new RegExp(pattern, "sy" + flags).test(text);
}

/** Python re.fullmatch: the pattern must match the whole text. */
function fullMatcher(pattern: string, flags = ""): RegExp {
  return new RegExp(`^(?:${pattern})$`, "s" + flags);
}

function firstMatch<R extends { rule_order: number; is_active: boolean; format_type_pattern: string }>(rows: R[], version: number[], text: string, what: string): R {
  const row = active(rows, version).find((r) => matchStart(r.format_type_pattern, text));
  if (row === undefined) throw new LoadRulesError(`bulk-load.json has no active ${what} row for ${JSON.stringify(text)}`);
  return row;
}

// ---- names ---------------------------------------------------------------------------

const quoteIdent = (name: string): string => '"' + name.replace(/"/g, '""') + '"';
const quoteLiteral = (text: string): string => "'" + text.replace(/'/g, "''") + "'";

/**
 * The four refusals of the load (contract section 7.2 rule 5 and the rule
 * of the review of #1118), BEFORE any statement. The load has no name parser
 * of its own: Catalog.resolveName reads the name after this check.
 */
function checkName(what: string, raw: unknown): string {
  // The same blanks rule as foldName: the checks see the name that SQL sees.
  const name = typeof raw === "string" ? trimName(raw) : raw;
  if (typeof name !== "string" || name === "" || name.includes("\0")) {
    throw new LoadError(`${what} must be a non-empty name with no NUL character (got ${JSON.stringify(raw ?? null)})`);
  }
  if (name.startsWith('"')) {
    const inner = name.length >= 2 && name.endsWith('"') ? name.slice(1, -1) : undefined;
    if (inner === undefined || inner.replace(/""/g, "").includes('"')) {
      throw new LoadError(`${what} ${JSON.stringify(name)}: a quoted name must start and end with a double quote, with "" for a double quote inside`);
    }
    if (inner === "") throw new LoadError(`${what} ${JSON.stringify(name)}: a quoted name must not be empty`);
  } else if (name.includes('"')) {
    throw new LoadError(`${what} ${JSON.stringify(name)}: a plain name must not hold a double quote; write the name in double quotes, ` +
      'with "" for a double quote inside');
  } else if (name.includes(".")) {
    // sales.orders is no qualified name here: the load would make the table
    // "SALES.ORDERS" in the current schema. The caller quotes it or passes schema.
    throw new LoadError(`${what} ${JSON.stringify(name)}: a plain name must not hold a '.'; pass the schema in the option schema, ` +
      "or write the name in double quotes");
  }
  return name;
}

const SQL_TYPE = /^[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*(?:\(\s*[0-9]+\s*(?:,\s*[0-9]+\s*)?\))?$/;

/** [name, TYPE or null] from names and [name, type] pairs; undefined when no columns are given. */
function parseColumns(columns: unknown): [string, string | null][] | undefined {
  if (columns === undefined || columns === null) return undefined;
  if (!Array.isArray(columns)) throw new LoadError("columns must be a list of names or [name, type] pairs");
  const out: [string, string | null][] = [];
  const seen = new Set<string>();
  for (const item of columns as unknown[]) {
    let name: unknown;
    let type: unknown = null;
    if (typeof item === "string") name = item;
    else if (Array.isArray(item) && item.length === 2 && (item[1] === null || typeof item[1] === "string")) [name, type] = item as [unknown, unknown];
    else throw new LoadError(`columns: ${JSON.stringify(item)} is not a name or a [name, type] pair`);
    checkName("a column name", name);
    let sqlType: string | null = null;
    if (type !== null) {
      // The type goes into SQL text: words and an optional (n) or (n,m), nothing else.
      sqlType = (type as string).split(/\s+/).filter(Boolean).join(" ");
      if (!SQL_TYPE.test(sqlType)) throw new LoadError(`columns: ${JSON.stringify(type)} is not a column type such as INTEGER, NUMERIC(12,2) or NVARCHAR(40)`);
      sqlType = sqlType.toUpperCase();
    }
    if (seen.has(name as string)) throw new LoadError(`columns: ${JSON.stringify(name)} is given twice`);
    seen.add(name as string);
    out.push([name as string, sqlType]);
  }
  if (out.length === 0) throw new LoadError("columns must not be empty");
  return out;
}

// ---- value kinds -----------------------------------------------------------------------

/** The kinds of bulk-load.json value_kinds. */
export type ValueKind = "integer" | "float" | "decimal" | "boolean" | "date" | "timestamp" | "time" | "text" | "bytes";

/**
 * The kind of a JavaScript value (bulk-load.json value_kinds), or null for
 * null. THE ONLY LIST OF TYPES of the load. A safe integer number and a
 * bigint are integer; any other number is float; a string, a plain object
 * and an array (JSON text, as literal() writes them) are text; a Buffer or
 * Uint8Array is bytes. undefined and a Date are refused, as in literal(): a
 * Date is an instant, and NPS TIMESTAMP has no time zone. Give the
 * timestamp as text and its type in `columns`.
 */
export function valueKind(v: unknown): ValueKind | null {
  if (v === null) return null;
  if (typeof v === "boolean") return "boolean";
  if (typeof v === "bigint") return "integer";
  if (typeof v === "number") return Number.isSafeInteger(v) ? "integer" : "float";
  if (typeof v === "string") return "text";
  if (Buffer.isBuffer(v) || v instanceof Uint8Array) return "bytes";
  if (v === undefined) throw new LoadError("a value is undefined; give null for NULL");
  if (v instanceof Date) {
    throw new LoadError("a Date cannot load: NPS TIMESTAMP has no time zone, so the driver does not choose one; " +
      "give the timestamp as text, for example '2026-12-11 10:30:00', and the column type in columns");
  }
  if (Array.isArray(v) || Object.getPrototypeOf(v) === Object.prototype || Object.getPrototypeOf(v) === null) return "text";
  throw new LoadError(`a ${typeof v === "object" ? (v as object).constructor?.name ?? "object" : typeof v} value cannot load; give a number, ` +
    "bigint, boolean, string, Buffer, plain object or array, or null");
}

/** The positional text of a number text: "1e-7" gives "0.0000001". The external-table reader refuses an exponent in NUMERIC. */
function positional(t: string): string {
  const m = /^(-?)(\d+)(?:\.(\d+))?e([+-]?\d+)$/i.exec(t);
  if (m === null) return t;
  const digits = m[2] + (m[3] ?? "");
  const point = m[2].length + Number(m[4]);
  if (point <= 0) return `${m[1]}0.${"0".repeat(-point)}${digits}`;
  if (point >= digits.length) return m[1] + digits + "0".repeat(point - digits.length);
  return `${m[1]}${digits.slice(0, point)}.${digits.slice(point)}`;
}

/** The text form of a value (value_kinds), or the bytes for the kind bytes. A LoadError-free Error says why it cannot load. */
function valueText(v: unknown, kind: ValueKind, floatForm: string): string | Buffer {
  switch (kind) {
    case "boolean": return v ? "1" : "0";
    case "integer": return String(v);
    case "float": {
      const f = v as number;
      if (floatForm === "positional") {
        if (!Number.isFinite(f)) throw new Error("NaN or infinity cannot load into a NUMERIC column");
        return positional(String(f));
      }
      // The shortest text that reads back as the same double.
      if (Number.isNaN(f)) return "nan";
      if (f === Infinity) return "inf";
      if (f === -Infinity) return "-inf";
      return String(f);
    }
    case "bytes": {
      const b = v as Uint8Array;
      return Buffer.from(b.buffer, b.byteOffset, b.byteLength);
    }
    default:
      if (typeof v === "string") return v;
      return JSON.stringify(v, (_k, x: unknown) => {
        if (typeof x === "number" && !Number.isFinite(x)) throw new Error("an infinite or NaN number has no JSON form");
        if (typeof x === "bigint") return x.toString();
        return x;
      });
  }
}

// CSV: after a text_rules pattern matches, the value must also convert to
// its kind; otherwise the next rule is tried ("2024-13-45" is text).
function validDate(t: string): boolean {
  const y = Number(t.slice(0, 4));
  const m = Number(t.slice(5, 7));
  const d = Number(t.slice(8, 10));
  if (y < 1 || m < 1 || m > 12 || d < 1) return false;
  const leap = y % 4 === 0 && (y % 100 !== 0 || y % 400 === 0);
  return d <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1];
}
function validTime(t: string): boolean {
  const [h, mi, s] = t.slice(0, 8).split(":").map(Number);
  // The range of the reference (Python strptime %S takes 60 and 61).
  return h <= 23 && mi <= 59 && s <= 61;
}
const TEXT_CHECKS: Record<string, (t: string) => boolean> = {
  integer: () => true,
  decimal: () => true,
  float: (t) => !Number.isNaN(Number(t)),
  date: validDate,
  timestamp: (t) => validDate(t) && validTime(t.slice(11)),
  time: validTime,
  text: () => true,
};

class TextRules {
  private readonly rules: [RegExp, ValueKind][] = [];
  constructor(doc: LoadDoc, version: number[]) {
    for (const r of active(doc.text_rules, version)) {
      if (!Object.prototype.hasOwnProperty.call(TEXT_CHECKS, r.kind)) throw new LoadRulesError(`text_rules: the kind '${r.kind}' cannot come from CSV text`);
      this.rules.push([fullMatcher(r.pattern), r.kind as ValueKind]);
    }
  }

  kind(text: string): ValueKind {
    for (const [re, kind] of this.rules) if (re.test(text) && TEXT_CHECKS[kind](text)) return kind;
    // EXCEPTION PRIVACY: an error text never holds a field value.
    throw new LoadRulesError(`text_rules: no rule reads a value of ${text.length} characters`);
  }
}

// ---- columns ------------------------------------------------------------------------------

/** One loaded column: its name, its SQL type, how its values are written, and (for a new column) the statistics of its values. */
class Col {
  /** The name that the caller gave (a key of an object row). */
  key: string;
  kinds = new Set<ValueKind>();
  minValue: bigint | undefined;
  maxValue: bigint | undefined;
  intDigits = 0;
  scale = 0;
  maxChars = 0;
  maxBytes = 0;
  encoding = "";
  floatForm = "";
  refusals: [RegExp, string][] = [];

  constructor(readonly name: string, public sqlType: string | null) {
    this.key = name;
  }

  /** Pass 1: the kind and the statistics of one value. */
  observe(kind: ValueKind, value: unknown, csvText?: string): void {
    this.kinds.add(kind);
    // loadCsv: a conflict of kinds makes the column text, so the length of every value counts.
    if (csvText !== undefined) this.maxChars = Math.max(this.maxChars, [...csvText].length);
    if (kind === "integer") {
      const v = BigInt(value as number | bigint | string);
      if (this.minValue === undefined || v < this.minValue) this.minValue = v;
      if (this.maxValue === undefined || v > this.maxValue) this.maxValue = v;
      this.intDigits = Math.max(this.intDigits, (v < 0n ? -v : v).toString().length);
    } else if (kind === "decimal") {
      const [whole, frac = ""] = String(value).replace(/^[+-]/, "").split(".");
      this.intDigits = Math.max(this.intDigits, whole.replace(/^0+/, "").length);
      this.scale = Math.max(this.scale, frac.length);
    } else if (kind === "text") {
      this.maxChars = Math.max(this.maxChars, [...(typeof value === "string" ? value : valueText(value, "text", "") as string)].length);
    } else if (kind === "bytes") {
      this.maxBytes = Math.max(this.maxBytes, (value as Uint8Array).byteLength);
    }
  }

  stats(): Record<string, bigint | undefined> {
    return {
      min_value: this.minValue, max_value: this.maxValue, precision: BigInt(Math.max(1, this.intDigits + this.scale)),
      scale: BigInt(this.scale), max_chars: BigInt(Math.max(1, this.maxChars)), max_bytes: BigInt(Math.max(1, this.maxBytes)),
    };
  }

  /** The write rules of the column type (column_encodings, float_text_rules, value_refusals). */
  bindRules(doc: LoadDoc, version: number[]): void {
    const t = (this.sqlType as string).toUpperCase();
    this.encoding = firstMatch(doc.column_encodings, version, t, "column_encodings").encoding;
    this.floatForm = firstMatch(doc.float_text_rules, version, t, "float_text_rules").form;
    this.refusals = active(doc.value_refusals, version).filter((r) => matchStart(r.format_type_pattern, t))
      .map((r) => [fullMatcher(r.text_pattern, r.ignore_case ? "i" : ""), r.reason]);
  }
}

function mergeKind(doc: LoadDoc, version: number[], col: Col, conflictKind: string | undefined, label: string): string {
  const kinds = [...col.kinds].sort();
  if (kinds.length === 0) return doc.null_kind;
  let kind: string = kinds[0];
  for (const other of kinds.slice(1)) {
    const row = active(doc.kind_merge, version).find((r) => r.kinds.length === 2 && r.kinds.includes(kind) && r.kinds.includes(other));
    if (row === undefined) {
      if (conflictKind === undefined) throw new LoadError(`${label}: column ${col.name} holds ${kind} and ${other} values; give its type in columns`);
      return conflictKind;
    }
    kind = row.result;
  }
  return kind;
}

function typeFor(doc: LoadDoc, version: number[], col: Col, kind: string, label: string): string {
  const stats = col.stats();
  for (const row of active(doc.type_rules, version)) {
    if (row.kind !== kind) continue;
    const ok = row.limits.every((lim) => {
      const v = stats[lim.stat];
      if (v === undefined) return false;
      if (lim.min !== undefined && v < BigInt(lim.min)) return false;
      if (lim.max !== undefined && v > BigInt(lim.max)) return false;
      return true;
    });
    if (ok) return row.template.replace(/\{([a-z_]+)\}/g, (_m, k: string) => String(stats[k]));
  }
  const shown = Object.keys(stats).sort().map((k) => `${k}=${stats[k] ?? "None"}`).join(", ");
  throw new LoadRulesError(`${label}: no type rule of bulk-load.json fits the ${kind} values of column ${col.name} (${shown}); give its type in columns`);
}

// ---- the writer -------------------------------------------------------------------------

/** Escapes and encodes the fields of one record (escape_rules). */
class Writer {
  readonly nullMarker: Buffer;
  readonly delim: Buffer;
  readonly end: Buffer;
  private readonly escape: string;
  private readonly escapeByte: number;
  private readonly escaped: Set<string>;
  private readonly escapedBytes: Set<number>;
  private readonly refused: string[];

  constructor(r: LoadDoc["escape_rules"]) {
    this.nullMarker = Buffer.from(r.null_marker, "latin1");
    this.delim = Buffer.from(r.delimiter, "latin1");
    this.end = Buffer.from(r.record_end, "latin1");
    this.escape = r.escape;
    this.escapeByte = r.escape.charCodeAt(0);
    this.escaped = new Set(r.escaped_characters);
    this.escapedBytes = new Set(r.escaped_characters.map((c) => c.charCodeAt(0)));
    this.refused = r.refused_characters;
  }

  /** The bytes of one field. value is null, text or bytes. An Error says why the value cannot load. */
  field(col: Col, value: string | Buffer | null): Buffer {
    if (value === null) return this.nullMarker;
    if (col.encoding === "binary") {
      if (!Buffer.isBuffer(value)) throw new Error(`the column type ${col.sqlType} takes bytes, not text`);
      for (const c of this.refused) {
        if (value.includes(c.charCodeAt(0))) throw new Error(`the byte 0x${c.charCodeAt(0).toString(16).padStart(2, "0")} cannot load (the server refuses it)`);
      }
      const out: number[] = [];
      for (const b of value) {
        if (this.escapedBytes.has(b)) out.push(this.escapeByte);
        out.push(b);
      }
      return Buffer.from(out);
    }
    if (Buffer.isBuffer(value)) throw new Error(`bytes cannot load into the column type ${col.sqlType}`);
    for (const c of this.refused) {
      if (value.includes(c)) throw new Error(`the character U+${c.codePointAt(0)?.toString(16).toUpperCase().padStart(4, "0")} cannot load (the server refuses it)`);
    }
    for (const [re, reason] of col.refusals) {
      // EXCEPTION PRIVACY: the text names the rule, never the value.
      if (re.test(value)) throw new Error(`the value cannot load into ${col.sqlType}: ${reason}`);
    }
    let text = "";
    for (const ch of value) text += this.escaped.has(ch) ? this.escape + ch : ch;
    return encode(col.encoding, text);
  }
}

/** The bytes of a text in an encoding of column_encodings. Never a replacement character. */
function encode(encoding: string, text: string): Buffer {
  // EXCEPTION PRIVACY (review of jdbc #1117): the text names the encoding
  // and the class of the error, never the character of the value.
  const bad = (_ch: string): Error => new Error(`${encoding.toUpperCase()} cannot hold a character of the value`);
  if (encoding === "latin9") {
    const b = encodeLatin9(text);
    if (!Buffer.isBuffer(b)) throw bad(b.bad);
    return b;
  }
  if (encoding === "ascii") {
    for (const ch of text) if ((ch.codePointAt(0) as number) > 0x7f) throw bad(ch);
    return Buffer.from(text, "latin1");
  }
  if (encoding === "utf-8") {
    // A lone surrogate has no UTF-8 form; Buffer.from would write U+FFFD in silence.
    const lone = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/.exec(text);
    if (lone !== null) throw new Error("the text holds a lone surrogate, which has no UTF-8 form");
    return Buffer.from(text, "utf8");
  }
  throw new LoadRulesError(`column_encodings: unknown encoding '${encoding}'`);
}

// ---- the CSV reader -------------------------------------------------------------------------

const CSV_CHUNK = 1 << 20;

/**
 * The records of a CSV file (csv_rules): [line where the record starts,
 * fields]. A field is null for an unquoted empty field and "" for a quoted
 * empty field. The file is read in chunks, never whole.
 */
async function* csvRecords(file: string, delimiter: string, quote: string | null, rules: LoadDoc["csv_rules"]): AsyncGenerator<[number, (string | null)[]]> {
  let fh: fs.promises.FileHandle;
  try {
    fh = await fs.promises.open(file, "r");
  } catch (e) {
    throw new LoadError(`loadCsv: cannot open ${JSON.stringify(file)}: ${(e as Error).message}`, { cause: e });
  }
  const START = 0, UNQUOTED = 1, QUOTED = 2, AFTER_QUOTE = 3;
  const decoder = new TextDecoder(rules.encoding, { fatal: true });
  let fields: (string | null)[] = [];
  let buf = "";
  let state = START;
  let wasQuoted = false;
  let lineNo = 1;
  let recLine = 1;
  let first = true;
  let skipLf = false;
  let prevCr = false;
  const chunk = Buffer.alloc(CSV_CHUNK);
  try {
    for (;;) {
      const { bytesRead } = await fh.read(chunk, 0, CSV_CHUNK, null);
      let text: string;
      try {
        text = decoder.decode(chunk.subarray(0, bytesRead), { stream: bytesRead > 0 });
      } catch (e) {
        throw new LoadError(`loadCsv: line ${lineNo} of ${JSON.stringify(file)} is not ${rules.encoding}: ${(e as Error).message}`, { cause: e });
      }
      if (first && text.length > 0) {
        first = false;
        if (rules.strip_bom && text.startsWith("﻿")) text = text.slice(1);
      }
      for (const ch of text) {
        // The physical line of this character; CR, LF and CR LF end a line.
        const atLine = lineNo;
        if (ch === "\r") {
          lineNo++;
          prevCr = true;
        } else {
          if (ch === "\n" && !prevCr) lineNo++;
          prevCr = false;
        }
        if (skipLf) {
          skipLf = false;
          if (ch === "\n") continue; // the LF of a CR LF that ended a record
        }
        const lineEnd = ch === "\r" || ch === "\n";
        if (state === START && fields.length === 0) {
          recLine = atLine;
          if (lineEnd && rules.skip_empty_lines) { // an empty line
            skipLf = ch === "\r";
            continue;
          }
        }
        if (state === QUOTED) { // a quoted field may hold the delimiter and line ends
          if (ch === quote) state = AFTER_QUOTE;
          else buf += ch;
          continue;
        }
        if (state === AFTER_QUOTE && ch === quote) { // "" inside a quoted field
          buf += ch;
          state = QUOTED;
          continue;
        }
        if (ch === delimiter || lineEnd) {
          fields.push(buf !== "" || wasQuoted ? buf : null);
          buf = "";
          wasQuoted = false;
          state = START;
          if (lineEnd) {
            yield [recLine, fields];
            fields = [];
            skipLf = ch === "\r";
          }
          continue;
        }
        if (state === AFTER_QUOTE) throw new LoadError(`loadCsv: line ${atLine}: a character other than the delimiter or a line end follows a closing quote`);
        if (state === START && quote !== null && ch === quote) {
          state = QUOTED;
          wasQuoted = true;
          continue;
        }
        state = UNQUOTED;
        buf += ch;
      }
      if (bytesRead === 0) break;
    }
  } finally {
    await fh.close();
  }
  if (state === QUOTED) throw new LoadError(`loadCsv: the quoted field that starts on line ${recLine} has no closing quote`);
  if (buf !== "" || fields.length > 0 || wasQuoted) {
    fields.push(buf !== "" || wasQuoted ? buf : null);
    yield [recLine, fields];
  }
}

// ---- the load --------------------------------------------------------------------------------

/** What the load needs from a connection (a Connection or a pool lease). */
type LoadHost = Connection;

function checkCommon(table: unknown, o: LoadOptions): { create: string; maxErrors: number } {
  checkName("table", table);
  if (o.schema !== undefined && o.schema !== null) checkName("schema", o.schema);
  const create = o.create ?? "if_missing";
  if (create !== "if_missing" && create !== "never") throw new LoadError(`create must be "if_missing" or "never" (got ${JSON.stringify(create)})`);
  const maxErrors = o.maxErrors ?? 0;
  if (typeof maxErrors !== "number" || !Number.isSafeInteger(maxErrors) || maxErrors < 0) {
    throw new LoadError(`maxErrors must be an integer of 0 or more (got ${JSON.stringify(maxErrors)})`);
  }
  return { create, maxErrors };
}

/** The bad rows that the server logged in the .nzlog file of the load ("Found bad records"): row is the 1-based record of the file. */
const BAD_RECORD = /^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$/;
/**
 * The CSV line of each loaded record, kept sparse (SPARSE CSV LINE MAP,
 * review of jdbc #1117). Most records start on line record + header lines;
 * only a record after a skipped empty line or after a quoted line break
 * changes that offset. The map keeps one entry for each change, never one
 * for each record: a load of 200 million rows keeps a few numbers.
 */
export class LineMap {
  private readonly from: number[] = [];
  private readonly offset: number[] = [];
  count = 0;

  /** Record `record` (1, 2, ... in order) starts on `line`. */
  add(record: number, line: number): void {
    const d = line - record;
    if (this.offset.length === 0 || this.offset[this.offset.length - 1] !== d) {
      this.from.push(record);
      this.offset.push(d);
    }
    this.count = record;
  }

  /** The number of offset changes that the map holds. */
  get entries(): number {
    return this.from.length;
  }

  /** The line where record `record` starts, or undefined for a record that was not added. */
  line(record: number): number | undefined {
    if (record < 1 || record > this.count) return undefined;
    let lo = 0;
    let hi = this.from.length - 1;
    while (lo < hi) { // the last change at or before the record
      const mid = (lo + hi + 1) >> 1;
      if (this.from[mid] <= record) lo = mid;
      else hi = mid - 1;
    }
    return record + this.offset[lo];
  }
}

function badRowsOf(work: string, cols: Col[], lineOf: LineMap | undefined, log: Logger): LoadBadRow[] {
  const bad: LoadBadRow[] = [];
  let names: string[];
  try {
    names = fs.readdirSync(work).sort();
  } catch (e) {
    log.warn(`smartwire: load: cannot list the work directory ${JSON.stringify(work)}: ${(e as Error).message}`);
    return bad;
  }
  for (const name of names) {
    if (!name.endsWith(".nzlog") && !name.includes(".nzlog.")) continue;
    let text: string;
    try {
      text = fs.readFileSync(path.join(work, name), "utf8");
    } catch (e) {
      log.warn(`smartwire: load: cannot read the load log ${name}: ${(e as Error).message}`);
      continue;
    }
    for (const line of text.split(/\r?\n/)) {
      const hit = BAD_RECORD.exec(line);
      if (hit === null) continue;
      const row = Number(hit[1]);
      const colno = Number(hit[2]);
      const item: LoadBadRow = { row, column: colno > 0 && colno <= cols.length ? cols[colno - 1].name : colno, type: hit[3].trim(), reason: hit[4].trim() };
      const csvLine = lineOf?.line(row);
      if (csvLine !== undefined) item.line = csvLine;
      bad.push(item);
    }
  }
  return bad;
}

/**
 * The class of a server reason, without the field content that the server
 * quotes after it: 'text field too long for column, "t"[o]' gives
 * 'text field too long for column'. LOG PRIVACY rule: a log line at warning
 * or info, and an error text, never hold a row value.
 */
function reasonClass(reason: string): string {
  const cut = reason.search(/,?\s*["']/);
  return (cut < 0 ? reason : reason.slice(0, cut)).trim() || "bad row";
}

/** The bad rows for a message: row, column, type and the class of the reason only. badRows holds the full reasons. */
function describeBad(bad: LoadBadRow[], full = false): string {
  const shown = bad.slice(0, 10).map((b) => `row ${b.row}${b.line !== undefined ? ` line ${b.line}` : ""} (column ${b.column}, ${b.type}): ` +
    (full ? b.reason : reasonClass(b.reason))).join("; ");
  return shown + (bad.length > 10 ? `; and ${bad.length - 10} more` : "");
}

/**
 * Where the rows of a failed load are. In an open transaction of the caller
 * the INSERT already ran there: the text names rollback(), never "nothing
 * is loaded".
 */
const kept = (ownTx: boolean): string => (ownTx ? "; the load is rolled back" : "; the INSERT ran in your open transaction, and the driver marked it failed: call rollback() (commit() rolls back and throws)");

interface Plan {
  label: string;
  table: string;
  schema: string | null;
  create: string;
  maxErrors: number;
  given: [string, string | null][] | undefined;
  names: string[] | undefined;
  /** Pass 1: the statistics of every value; returns the number of rows. */
  pass1: (cols: Col[]) => Promise<number>;
  /** Pass 2: write the records; returns the number of rows written. */
  pass2: (cols: Col[], w: Writer, out: (b: Buffer) => Promise<void>) => Promise<number>;
  conflictKind: string | undefined;
  lineOf: LineMap | undefined;
  options: LoadOptions;
}

async function load(conn: LoadHost, p: Plan): Promise<LoadResult> {
  const { label } = p;
  // The four refusals come before any statement: of the table, the schema and every column.
  const precheck = (n: string): string => checkName("a column name", n);
  if (p.given !== undefined) p.given.forEach(([n]) => precheck(n));
  if (p.names !== undefined) p.names.forEach(precheck);
  if (conn.inTransaction && conn.transactionFailed) {
    throw new LoadError(`${label}: the open transaction is aborted (a statement failed); call rollback() first. Nothing was sent`, { sqlstate: "25P02" });
  }
  const doc = loadHooks.document();
  const env = conn.batchEnv();
  // The metadata reads of the load (version, identifier_case, the current
  // schema, the columns) stop with the timeout and the signal of the load.
  const callOptions = { timeout: p.options.timeout, signal: p.options.signal };
  const cat = new Catalog(conn, undefined, callOptions);
  const version = await cat.version();
  // Owner rule: names follow the SQL identifier rules, through the ONE name
  // function of the driver (contract section 5.1). Every name is read before
  // any statement of the load that changes anything.
  const table = await cat.resolveName(p.table);
  let schema = p.schema === null ? null : await cat.resolveName(p.schema);
  const givenBy = new Map<string, string>();
  const column = async (n: string): Promise<string> => {
    const r = await cat.resolveName(n);
    const before = givenBy.get(r);
    if (before !== undefined && before !== n) throw new LoadError(`${label}: the column names ${JSON.stringify(before)} and ${JSON.stringify(n)} are the same name ${quoteIdent(r)}`);
    givenBy.set(r, n);
    return r;
  };
  let given: [string, string | null][] | undefined;
  let names: string[] | undefined;
  if (p.given !== undefined) {
    given = [];
    for (const [n, t] of p.given) given.push([await column(n), t]);
  } else if (p.names !== undefined) {
    names = [];
    for (const n of p.names) names.push(await column(n));
  }
  if (given !== undefined) names = given.map(([n]) => n);
  // Two names that are one column never reach the server (review of
  // #1110, N3): for a new and an existing table, before any file exists.
  const seen = new Set<string>();
  for (const n of names ?? []) {
    if (seen.has(n)) throw new LoadError(`${label}: the column ${JSON.stringify(n)} is given twice`);
    seen.add(n);
  }

  if (schema === null) {
    const r = await conn.query(statement(doc, "current_schema", version, {}), undefined, { ...callOptions, rowMode: "array" });
    const v = (r.rows[0] as unknown as unknown[] | undefined)?.[0];
    if (typeof v !== "string" || v === "") throw new LoadError(`${label}: the server gave no current schema (${JSON.stringify(v ?? null)})`);
    schema = v;
  }
  let existing: [string, string][] | undefined;
  try {
    const rows = await cat.run("columns", { schema, relation: table });
    const kind = String(rows[0].relation_type);
    if (!doc.target_relation_types.includes(kind)) throw new LoadError(`${label}: ${schema}.${table} is a ${kind}, not a table`);
    existing = rows.map((r) => [String(r.attname), String(r.format_type).toUpperCase()]);
  } catch (e) {
    if (!(e instanceof CatalogNotFoundError)) throw e;
  }
  if (existing === undefined && p.create === "never") {
    throw new CatalogNotFoundError(`${label}: the table ${schema}.${table} does not exist and create is "never"`);
  }

  // The plan: the columns in load order.
  let cols: Col[];
  if (existing !== undefined) {
    const byName = new Map(existing);
    const list = names ?? existing.map(([n]) => n);
    cols = list.map((n) => {
      const t = byName.get(n);
      if (t === undefined) {
        throw new LoadError(`${label}: ${schema}.${table} has no column ${JSON.stringify(n)} (a plain name folds to the case of the server; ` +
          `the columns are ${existing?.map(([c]) => c).join(", ")})`);
      }
      return new Col(n, t); // the type of the table decides, also when columns gives one
    });
  } else {
    if (names === undefined) throw new LoadError(`${label}: ${schema}.${table} does not exist, and the rows give no column names: pass columns`);
    const types = new Map(given ?? []);
    cols = names.map((n) => new Col(n, types.get(n) ?? null));
  }
  for (const c of cols) c.key = givenBy.get(c.name) ?? c.name;
  const qualified = quoteIdent(schema) + "." + quoteIdent(table);
  let createSql: string | undefined;
  if (existing === undefined) {
    if (cols.some((c) => c.sqlType === null)) {
      // Every value of the file or of the rows, never a sample.
      const n = await p.pass1(cols);
      const untyped = cols.find((c) => c.sqlType === null);
      if (n === 0 && untyped !== undefined) {
        // Review of #1110 (N5): with no row no rule can choose the type.
        throw new LoadError(`${label}: the load has no row, so column ${untyped.name} has no value to take its type from; ` +
          `give its type in columns, for example ["${untyped.name}", "INTEGER"]`);
      }
      for (const c of cols) if (c.sqlType === null) c.sqlType = typeFor(doc, version, c, mergeKind(doc, version, c, p.conflictKind, label), label);
    }
    createSql = statement(doc, "create_table", version, { table: qualified, columns: cols.map((c) => `${quoteIdent(c.name)} ${c.sqlType}`).join(", ") });
  }
  for (const c of cols) c.bindRules(doc, version);
  const writer = new Writer(doc.escape_rules);

  // A private directory (mkdtemp: mode 0700), inside localDataDir when it is
  // set, so the containment checks of the driver pass unchanged.
  let work: string;
  try {
    const base = sqlPath(fs.realpathSync.native(normalPath(env.localDataDir ?? os.tmpdir())));
    work = fs.mkdtempSync(path.join(base, "smartwire-load-"));
  } catch (e) {
    throw new LoadError(`${label}: cannot create the temporary directory: ${(e as Error).message}`, { cause: e });
  }
  try {
    const data = path.join(work, "rows.txt");
    // The paths go into SQL text as literals: no NUL and no line end.
    if (/[\0\r\n]/.test(data)) throw new LoadError(`${label}: the temporary directory ${JSON.stringify(work)} has a control character in its name`);
    let fh: fs.promises.FileHandle;
    try {
      const C = fs.constants;
      // O_EXCL and O_NOFOLLOW: never write through a name that is there.
      fh = await fs.promises.open(data, C.O_WRONLY | C.O_CREAT | C.O_EXCL | (C.O_NOFOLLOW ?? 0), 0o600);
    } catch (e) {
      throw new LoadError(`${label}: cannot create the data file: ${(e as Error).message}`, { cause: e });
    }
    let sent: number;
    try {
      const parts: Buffer[] = [];
      let size = 0;
      const out = async (b: Buffer): Promise<void> => {
        parts.push(b);
        size += b.length;
        if (size >= CSV_CHUNK) {
          await fh.write(Buffer.concat(parts));
          parts.length = 0;
          size = 0;
        }
      };
      sent = await p.pass2(cols, writer, out);
      if (parts.length) await fh.write(Buffer.concat(parts));
    } finally {
      await fh.close();
    }
    return await execute(conn, doc, version, p, qualified, cols, createSql, data, work, sent, env.log);
  } finally {
    try {
      loadHooks.removeDir(work);
    } catch (e) {
      env.log.warn(`smartwire: ${label}: cannot remove the temporary directory ${JSON.stringify(work)}: ${(e as Error).message}`);
    }
  }
}

async function execute(conn: LoadHost, doc: LoadDoc, version: number[], p: Plan, qualified: string, cols: Col[], createSql: string | undefined,
  data: string, work: string, sent: number, log: Logger): Promise<LoadResult> {
  const { label, maxErrors } = p;
  const options = { timeout: p.options.timeout, signal: p.options.signal };
  // MAXERRORS is maxErrors + 1: NPS fails the statement when the count of
  // bad rows REACHES MAXERRORS, and MAXERRORS 0 means no limit.
  const seenOptions = new Set<string>();
  const using = active(doc.using_options, version).filter((r) => !seenOptions.has(r.option) && seenOptions.add(r.option))
    .map((r) => `${r.option} ${fill(r.value, { maxerrors: String(maxErrors + 1), logdir: quoteLiteral(sqlPath(work)) }, `using option ${r.option}`)}`).join(" ");
  const insertSql = statement(doc, "insert", version, {
    table: qualified,
    target_columns: cols.map((c) => quoteIdent(c.name)).join(", "),
    file: quoteLiteral(sqlPath(data)),
    external_columns: cols.map((c) => `${quoteIdent(c.name)} ${c.sqlType}`).join(", "),
    options: using,
  });
  // No open transaction: the load owns one transaction for CREATE TABLE and
  // the INSERT, so a failure leaves neither a table nor rows. In an open
  // transaction of the caller the load runs there and never commits.
  const ownTx = !conn.inTransaction;
  let created = false;
  let inserted = 0;
  let bad: LoadBadRow[] = [];
  const run = async (c: LoadHost): Promise<void> => {
    if (createSql !== undefined) {
      await c.query(createSql, undefined, options);
      created = true;
    }
    if (sent === 0) return;
    c.expectLoad(data);
    try {
      await insert(c);
    } catch (e) {
      // The INSERT was sent. When a check of the driver fails after it, the
      // server can still hold the rows in the open transaction. Mark that
      // transaction failed: commit() then rolls back and throws, so the
      // rows of a failed load are never committed (also in the caller's
      // transaction and in a transaction() block of the caller).
      c.failTransaction();
      throw e;
    }
  };
  const insert = async (c: LoadHost): Promise<void> => {
    let res: Result | undefined;
    let failure: unknown;
    try {
      res = await c.query(insertSql, undefined, options);
    } catch (e) {
      failure = e;
    }
    const guard = c.endLoadExpect();
    if (guard.refused !== undefined) {
      throw new LoadError(`${label}: ${guard.refused}; the load fails${kept(ownTx)}`, { cause: failure });
    }
    if (failure !== undefined) {
      bad = badRowsOf(work, cols, p.lineOf, log);
      // The bad-rows error only when the server logged more bad rows than
      // maxErrors allows (review of #1118). Any other server error keeps
      // its own text and sqlstate (57014 for a cancel), with the bad rows.
      if (bad.length > maxErrors) {
        throw new BadRowsError(`${label}: the server refused ${bad.length} of ${sent} rows, and maxErrors is ${maxErrors}, so nothing is loaded: ` +
          `${describeBad(bad)}${ownTx ? "" : kept(ownTx)}`, bad, sent, { cause: failure });
      }
      if (failure instanceof SmartWireError && bad.length) failure.badRows = bad;
      throw failure;
    }
    // A count from a file that the driver did not send is no proof of a load.
    if (!guard.served) throw new LoadError(`${label}: the server did not read the client file of the load${kept(ownTx)}`);
    const tag = res?.command ?? "";
    const m = /^INSERT [0-9]+ ([0-9]+)$/.exec(tag);
    if (m === null) throw new LoadError(`${label}: the INSERT gave the command tag ${JSON.stringify(tag)}, not 'INSERT 0 <rows>'${kept(ownTx)}`);
    inserted = Number(m[1]);
    if (inserted > sent) throw new LoadError(`${label}: the server inserted ${inserted} rows, but ${sent} were sent${kept(ownTx)}`);
    bad = badRowsOf(work, cols, p.lineOf, log);
    if (sent - inserted > maxErrors) {
      // MAXERRORS should have failed the statement; a load never drops a row in silence.
      throw new BadRowsError(`${label}: the server inserted ${inserted} of ${sent} rows, and maxErrors is ${maxErrors}: ` +
        `${describeBad(bad) || "no bad row is logged"}${kept(ownTx)}`, bad, sent);
    }
  };
  try {
    if (ownTx) await conn.transaction(run);
    else await run(conn);
  } catch (e) {
    if (created && !ownTx) await dropCreated(conn, statement(doc, "drop_table", version, { table: qualified }), qualified, label, log);
    throw e;
  }
  const result: LoadResult = { table: qualified, sent, inserted, rejected: sent - inserted, created, badRows: bad };
  // Contract 7.2 rule 6: the counts of every load. Counts only, never a value.
  const counts = `smartwire: ${label}: ${qualified}: ${sent} rows sent, ${inserted} inserted, ${result.rejected} rejected`;
  if (log.info !== undefined) log.info(counts);
  else log.debug?.(counts);
  if (result.rejected) {
    log.warn(`smartwire: ${label}: ${qualified}: ${result.rejected} rows rejected (maxErrors ${maxErrors}): ${describeBad(bad) || "no bad row is logged"}; ` +
      "the full reasons are in badRows");
    // The full server reasons can quote the field: debug only.
    if (bad.length) log.debug?.(`smartwire: ${label}: the server reasons: ${describeBad(bad, true)}`);
  }
  return result;
}

/** A table that the load created in the caller's transaction must not stay after a failed load. */
async function dropCreated(conn: LoadHost, sql: string, qualified: string, label: string, log: Logger): Promise<void> {
  if (conn.isClosed) return; // the server rolls back the transaction of a closed session
  if (conn.transactionFailed) {
    log.warn(`smartwire: ${label}: the load failed and the transaction is aborted; rollback() removes the table ${qualified} that the load created`);
    return;
  }
  if (!conn.inTransaction) return;
  try {
    await conn.query(sql);
  } catch (e) {
    log.warn(`smartwire: ${label}: DROP TABLE ${qualified} after the failed load failed: ${(e as Error).message}; rollback() removes it`);
  }
}

const rowError = (label: string, where: string, col: Col, e: unknown): LoadError =>
  new LoadError(`${label}: ${where}, column ${col.name}: ${(e as Error).message}`, { cause: e });

const isPlainObject = (v: unknown): v is Record<string, unknown> =>
  typeof v === "object" && v !== null && !Array.isArray(v) && !Buffer.isBuffer(v) && !(v instanceof Uint8Array) &&
  (Object.getPrototypeOf(v) === Object.prototype || Object.getPrototypeOf(v) === null);

/**
 * Load rows from memory into a table (CATALOG-AND-LOAD.md 7.1).
 *
 * rows: arrays of values, or objects whose keys name the columns (every
 * row must have exactly the keys of the first row). A new table takes its
 * column types from `columns` pairs or from the type rules of
 * bulk-load.json (every value counts). An existing table's types decide.
 * Returns the LoadResult; a bad row fails the load unless maxErrors allows it.
 */
export async function loadRows(conn: Connection, table: string, rows: Iterable<LoadRow>, options: LoadOptions = {}): Promise<LoadResult> {
  const label = "loadRows";
  const { create, maxErrors } = checkCommon(table, options);
  const given = parseColumns(options.columns);
  if (rows === null || rows === undefined || typeof rows === "string" || isPlainObject(rows) || typeof (rows as Iterable<unknown>)[Symbol.iterator] !== "function") {
    throw new LoadError("loadRows: rows must be a list of rows");
  }
  const list: unknown[] = Array.isArray(rows) ? rows : [...rows];
  const mapping = list.length > 0 && isPlainObject(list[0]);
  const names = mapping && given === undefined ? Object.keys(list[0] as object) : undefined;

  const valuesOf = (k: number, row: unknown, cols: Col[]): unknown[] => {
    if (mapping) {
      if (!isPlainObject(row)) throw new LoadError(`loadRows: row ${k} is not an object like row 1`);
      const keys = Object.keys(row);
      // An extra key would be a value that the load drops.
      if (keys.length !== cols.length || !cols.every((c) => Object.prototype.hasOwnProperty.call(row, c.key))) {
        throw new LoadError(`loadRows: row ${k} has the keys ${JSON.stringify(keys.sort())}, and the loaded columns are ${JSON.stringify(cols.map((c) => c.key))}`);
      }
      return cols.map((c) => row[c.key]);
    }
    if (!Array.isArray(row)) throw new LoadError(`loadRows: row ${k} is not an array`);
    if (row.length !== cols.length) throw new LoadError(`loadRows: row ${k} has ${row.length} values, and ${cols.length} columns are loaded`);
    return row;
  };
  const kindOf = (k: number, col: Col, v: unknown): ValueKind | null => {
    try {
      return valueKind(v);
    } catch (e) {
      throw rowError(label, `row ${k}`, col, e);
    }
  };
  return load(conn, {
    label, table, schema: options.schema ?? null, create, maxErrors, given, names, conflictKind: undefined, lineOf: undefined, options,
    pass1: async (cols) => {
      list.forEach((row, i) => {
        valuesOf(i + 1, row, cols).forEach((v, j) => {
          const kind = kindOf(i + 1, cols[j], v);
          if (kind !== null) cols[j].observe(kind, v);
        });
      });
      return list.length;
    },
    pass2: async (cols, w, out) => {
      for (let i = 0; i < list.length; i++) {
        const fields = valuesOf(i + 1, list[i], cols).map((v, j) => {
          const col = cols[j];
          const kind = kindOf(i + 1, col, v);
          try {
            return w.field(col, kind === null ? null : valueText(v, kind, col.floatForm));
          } catch (e) {
            if (e instanceof LoadRulesError) throw e;
            throw rowError(label, `row ${i + 1}`, col, e);
          }
        });
        await out(Buffer.concat([...fields.flatMap((f, j) => (j ? [w.delim, f] : [f])), w.end]));
      }
      return list.length;
    },
  });
}

/**
 * Load a CSV file into a table (CATALOG-AND-LOAD.md 7.1).
 *
 * The file is UTF-8 (csv_rules of bulk-load.json; a BOM is removed).
 * header true: the first record names the columns; `columns` replaces those
 * names. An unquoted empty field is NULL and a quoted empty field ("") is
 * the empty string. A new table takes its types from the text rules and the
 * type rules: the load reads EVERY row of the file before it decides. The
 * values go to the server as their CSV text. A bad row names its CSV line.
 */
export async function loadCsv(conn: Connection, table: string, file: string, options: LoadCsvOptions = {}): Promise<LoadResult> {
  const label = "loadCsv";
  const { create, maxErrors } = checkCommon(table, options);
  const given = parseColumns(options.columns);
  if (typeof file !== "string" || file === "") throw new LoadError("loadCsv: file must be the path of a CSV file");
  const header = options.header ?? true;
  const delimiter = options.delimiter ?? ",";
  const quote = options.quote === undefined ? '"' : options.quote;
  for (const [what, ch, mayBeNull] of [["delimiter", delimiter, false], ["quote", quote, true]] as const) {
    if (ch === null && mayBeNull) continue;
    if (typeof ch !== "string" || [...ch].length !== 1 || ch === "\r" || ch === "\n") {
      throw new LoadError(`loadCsv: ${what} must be one character, not CR or LF (got ${JSON.stringify(ch)})`);
    }
  }
  if (quote === delimiter) throw new LoadError("loadCsv: the quote and the delimiter must differ");
  const doc = loadHooks.document();
  const rules = doc.csv_rules;

  async function* records(): AsyncGenerator<[number, (string | null)[]]> {
    const it = csvRecords(file, delimiter, quote, rules);
    if (header && (await it.next()).done) throw new LoadError(`loadCsv: ${JSON.stringify(file)} has no header line`);
    yield* it;
  }
  let names: string[] | undefined;
  if (header) {
    const it = csvRecords(file, delimiter, quote, rules);
    const first = await it.next();
    await it.return(undefined);
    if (first.done) throw new LoadError(`loadCsv: ${JSON.stringify(file)} has no header line`);
    if (given === undefined) {
      const [line, fields] = first.value;
      if (fields.some((n) => n === null || n === "")) throw new LoadError(`loadCsv: the header on line ${line} has an empty name`);
      names = fields as string[];
    }
  }
  const lineOf = new LineMap();
  let textRules: TextRules | undefined;
  const checked = (line: number, fields: (string | null)[], cols: Col[]): (string | null)[] => {
    if (fields.length !== cols.length) throw new LoadError(`loadCsv: line ${line} has ${fields.length} fields, and ${cols.length} columns are loaded`);
    return fields;
  };
  return load(conn, {
    label, table, schema: options.schema ?? null, create, maxErrors, given, names, conflictKind: rules.conflict_kind, lineOf, options,
    pass1: async (cols) => {
      // The version read stops with the timeout and the signal of the load too.
      textRules ??= new TextRules(doc, await new Catalog(conn, undefined, { timeout: options.timeout, signal: options.signal }).version());
      let n = 0;
      for await (const [line, fields] of records()) {
        n++;
        checked(line, fields, cols).forEach((text, j) => {
          if (text === null) return;
          const kind = (textRules as TextRules).kind(text);
          cols[j].observe(kind, text, text);
        });
      }
      return n;
    },
    pass2: async (cols, w, out) => {
      let n = 0;
      for await (const [line, fields] of records()) {
        const row = checked(line, fields, cols).map((text, j) => {
          try {
            return w.field(cols[j], text);
          } catch (e) {
            if (e instanceof LoadRulesError) throw e;
            throw rowError(label, `row ${n + 1} (line ${line})`, cols[j], e);
          }
        });
        await out(Buffer.concat([...row.flatMap((f, j) => (j ? [w.delim, f] : [f])), w.end]));
        n++;
        lineOf.add(n, line);
      }
      return n;
    },
  });
}

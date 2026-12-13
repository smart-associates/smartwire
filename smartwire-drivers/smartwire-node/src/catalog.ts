// The catalog API and the DDL reconstruction (the design of Issue #944).
//
// Every catalog query and every DDL rule is DATA: a row of
// catalog-queries.json, an exact copy of the shared file of the smartwire
// repository. This module is only the reader: it picks the first active row
// for the NPS version, fills the identifiers, sends the values through the
// parameter API of the driver, and renders the DDL clauses in the order that
// the file gives. A new query or a changed DDL rule is a change of the
// file, not of this code.
//
// A failed catalog read raises an error. It never returns an empty list.

import * as fs from "node:fs";
import * as path from "node:path";
import { SmartWireError } from "./errors";
import { blockCommentEnd, lineCommentEnd } from "./sql";
import type { QueryOptions, Value } from "./types";

/** One catalog row: the columns of the query, by lower-case name. */
export type CatalogRow = Record<string, Value>;

/** The parameters of a catalog query, by the names of the file (or the same names in camelCase). */
export type CatalogParams = Record<string, string | number | bigint | null | undefined>;

/** The connection calls that the catalog needs. */
export interface CatalogHost {
  query(sql: string, params?: readonly unknown[], options?: QueryOptions): Promise<{ columns: { name: string }[]; rows: unknown[] }>;
}

interface ParamDef { name: string; kind: "value" | "like" | "int" | "identifier"; default?: unknown; required?: boolean }
/** @internal */
export interface Ranged { rule_order: number; is_active: boolean; min_nps: string | null; max_nps: string | null }
interface QueryRow extends Ranged {
  key: string; view: string | null; xdb_view: string | null; empty_means: "not_found" | "empty"; sql: string;
  params: ParamDef[]; columns: string[];
}
interface Part { if?: string; if_set?: string; then: string; else?: string }
interface Clause {
  source?: string; if?: string; if_set?: string; group_by?: string; lists?: Record<string, string>; new_statement?: boolean;
  prefix?: string; template: string; separator?: string; suffix?: string; if_empty?: string; parts?: Record<string, Part>;
}
interface Guard { field: string; in?: unknown[]; set?: boolean; reason: string }
interface DdlObject extends Ranged {
  object: string; params: ParamDef[]; sources: Record<string, string>; object_source: string; guards?: Guard[];
  clause_order: string[]; clauses: Record<string, Clause>;
}
/** @internal The shape of catalog-queries.json. */
export interface CatalogDoc {
  version: number;
  queries: QueryRow[];
  parameter_contract?: { like_escape?: string };
  identifier_folds?: IdentifierFolds;
  ddl: { statement_terminator: string; objects: DdlObject[]; export?: { order?: ExportRow[]; schema_check?: SchemaCheck } };
}
/** The section identifier_folds of the file: how a named function reads a name (contract section 5.1). */
interface IdentifierFolds {
  query: string; name_params: string[]; pattern_params: string[];
  rows: { rule_order: number; is_active: boolean; identifier_case: string; fold: string }[];
}
/** ddl.export.schema_check: the list query that must find the schema, and the column that must equal its name. */
interface SchemaCheck { list_query: string; list_args?: Record<string, string>; list_values?: Record<string, unknown>; match_field: string }
/** One row of ddl.export.order: which objects to list, and the DDL rule for each. */
interface ExportRow extends Ranged {
  object: string; list_query: string; list_args?: Record<string, string>; list_values?: Record<string, unknown>;
  ddl_params: Record<string, string>; sort_field?: string | null;
}

/** A refusal of the catalog reader: a bad call, a bad file, a missing object or a refused object. */
export class CatalogError extends SmartWireError {
  constructor(message: string, cause?: unknown) {
    super(message, { cause });
  }
}

/**
 * An exact lookup found no row: no such object (or no right to see it).
 * It is a CatalogError, so a catch of CatalogError still sees it.
 */
export class CatalogNotFoundError extends CatalogError {}

function notFound(message: string, cause?: unknown): CatalogNotFoundError {
  return new CatalogNotFoundError(`catalog: ${message}`, cause);
}

function err(message: string, cause?: unknown): CatalogError {
  return new CatalogError(`catalog: ${message}`, cause);
}

/** The path of the shipped copy of catalog-queries.json: next to package.json. */
export function shippedCatalogQueriesPath(): string {
  let dir = __dirname;
  for (let i = 0; i < 4; i++) {
    const candidate = path.join(dir, "catalog-queries.json");
    if (fs.existsSync(candidate) && fs.existsSync(path.join(dir, "package.json"))) return candidate;
    dir = path.dirname(dir);
  }
  throw err("cannot find catalog-queries.json of the smartwire package");
}

/** @internal Check the parts of the file that this reader depends on. */
export function checkCatalogDoc(data: unknown, label: string): CatalogDoc {
  const d = data as Partial<CatalogDoc> | null;
  if (typeof d !== "object" || d === null || !Number.isInteger(d.version) || !Array.isArray(d.queries) || d.queries.length === 0 ||
    typeof d.ddl !== "object" || d.ddl === null || !Array.isArray(d.ddl.objects) || typeof d.ddl.statement_terminator !== "string") {
    throw err(`${label} is not a catalog-queries file (version, queries, ddl.objects, ddl.statement_terminator)`);
  }
  if (d.version !== 1) throw err(`${label} has version ${d.version}; this driver reads version 1`);
  for (const q of d.queries) {
    if (typeof q?.key !== "string" || typeof q.sql !== "string" || !Array.isArray(q.params) || !Number.isInteger(q.rule_order) ||
      typeof q.is_active !== "boolean") {
      throw err(`${label}: a query row has no key, sql, params, rule_order or is_active`);
    }
  }
  for (const o of d.ddl.objects) {
    if (typeof o?.object !== "string" || typeof o.sources !== "object" || o.sources === null || !Array.isArray(o.clause_order) ||
      typeof o.clauses !== "object" || o.clauses === null || !Number.isInteger(o.rule_order) || typeof o.is_active !== "boolean") {
      throw err(`${label}: a DDL object row has no object, sources, clause_order, clauses, rule_order or is_active`);
    }
  }
  return d as CatalogDoc;
}

let shipped: CatalogDoc | undefined;

function shippedDoc(): CatalogDoc {
  if (shipped === undefined) {
    const p = shippedCatalogQueriesPath();
    let data: unknown;
    try {
      data = JSON.parse(fs.readFileSync(p, "utf8"));
    } catch (e) {
      throw err(`cannot read ${p}: ${(e as Error).message}`, e);
    }
    shipped = checkCatalogDoc(data, p);
  }
  return shipped;
}

// ---- versions and row choice -----------------------------------------------------

/** 'Release 7.2.1.11-P2 [Build 7]' or '11.2.1.10' gives [11, 2, 1, 10]. */
export function parseNpsVersion(text: string): number[] {
  const m = /(\d+(?:\.\d+)*)/.exec(String(text).split("Release").slice(1).join("Release") || String(text));
  if (m === null) throw err(`no NPS version in ${JSON.stringify(String(text).slice(0, 80))}`);
  return m[1].split(".").map(Number);
}

function cmp(a: number[], b: number[]): number {
  for (let i = 0; i < Math.max(a.length, b.length); i++) {
    const x = a[i] ?? -1;
    const y = b[i] ?? -1;
    if (x !== y) return x < y ? -1 : 1;
  }
  return 0;
}

/** @internal A bound compares on as many numbers as it has: max_nps "7.2" holds 7.2.1.11. */
export function inRange(row: Ranged, version: number[]): boolean {
  if (row.min_nps !== null && row.min_nps !== undefined) {
    const b = parseNpsVersion(row.min_nps);
    if (cmp(version.slice(0, b.length), b) < 0) return false;
  }
  if (row.max_nps !== null && row.max_nps !== undefined) {
    const b = parseNpsVersion(row.max_nps);
    if (cmp(version.slice(0, b.length), b) > 0) return false;
  }
  return true;
}

/** The first active row, in rule_order, whose version range holds the version. */
function pick<R extends Ranged>(rows: R[], version: number[], what: string): R {
  const row = [...rows].sort((a, b) => a.rule_order - b.rule_order).find((r) => r.is_active && inRange(r, version));
  if (row === undefined) throw err(`no active row for ${what} on NPS ${version.join(".")}`);
  return row;
}

// ---- SQL building ------------------------------------------------------------------

/** A quoted identifier: the name exactly as NPS stores it. A NUL cannot be in a name. */
export function quoteIdent(name: unknown): string {
  const s = String(name);
  if (s.includes("\0")) throw err("an identifier contains a NUL character");
  return '"' + s.replace(/"/g, '""') + '"';
}

function quoteLiteral(text: unknown): string {
  const s = String(text);
  if (s.includes("\0")) throw err("a DDL value contains a NUL character");
  return "'" + s.replace(/'/g, "''") + "'";
}

/** [start, end, name] of each :name outside literals, quoted names and :: casts. */
function namedParams(sql: string): [number, number, string][] {
  const out: [number, number, string][] = [];
  const n = sql.length;
  let i = 0;
  while (i < n) {
    const ch = sql[i];
    if (ch === "'" || ch === '"') {
      let j = i + 1;
      while (j < n) {
        if (sql[j] === ch) {
          if (j + 1 < n && sql[j + 1] === ch) { j += 2; continue; } // '' or "" inside the text
          break;
        }
        j++;
      }
      i = j + 1;
      continue;
    }
    if (ch === "-" && sql[i + 1] === "-") { // a -- comment holds no parameter; it ends at CR or LF, as on NPS
      i = lineCommentEnd(sql, i);
      continue;
    }
    if (ch === "/" && sql[i + 1] === "*") { // a block comment (nested ones too) holds no parameter
      const e = blockCommentEnd(sql, i);
      i = e < 0 ? n : e;
      continue;
    }
    if (ch === ":") {
      if (sql[i + 1] === ":") { i += 2; continue; } // a cast such as '0'::NUMERIC
      const m = /^[A-Za-z_][A-Za-z0-9_]*/.exec(sql.slice(i + 1));
      if (m !== null) {
        out.push([i, i + 1 + m[0].length, m[0]]);
        i += 1 + m[0].length;
        continue;
      }
    }
    i++;
  }
  return out;
}

// {FROM}, {FROM:_v_view} and {IDENT:name}, found in ONE pass: a value put in
// by one placeholder is never scanned again, so a database named
// "{IDENT:schema}" stays inside its quotes.
const SQL_PLACEHOLDER = /\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}/g;

const snake = (k: string): string => k.replace(/[A-Z]/g, (c) => "_" + c.toLowerCase());

/**
 * @internal The SQL of a query row with {FROM} and {IDENT:x} filled, each
 * :name replaced by '?', and the values in order. A missing required
 * parameter is an error, never a silent NULL. allDatabases reads the
 * cross-database view of the row.
 */
export function buildQuery(row: QueryRow, params: CatalogParams = {}, allDatabases = false): { sql: string; values: unknown[] } {
  const defs = new Map(row.params.map((p) => [p.name, p]));
  const given = new Map<string, unknown>();
  for (const [k, v] of Object.entries(params)) {
    const name = defs.has(k) ? k : snake(k);
    if (!defs.has(name)) throw err(`query '${row.key}' has no parameter ${k}`);
    given.set(name, v);
  }
  const values = new Map<string, unknown>();
  for (const [name, p] of defs) {
    // null or undefined means "not given": a NULL bind would give
    // "schema LIKE NULL", zero rows, and that reads as "no tables".
    let v = given.get(name) ?? p.default ?? null;
    if (v === null && p.required) throw err(`query '${row.key}' needs the parameter '${name}'`);
    if (v !== null && typeof v !== "string" && typeof v !== "number" && typeof v !== "bigint") {
      throw err(`query '${row.key}': the parameter '${name}' must be a string or a number`);
    }
    // An empty database name must not mean "the current database" in silence.
    if (p.kind === "identifier" && v !== null && String(v) === "") throw err(`query '${row.key}': the identifier '${name}' is empty`);
    if (v !== null && p.kind === "int") {
      const n = Number(v);
      if (!Number.isSafeInteger(n)) throw err(`query '${row.key}': the parameter '${name}' must be an integer`);
      v = n;
    }
    if (v !== null && (p.kind === "value" || p.kind === "like")) v = String(v);
    values.set(name, v);
  }
  if (allDatabases) {
    if (!row.xdb_view) throw err(`query '${row.key}' has no cross-database view; give the database`);
    if ((values.get("database") ?? null) !== null) throw err(`query '${row.key}': give the database or allDatabases, not both`);
  }
  const filled = row.sql.replace(SQL_PLACEHOLDER, (_m, view: string | undefined, ident: string | undefined) => {
    if (ident === undefined) { // {FROM} or {FROM:_v_view}
      if (allDatabases && view === undefined) return row.xdb_view as string;
      const db = values.get("database") ?? null;
      const name = view ?? row.view;
      if (!name) throw err(`query '${row.key}' has {FROM} but no view`);
      return (db !== null ? quoteIdent(db) + ".." : "") + name;
    }
    const v = values.get(ident) ?? null;
    if (v === null) throw err(`query '${row.key}' needs the identifier '${ident}'`);
    return quoteIdent(v);
  });
  const out: string[] = [];
  const ordered: unknown[] = [];
  let last = 0;
  for (const [start, end, name] of namedParams(filled)) {
    if (!defs.has(name)) throw err(`query '${row.key}' uses :${name}, which is not in its params`);
    out.push(filled.slice(last, start), "?");
    ordered.push(values.get(name) ?? null);
    last = end;
  }
  out.push(filled.slice(last));
  return { sql: out.join(""), values: ordered };
}

// ---- DDL rendering -----------------------------------------------------------------

const FALSE_TEXTS = new Set(["", "f", "false", "0", "no"]);

function isTrue(v: unknown): boolean {
  if (v === null || v === undefined) return false;
  if (typeof v === "boolean") return v;
  if (typeof v === "number") return v !== 0;
  if (typeof v === "bigint") return v !== 0n;
  return !FALSE_TEXTS.has(String(v).trim().toLowerCase());
}

/** 'if_set': a value is there. DEFAULT 0 is set although '0' is not true. */
function isSet(v: unknown): boolean {
  return v !== null && v !== undefined && String(v) !== "";
}

type Get = (name: string) => unknown;

/** The test of a clause or a part: 'if' is a BOOLEAN test, 'if_set' a presence test. */
function passes(spec: { if?: string; if_set?: string }, get: Get): boolean {
  if (spec.if && !isTrue(get(spec.if))) return false;
  if (spec.if_set && !isSet(get(spec.if_set))) return false;
  return true;
}

const TEMPLATE_PLACEHOLDER = /\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}/g;

// ---- catalog values that go into the DDL as raw text ---------------------------------
//
// The DDL rules put some catalog values into the statement as they are: a
// column default, a view definition, a type text, a procedure body. Another
// user can own the object, so another user wrote that text. A value that
// ends its place in the statement makes "the DDL of one object" run other
// SQL when the caller runs it. The renderer checks each raw value and
// refuses the object when a check fails. The check does not make the DDL
// safe to run: a default, a view query and a procedure body still run with
// the rights of the user who uses the object.

/**
 * @internal The reason why `text` cannot go into a statement as raw SQL,
 * or undefined. It reads '...' literals and "..." names (a doubled quote
 * stays inside), -- comments and block comments. It refuses a ';' outside
 * them (with finalSemicolon, one ';' at the end is allowed: NPS keeps a
 * view definition with it), a literal, a name or a comment with no end, and
 * a NUL. Block comments nest, as they do on NPS: the text after the inner
 * end of a nested comment is still comment.
 */
export function unsafeFragment(text: string, finalSemicolon: boolean): string | undefined {
  if (text.includes("\0")) return "a NUL character";
  const n = text.length;
  let i = 0;
  while (i < n) {
    const ch = text[i];
    if (ch === "'" || ch === '"') {
      i++;
      for (;;) {
        if (i >= n) return ch === "'" ? "a string literal with no end" : "a quoted name with no end";
        if (text[i] === ch) {
          i++;
          if (text[i] !== ch) break;
        }
        i++;
      }
    } else if (ch === "-" && text[i + 1] === "-") {
      while (i < n && text[i] !== "\n" && text[i] !== "\r") i++;
      // The comment would take the text after the value into itself.
      if (i >= n) return "a -- comment that runs to the end of the value";
    } else if (ch === "/" && text[i + 1] === "*") {
      // Block comments nest on NPS: the comment ends at the "*/" of its own level.
      const end = blockCommentEnd(text, i);
      if (end < 0) return "a block comment with no end";
      i = end;
    } else if (ch === ";") {
      if (!finalSemicolon || text.slice(i + 1).replace(/[ \t\r\n]+$/, "") !== "") return `a ';' outside literals at offset ${i}: a second statement`;
      i++;
    } else {
      i++;
    }
  }
  return undefined;
}

// A procedure body is not SQL: only END_PROC ends it, in any case. The
// check refuses that text anywhere in the body, also inside a longer word:
// the word rule of the server is not assumed.
const BODY_OPEN = "BEGIN_PROC";
const BODY_CLOSE = "END_PROC";

function unsafeBody(text: string): string | undefined {
  if (text.includes("\0")) return "a NUL character";
  if (text.toUpperCase().includes(BODY_CLOSE)) return `the text ${BODY_CLOSE} inside the procedure body`;
  return undefined;
}

/**
 * Fill a template. `made` holds the names whose text the renderer made
 * itself (the parts of the clause, the identifier lists of a group): they
 * were checked or quoted when they were made. `ends` tells that the
 * template ends a statement; then the value at its end can end with one ';'.
 */
function fmt(template: string, lookup: Get, made: ReadonlySet<string>, ends: boolean): string {
  return template.replace(TEMPLATE_PLACEHOLDER, (m: string, name: string, how: string | undefined, at: number) => {
    const v = lookup(name);
    if (how !== undefined && (v === null || v === undefined)) {
      // A NULL must never become a quoted name or an empty literal in the
      // DDL. A rule that can meet a NULL uses if_set and leaves the clause out.
      throw err(`DDL field '${name}' is NULL and cannot be ${how === "ident" ? "an identifier" : "a literal"}`);
    }
    if (how === "ident") return quoteIdent(v);
    if (how === "literal") return quoteLiteral(v);
    const raw = v === null || v === undefined ? "" : String(v);
    if (!made.has(name)) {
      const end = at + m.length;
      const why = template.slice(0, at).endsWith(BODY_OPEN) && template.slice(end).startsWith(BODY_CLOSE)
        ? unsafeBody(raw) : unsafeFragment(raw, ends && end === template.length);
      if (why !== undefined) throw err(`the catalog value '${name}' is refused: ${why}: a catalog value could end its place in the DDL text`);
    }
    return raw;
  });
}

const has = (o: object, k: string): boolean => Object.prototype.hasOwnProperty.call(o, k);

function lookup(clause: Clause, row: CatalogRow, objRow: CatalogRow, params: Record<string, unknown>, extra: Record<string, string>): { get: Get; made: Set<string> } {
  const parts = clause.parts ?? {};
  const made = new Set([...Object.keys(parts), ...Object.keys(extra)]);
  const get: Get = (name) => {
    if (has(extra, name)) return extra[name];
    if (has(parts, name)) {
      const p = parts[name];
      // A part never ends the statement: no ';' is allowed in its raw values.
      return fmt(passes(p, get) ? p.then : p.else ?? "", get, made, false);
    }
    for (const src of [row, objRow, params]) {
      if (has(src, name)) return (src as Record<string, unknown>)[name];
    }
    throw err(`DDL field '${name}' is not in the row, the object row or the parameters`);
  };
  return { get, made };
}

/**
 * @internal Render the DDL statements of one object. fetch(key, params)
 * runs a catalog query and returns its rows with lower-case keys. Returns
 * the statements, each with its terminator.
 */
export async function renderDdl(doc: CatalogDoc, name: string, version: number[], params: Record<string, unknown>,
  fetch: (key: string, params: CatalogParams) => Promise<CatalogRow[]>): Promise<string[]> {
  const obj = pick(doc.ddl.objects.filter((o) => o.object === name), version, `DDL object '${name}'`);
  const term = doc.ddl.statement_terminator;
  const shown = JSON.stringify(params);
  const rows: Record<string, CatalogRow[]> = {};
  for (const [src, key] of Object.entries(obj.sources)) {
    const row = pick(doc.queries.filter((q) => q.key === key), version, `query '${key}'`);
    const names = new Set(row.params.map((p) => p.name));
    const own: CatalogParams = {};
    for (const [k, v] of Object.entries(params)) if (names.has(k)) own[k] = v as CatalogParams[string];
    const got = await fetch(key, own);
    // The empty_means of the query: no row where it is 'not_found' is an error.
    if (got.length === 0 && row.empty_means === "not_found") throw notFound(`no ${name} ${shown}: query '${key}' found no row: no such object`);
    rows[src] = got;
  }
  const found = rows[obj.object_source];
  // Two object rows must not give the DDL of one of them.
  if (found === undefined || found.length !== 1) throw err(`${name} ${shown}: ${found?.length ?? 0} object rows, not 1`);
  const objRow = found[0];
  for (const g of obj.guards ?? []) {
    const v = objRow[g.field];
    if ((g.in !== undefined && !g.in.includes(v)) || (g.set && !isSet(v))) {
      throw err(`${name} ${shown}: ${g.field} is ${JSON.stringify(v ?? null)}: ${g.reason}`);
    }
  }
  const statements: string[] = [];
  let current: number | undefined;
  for (const [ci, cname] of obj.clause_order.entries()) {
    const clause = obj.clauses[cname];
    if (clause === undefined) throw err(`DDL object '${name}': clause_order names the unknown clause '${cname}'`);
    const from = clause.source ? rows[clause.source] : [objRow];
    if (from === undefined) throw err(`DDL object '${name}': clause '${cname}' names the unknown source '${clause.source}'`);
    const srcRows = from.filter((r) => passes(clause, (n) => r[n]));
    // The template ends a statement when the clause makes one statement for
    // each row, or when it renders the object row only and the next clause
    // starts a new statement. Rows that a separator joins do not end one.
    const ends = clause.source ? clause.new_statement === true
      : ci + 1 >= obj.clause_order.length || obj.clauses[obj.clause_order[ci + 1]]?.new_statement === true;
    const fill = (r: CatalogRow, extra: Record<string, string>): string => {
      const l = lookup(clause, r, objRow, params, extra);
      return fmt(clause.template, l.get, l.made, ends);
    };
    const items: string[] = [];
    if (clause.group_by) {
      const groups = new Map<unknown, CatalogRow[]>();
      for (const r of srcRows) {
        const k = clause.group_by === "*" ? "*" : r[clause.group_by];
        const g = groups.get(k);
        if (g === undefined) groups.set(k, [r]);
        else g.push(r);
      }
      for (const grp of groups.values()) {
        const extra: Record<string, string> = {};
        for (const [listName, field] of Object.entries(clause.lists ?? {})) {
          extra[listName] = grp.map((r) => {
            const v = r[field];
            if (v === null || v === undefined) throw err(`DDL field '${field}' is NULL and cannot be an identifier`);
            return quoteIdent(v);
          }).join(", ");
        }
        items.push(fill(grp[0], extra));
      }
    } else {
      for (const r of srcRows) items.push(fill(r, {}));
    }
    let text: string;
    if (items.length) {
      if (clause.source && clause.new_statement) {
        for (const t of items) statements.push((clause.prefix ?? "") + t + (clause.suffix ?? ""));
        current = undefined;
        continue;
      }
      text = (clause.prefix ?? "") + items.join(clause.separator ?? "") + (clause.suffix ?? "");
    } else if (clause.source && clause.if_empty !== undefined) {
      text = clause.if_empty;
    } else {
      continue;
    }
    if (clause.new_statement || current === undefined) {
      statements.push(text);
      current = statements.length - 1;
    } else {
      statements[current] += text;
    }
  }
  return statements.map((s) => (s.trimEnd().endsWith(term) ? s : s.replace(/\n+$/, "") + term));
}

// ---- names (contract section 5.1) ------------------------------------------------------

/**
 * A fold that works on one character at a time. NPS folds each character on
 * its own and keeps a character that has no single-character form: it stores
 * icx_straße as ICX_STRAßE, while the fold of the whole text gives ICX_STRASSE
 * (the same for the lower case of a dotted capital I).
 */
function foldEach(fold: (c: string) => string): (text: string) => string {
  return (text) => [...text].map((c) => ([...fold(c)].length === 1 ? fold(c) : c)).join("");
}

const FOLDS: Record<string, (text: string) => string> = {
  upper: foldEach((c) => c.toUpperCase()),
  lower: foldEach((c) => c.toLowerCase()),
};

function foldSection(doc: CatalogDoc): IdentifierFolds {
  const f = doc.identifier_folds;
  if (typeof f !== "object" || f === null || !Array.isArray(f.rows) || typeof f.query !== "string" ||
    !Array.isArray(f.name_params) || !Array.isArray(f.pattern_params)) {
    throw err("the catalog file has no identifier_folds section");
  }
  return f;
}

/** The first active row of identifier_folds.rows, in rule_order, for the identifier_case of the server. An unknown case is an error, never a guess. */
function foldRow(doc: CatalogDoc, identifierCase: unknown): IdentifierFolds["rows"][number] {
  const rows = foldSection(doc).rows.filter((r) => r.is_active && r.identifier_case === identifierCase).sort((a, b) => a.rule_order - b.rule_order);
  if (typeof identifierCase !== "string" || rows.length === 0) {
    throw err(`no active identifier_folds row for identifier_case ${JSON.stringify(identifierCase ?? null)}`);
  }
  if (!Object.prototype.hasOwnProperty.call(FOLDS, rows[0].fold)) {
    throw err(`identifier_folds row ${JSON.stringify(identifierCase)} has the unknown fold ${JSON.stringify(rows[0].fold)}`);
  }
  return rows[0];
}

/**
 * The one name parser of the driver (the bulk load uses it too). A plain
 * name folds the way the server folds an unquoted name. A name in double
 * quotes keeps its case: the quotes go away and a doubled quote is one
 * quote. A name that starts with a double quote must end with one, with
 * every quote inside doubled. A quoted name needs no identifierCase.
 */
/**
 * A name without the SQL blanks (space, tab, CR, LF, form feed) around it.
 * SQL ignores them around a plain name and around a quoted name ("id, name"
 * in a CSV header is ID and NAME); a quoted name keeps the blanks inside its
 * quotes. Unicode spaces such as U+00A0 are no SQL blanks and stay.
 */
export function trimName(text: string): string {
  return text.replace(/^[ \t\r\n\f]+|[ \t\r\n\f]+$/g, "");
}

export function foldName(doc: CatalogDoc, identifierCase: string | undefined, raw: unknown): string {
  if (typeof raw !== "string") throw err(`a name must be text, not ${raw === null ? "null" : typeof raw}`);
  const text = trimName(raw);
  if (text.startsWith('"')) {
    const body = text.length >= 2 && text.endsWith('"') ? text.slice(1, -1) : undefined;
    if (body === undefined || body.replace(/""/g, "").includes('"')) {
      throw err(`the quoted name ${JSON.stringify(text)} is not complete: a quote inside must be doubled`);
    }
    return body.replace(/""/g, '"');
  }
  return FOLDS[foldRow(doc, identifierCase).fold](text);
}

/** The identifier_case of each connection, read once. */
const caseCache = new WeakMap<object, Promise<string>>();

// ---- the API -------------------------------------------------------------------------

/** The keys of one table: each list has one row for each key column. */
export interface TableKeys {
  primaryKey: CatalogRow[];
  uniqueKeys: CatalogRow[];
  foreignKeys: CatalogRow[];
  /** The foreign keys of other tables that refer to this table. */
  referencingKeys: CatalogRow[];
}

/**
 * The catalog of the database of one open connection.
 *
 *     const cat = new Catalog(conn);
 *     const tables = await cat.tables({ schemaPattern: "ADMIN" });
 *     const ddl = await cat.ddl("table", { schema: "ADMIN", relation: "ORDERS" });
 *
 * A name is read the way an SQL statement reads it. A plain name folds to
 * the identifier_case of the server (`schema: "admin"` finds ADMIN on an
 * UPPERCASE system); a name in double quotes keeps its case
 * (`schema: '"MixedCase"'`; "" is one quote). The same holds for a LIKE
 * pattern. A pattern is a LIKE pattern; a backslash before '_' or '%'
 * matches that character itself. Each row is an object with the lower-case
 * column names of catalog-queries.json. `run()` is the generic call: it does
 * not fold, and takes a name as NPS stores it.
 */
export class Catalog {
  private readonly doc: CatalogDoc;
  private versionP: Promise<number[]> | undefined;

  /**
   * `doc` replaces the shipped catalog-queries.json (tests, or a newer copy
   * of the file). `options` gives every catalog statement a timeout and an
   * AbortSignal (the bulk load passes its own, so that its metadata reads
   * stop with the load).
   */
  constructor(private readonly conn: CatalogHost, doc?: unknown, private readonly options: Pick<QueryOptions, "timeout" | "signal"> = {}) {
    this.doc = doc === undefined ? shippedDoc() : checkCatalogDoc(doc, "the given catalog document");
  }

  /** The NPS version of the server, for example [11, 2, 1, 10]. Read once for each Catalog. */
  version(): Promise<number[]> {
    this.versionP ??= (async () => {
      // The version query has no version range of its own to pick by: take its first active row.
      const row = [...this.doc.queries].filter((q) => q.key === "nps_version" && q.is_active).sort((a, b) => a.rule_order - b.rule_order)[0];
      if (row === undefined) throw err("the file has no active nps_version query");
      const rows = await this.fetch(row, {}, false);
      const text = rows[0]?.version;
      if (typeof text !== "string") throw err("the version query gave no version text");
      return parseNpsVersion(text);
    })();
    // A failed read must not stay cached: the next call reads again.
    this.versionP.catch(() => { this.versionP = undefined; });
    return this.versionP;
  }

  /** The identifier_case of the server ("UPPERCASE" on both lab appliances), read once for each connection. */
  identifierCase(): Promise<string> {
    let p = caseCache.get(this.conn);
    if (p === undefined) {
      p = (async () => {
        const spec = foldSection(this.doc);
        const row = pick(this.doc.queries.filter((q) => q.key === spec.query), await this.version(), `query '${spec.query}'`);
        const found = await this.fetch(row, {}, false);
        if (found.length !== 1) throw err(`the server gave ${found.length} identifier_case rows, not 1`);
        const value = found[0].identifier_case;
        foldRow(this.doc, value); // an unknown case is an error now
        return value as string;
      })();
      caseCache.set(this.conn, p);
      // A failed read must not stay cached: the next call reads again.
      p.catch(() => { if (caseCache.get(this.conn) === p) caseCache.delete(this.conn); });
    }
    return p;
  }

  /**
   * The parameters with each name and each LIKE pattern read by foldName
   * (the section identifier_folds). A number, an object type, the
   * arguments of a procedure and null stay as they are. The identifier_case
   * is read only when a plain name is there: a fully quoted call sends no
   * identifier_case query.
   */
  private async fold(params: CatalogParams): Promise<CatalogParams> {
    const spec = foldSection(this.doc);
    const names = new Set([...spec.name_params, ...spec.pattern_params]);
    const out: CatalogParams = { ...params };
    let identifierCase: string | undefined;
    for (const [k, v] of Object.entries(params)) {
      if (v === null || v === undefined || !names.has(snake(k))) continue;
      if (identifierCase === undefined && !(typeof v === "string" && v.startsWith('"'))) identifierCase = await this.identifierCase();
      out[k] = foldName(this.doc, identifierCase, v);
    }
    return out;
  }

  /**
   * One name, read by the rule of contract section 5.1: a plain name folds
   * to the identifier_case of the server, a name in double quotes keeps its
   * case. The bulk load uses this call, so that the load and the catalog
   * read a name in one way.
   */
  async resolveName(name: string): Promise<string> {
    const folded = await this.fold({ schema: name });
    return folded.schema as string;
  }

  /** A named function: a plain name folds first. */
  private async named(key: string, params: CatalogParams = {}, options: { allDatabases?: boolean } = {}): Promise<CatalogRow[]> {
    return this.run(key, await this.fold(params), options);
  }

  private async fetch(row: QueryRow, params: CatalogParams, allDatabases: boolean): Promise<CatalogRow[]> {
    const { sql, values } = buildQuery(row, params, allDatabases);
    const r = await this.conn.query(sql, values, { timeout: this.options.timeout, signal: this.options.signal, rowMode: "array" });
    const names = r.columns.map((c) => c.name.toLowerCase());
    return (r.rows as Value[][]).map((cells) => {
      const o: CatalogRow = {};
      names.forEach((n, i) => { o[n] = cells[i]; });
      return o;
    });
  }

  /**
   * Run the query `key` of catalog-queries.json. A query whose empty_means
   * is 'not_found' raises when it finds no row (no such object).
   * allDatabases reads the cross-database view (list queries only). This
   * generic call does not fold: a name is the name as NPS stores it.
   */
  async run(key: string, params: CatalogParams = {}, options: { allDatabases?: boolean } = {}): Promise<CatalogRow[]> {
    const version = await this.version();
    const row = pick(this.doc.queries.filter((q) => q.key === key), version, `query '${key}'`);
    const rows = await this.fetch(row, params, options.allDatabases ?? false);
    if (rows.length === 0 && row.empty_means === "not_found") throw notFound(`query '${key}' found no row: no such object`);
    return rows;
  }

  databases(params?: CatalogParams): Promise<CatalogRow[]> { return this.named("databases", params); }
  schemas(params?: CatalogParams, options?: { allDatabases?: boolean }): Promise<CatalogRow[]> { return this.named("schemas", params, options); }
  tables(params?: CatalogParams, options?: { allDatabases?: boolean }): Promise<CatalogRow[]> { return this.named("tables", params, options); }
  views(params?: CatalogParams, options?: { allDatabases?: boolean }): Promise<CatalogRow[]> { return this.named("views", params, options); }
  /** The columns of one table or view, in order. Raises when the relation does not exist. */
  columns(params: CatalogParams): Promise<CatalogRow[]> { return this.named("columns", params); }
  procedures(params?: CatalogParams): Promise<CatalogRow[]> { return this.named("procedures", params); }
  synonyms(params?: CatalogParams): Promise<CatalogRow[]> { return this.named("synonyms", params); }
  sequences(params?: CatalogParams, options?: { allDatabases?: boolean }): Promise<CatalogRow[]> { return this.named("sequences", params, options); }
  /** The storage of each table: allocatedBytes, usedBytes and skew are NULL for a table with no data on disk (NULL means "no storage", never 0). */
  tableSizes(params?: CatalogParams, options?: { allDatabases?: boolean }): Promise<CatalogRow[]> { return this.named("table_sizes", params, options); }
  /** The sessions. A user without the ADMIN privilege sees only some of them: a short list is a valid answer. */
  sessions(params?: CatalogParams): Promise<CatalogRow[]> { return this.named("sessions", params); }
  /** The queries that run now. An empty list is a valid answer. */
  runningQueries(params?: CatalogParams): Promise<CatalogRow[]> { return this.named("running_queries", params); }
  /** The recent queries, newest first. NPS keeps only the recent ones. */
  queryHistory(params?: CatalogParams): Promise<CatalogRow[]> { return this.named("query_history", params); }
  /** The users. Without the ADMIN privilege: only some of them. */
  users(params?: CatalogParams): Promise<CatalogRow[]> { return this.named("users", params); }
  groups(params?: CatalogParams): Promise<CatalogRow[]> { return this.named("groups", params); }
  /** The (groupname, username) pairs of the groups. */
  groupMembers(params?: CatalogParams): Promise<CatalogRow[]> { return this.named("group_members", params); }
  /** The user-defined functions, one row for each signature. minObjid 0 also lists the built-in ones. */
  functions(params?: CatalogParams, options?: { allDatabases?: boolean }): Promise<CatalogRow[]> { return this.named("functions", params, options); }
  /** The user-defined aggregates, one row for each signature. minObjid 0 also lists the built-in ones. */
  aggregates(params?: CatalogParams, options?: { allDatabases?: boolean }): Promise<CatalogRow[]> { return this.named("aggregates", params, options); }
  /** A search across the object types of a database (tables, views, sequences, synonyms, procedures and more). */
  objects(params?: CatalogParams, options?: { allDatabases?: boolean }): Promise<CatalogRow[]> { return this.named("objects", params, options); }
  /** The options of one external table: a list with one row. Raises when the external table does not exist. */
  externalTable(params: CatalogParams): Promise<CatalogRow[]> { return this.named("external_table", params); }
  /** The distribution columns of a table, in order. No row means DISTRIBUTE ON RANDOM. */
  distributionColumns(params: CatalogParams): Promise<CatalogRow[]> { return this.named("distribution_columns", params); }
  organizeColumns(params: CatalogParams): Promise<CatalogRow[]> { return this.named("organize_columns", params); }

  /** The primary key, the unique keys and the foreign keys of one table. */
  async keys(params: CatalogParams): Promise<TableKeys> {
    const folded = await this.fold(params);
    // The key queries give no row for a table with no key and for a table
    // that does not exist. The 'table' query tells the two cases apart:
    // with no such table the call throws CatalogNotFoundError, so "no keys"
    // never hides a wrong name.
    await this.run("table", folded);
    return {
      primaryKey: await this.run("primary_key", folded),
      uniqueKeys: await this.run("unique_keys", folded),
      foreignKeys: await this.run("foreign_keys", folded),
      referencingKeys: await this.run("referencing_keys", folded),
    };
  }

  /**
   * The DDL statements that make the object again. `kind` is an object of
   * the file: "table", "view", "procedure", "synonym" or "sequence". Each
   * statement ends with ';'. Raises when the object does not exist or when
   * a rule of the file refuses it (for example an external table).
   */
  async ddl(kind: string, params: CatalogParams): Promise<string[]> {
    const version = await this.version();
    const obj = pick(this.doc.ddl.objects.filter((o) => o.object === kind), version, `DDL object '${kind}'`);
    const defs = new Map(obj.params.map((p) => [p.name, p]));
    const own: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(params)) {
      const name = defs.has(k) ? k : snake(k);
      if (!defs.has(name)) throw err(`DDL object '${kind}' has no parameter ${k}`);
      if (v !== null && v !== undefined) own[name] = v;
    }
    for (const p of obj.params) {
      if (p.required && !has(own, p.name)) throw err(`DDL object '${kind}' needs the parameter '${p.name}'`);
    }
    const folded = await this.fold(own as CatalogParams) as Record<string, unknown>;
    return renderDdl(this.doc, kind, version, folded, async (key, p) => {
      const row = pick(this.doc.queries.filter((q) => q.key === key), version, `query '${key}'`);
      return this.fetch(row, p, false);
    });
  }

  /** The DDL of one external table (CREATE EXTERNAL TABLE ... USING). Raises for a fixed-length or compressed one. */
  ddlExternalTable(params: CatalogParams): Promise<string[]> { return this.ddl("external_table", params); }

  /**
   * The DDL of every object of one schema, in the order in which the
   * statements must run. The order is DATA: the active rows of ddl.export
   * in the file, by rule_order, for the server version. `objects` limits
   * the kinds, for example ["table", "view"]. A rule that refuses an
   * object, or an object that is gone, raises an error that names the
   * object: the call never returns a partial export. A schema that does
   * not exist is an error. The export covers six kinds only (sequence,
   * table, external_table, view, procedure, synonym): functions, aggregates,
   * libraries and materialized views are not exported.
   */
  async exportDdl(schema: string, options: { database?: string | null; objects?: readonly string[] } = {}): Promise<string[]> {
    if (typeof schema !== "string" || schema === "") throw err("the DDL export needs a schema name");
    // A plain name folds like SQL (admin exports ADMIN); '"admin"' keeps its case.
    const folded = await this.fold({ schema, database: options.database });
    const schemaName = folded.schema as string;
    const databaseName = (folded.database ?? null) as string | null;
    const version = await this.version();
    const rows = exportRows(this.doc, version, options.objects);
    const escape = this.doc.parameter_contract?.like_escape;
    if (typeof escape !== "string" || escape === "") throw err("the file has no parameter_contract.like_escape");
    const check = this.doc.ddl.export?.schema_check;
    if (typeof check !== "object" || check === null) throw err("the catalog file has no ddl.export schema_check");
    const args: Record<string, string | null | undefined> = { schema: schemaName, database: databaseName };
    const statements: string[] = [];
    const fetchRow = (key: string, p: CatalogParams): Promise<CatalogRow[]> => {
      const row = pick(this.doc.queries.filter((q) => q.key === key), version, `query '${key}'`);
      return this.fetch(row, p, false);
    };
    const listParams = (row: { list_query: string; list_args?: Record<string, string>; list_values?: Record<string, unknown> }): CatalogParams => {
      const listRow = pick(this.doc.queries.filter((q) => q.key === row.list_query), version, `query '${row.list_query}'`);
      const kinds = new Map(listRow.params.map((p) => [p.name, p.kind]));
      const params: CatalogParams = { ...(row.list_values ?? {}) } as CatalogParams;
      for (const [pname, arg] of Object.entries(row.list_args ?? {})) {
        const value = args[arg];
        if (value === null || value === undefined) continue;
        // The schema goes to a LIKE parameter: escape it, so that the
        // schema MY_S does not also list the objects of MYXS.
        params[pname] = kinds.get(pname) === "like" ? escapeLike(value, escape) : value;
      }
      return params;
    };
    // A schema that does not exist is an error. The list query matches with
    // LIKE, so the check needs a row with the exact name: an empty export
    // never stands for a schema that is not there.
    const found = await fetchRow(check.list_query, listParams({ list_query: check.list_query, list_args: check.list_args, list_values: check.list_values }));
    if (!found.some((r) => r[check.match_field] === schemaName)) {
      throw notFound(`DDL export: no schema ${JSON.stringify(schemaName)}${databaseName === null ? "" : ` in database ${JSON.stringify(databaseName)}`}: no such schema ` +
        "(NPS keeps names in upper case unless they were quoted)");
    }
    for (const row of rows) {
      let listed = await fetchRow(row.list_query, listParams(row));
      if (row.sort_field) listed = sortedBy(listed, row.sort_field, row.object);
      for (const item of listed) {
        const ddlParams: Record<string, unknown> = {};
        for (const [p, f] of Object.entries(row.ddl_params)) ddlParams[p] = item[f];
        try {
          statements.push(...await renderDdl(this.doc, row.object, version, ddlParams, fetchRow));
        } catch (e) {
          // A refused or vanished object stops the export and names the object:
          // a skip would give a schema with a hole. Other errors (connection) pass as they are.
          if (!(e instanceof CatalogError)) throw e;
          const text = `DDL export of ${row.object} ${describe(ddlParams)}: ${e.message.replace(/^catalog: /, "")}`;
          throw e instanceof CatalogNotFoundError ? notFound(text, e) : err(text, e);
        }
      }
    }
    return statements;
  }
}

/** A LIKE pattern that matches `name` and nothing else: the escape character before '_', '%' and itself. */
function escapeLike(name: string, escape: string): string {
  if (typeof name !== "string") throw err(`a name must be text, not ${typeof name}`);
  return [...name].map((ch) => (ch === "_" || ch === "%" || ch === escape ? escape + ch : ch)).join("");
}

function describe(params: Record<string, unknown>): string {
  return Object.keys(params).sort().filter((k) => params[k] !== null && params[k] !== undefined)
    .map((k) => `${k}=${JSON.stringify(String(params[k]))}`).join(", ");
}

/** The rows of ddl.export.order for the server version, in rule_order. A kind in `kinds` with no row is an error. */
function exportRows(doc: CatalogDoc, version: number[], kinds: readonly string[] | undefined): ExportRow[] {
  const order = doc.ddl.export?.order;
  if (!Array.isArray(order)) throw err("the catalog file has no ddl.export order");
  const rows = [...order].sort((a, b) => a.rule_order - b.rule_order).filter((r) => r.is_active && inRange(r, version));
  if (kinds === undefined || kinds === null) return rows;
  // An empty filter would give an empty export that reads as "no objects".
  if (Array.isArray(kinds) && kinds.length === 0) throw err("objects is an empty list: give at least one DDL kind, or leave it out");
  if (!Array.isArray(kinds) || !kinds.every((k) => typeof k === "string")) {
    throw err("objects must be a list of DDL kinds, for example ['table', 'view']");
  }
  const want = kinds.map((k) => k.toLowerCase());
  const have = new Set(rows.map((r) => r.object));
  const missing = [...new Set(want.filter((k) => !have.has(k)))].sort();
  if (missing.length) throw err(`the DDL export has no active row for ${missing.join(", ")} on NPS ${version.join(".")}`);
  return rows.filter((r) => want.includes(r.object));
}

/** Sort rows by one column, ascending and stable. A whole number in text (OBJID) sorts as a number. */
function sortedBy(rows: CatalogRow[], field: string, what: string): CatalogRow[] {
  const keyOf = (r: CatalogRow): bigint | string => {
    const v = r[field];
    if (v === null || v === undefined) throw err(`DDL export of ${what}: the list has no value in the sort column '${field}'`);
    if (typeof v === "bigint") return v;
    if (typeof v === "number" && Number.isInteger(v)) return BigInt(v);
    const t = String(v);
    return /^-?\d+$/.test(t) ? BigInt(t) : t;
  };
  const keyed = rows.map((r) => ({ r, k: keyOf(r) }));
  keyed.sort((a, b) => {
    if (typeof a.k !== typeof b.k) throw err(`DDL export of ${what}: the sort column '${field}' mixes numbers and text`);
    return a.k < b.k ? -1 : a.k > b.k ? 1 : 0;
  });
  return keyed.map((x) => x.r);
}

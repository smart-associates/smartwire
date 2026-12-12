// Session settings. The contract is docs/session-settings.md of the
// repository. The catalog session-settings.json (an exact copy of the shared
// file, shipped in the package) is the only list of settings. A site file
// named by SMARTWIRE_SESSION_CATALOG replaces or adds rows. This module
// resolves the settings of one connection from the four sources, checks
// every value against its catalog row and builds the SQL. It does no
// network I/O: the connection runs the statements.

import * as fs from "node:fs";
import * as path from "node:path";
import { SmartWireError } from "./errors";

export const ENV_CATALOG = "SMARTWIRE_SESSION_CATALOG";
export const ENV_MACHINE_FILE = "SMARTWIRE_SESSION_MACHINE_FILE";
export const ENV_USER_FILE = "SMARTWIRE_SESSION_USER_FILE";
const ENV_PREFIX = "SMARTWIRE_SESSION_";
const RESERVED_ENV = new Set([ENV_CATALOG, ENV_MACHINE_FILE, ENV_USER_FILE]);

/** The client settings that this driver implements (rule 9.1.2). */
const CLIENT_SETTINGS = new Set(["query_timeout"]);

export interface CatalogRow {
  rule_order: number;
  name: string;
  aliases?: string[];
  apply: "set" | "client";
  sql_template?: string | null;
  type?: string;
  allowed?: string[] | null;
  min?: number | null;
  max?: number | null;
  max_length?: number | null;
  is_active: boolean;
  reason_excluded?: string | null;
}

export interface ResolvedSetting {
  row: CatalogRow;
  checked: boolean | number | bigint | string;
  literal: string;
  source: string;
}

/** The trust rules of the files. Tests replace the owner uid. */
export const trust = { machineOwnerUid: 0 };

/** The one name function: trim, lower case, and '-', '.' and blanks become '_'. */
export function normalise(name: string): string {
  return String(name).trim().toLowerCase().replace(/[-. ]/g, "_");
}

function err(message: string): SmartWireError {
  return new SmartWireError(message);
}

// ---- catalog -------------------------------------------------------------------

const TEMPLATE_START = /^(SET |ALTER SESSION SET )/i;
const TEMPLATE_BANNED = [";", "'", '"', "--", "/*"];
const ENUM_WORD = /^[A-Za-z0-9_]+$/;

function checkRows(rows: unknown, label: string): CatalogRow[] {
  if (!Array.isArray(rows)) throw err(`the session catalog ${label} has no 'settings' list`);
  rows.forEach((row: Partial<CatalogRow>, i) => {
    if (typeof row !== "object" || row === null || typeof row.name !== "string"
      || (row.apply !== "set" && row.apply !== "client")
      || !Number.isInteger(row.rule_order) || typeof row.is_active !== "boolean"
      || !Array.isArray(row.aliases ?? [])) {
      throw err(`the session catalog ${label}: row ${i} needs name, rule_order, apply ('set' or 'client') and is_active`);
    }
    const bad = (why: string): SmartWireError => err(`the session catalog ${label}: row '${row.name}': ${why}`);
    if (row.apply === "client" && !CLIENT_SETTINGS.has(normalise(row.name))) {
      throw err(`session setting '${row.name}': apply=client is not implemented by this driver (the session catalog ${label})`);
    }
    const tpl = row.sql_template;
    if (row.apply === "set" && (tpl !== null && tpl !== undefined || row.is_active)) {
      if (typeof tpl !== "string" || tpl.split("{value}").length !== 2) throw bad("sql_template must contain {value} exactly once");
      if (!TEMPLATE_START.test(tpl)) throw bad("sql_template must start with SET or ALTER SESSION SET");
      for (const b of TEMPLATE_BANNED) if (tpl.includes(b)) throw bad(`sql_template must not contain ${JSON.stringify(b)}`);
    }
    if (row.type === "enum") {
      for (const a of row.allowed ?? []) {
        if (typeof a !== "string" || !ENUM_WORD.test(a)) throw bad(`allowed value ${JSON.stringify(a)} is not a plain word ([A-Za-z0-9_]+)`);
      }
    }
  });
  return rows as CatalogRow[];
}

function parseCatalog(text: string, label: string): CatalogRow[] {
  let data: unknown;
  try {
    data = JSON.parse(text);
  } catch (e) {
    throw err(`cannot read the session catalog ${label}: ${(e as Error).message}`);
  }
  const settings = typeof data === "object" && data !== null ? (data as { settings?: unknown }).settings : undefined;
  return checkRows(settings, label);
}

/** The path of the shipped catalog copy: next to package.json. */
export function shippedCatalogPath(): string {
  let dir = __dirname;
  for (let i = 0; i < 4; i++) {
    const candidate = path.join(dir, "session-settings.json");
    if (fs.existsSync(candidate) && fs.existsSync(path.join(dir, "package.json"))) return candidate;
    dir = path.dirname(dir);
  }
  throw err("cannot find the session catalog session-settings.json of the smartwire package");
}

let shipped: CatalogRow[] | undefined;
const siteCache = new Map<string, { key: string; rows: CatalogRow[] }>();

function shippedRows(): CatalogRow[] {
  if (shipped === undefined) {
    const p = shippedCatalogPath();
    let text: string;
    try {
      text = fs.readFileSync(p, "utf8");
    } catch (e) {
      throw err(`cannot read the session catalog file ${p}: ${(e as Error).message}`);
    }
    shipped = parseCatalog(text, "file " + p);
  }
  return shipped;
}

function siteRows(p: string): CatalogRow[] {
  const label = `named by ${ENV_CATALOG} ${p}`;
  // Rule 9.9.1: the trust check runs on every connect; only the parse is cached.
  const opened = openChecked(p, "site catalog", "machine");
  if (opened === undefined) throw err(`cannot read the session catalog ${label}: the file does not exist`);
  const key = `${opened.stat.size}:${opened.stat.mtimeMs}:${opened.stat.ctimeMs}:${opened.stat.ino}:${opened.stat.uid}:${opened.stat.mode}`;
  const cached = siteCache.get(p);
  if (cached !== undefined && cached.key === key) return cached.rows;
  const rows = parseCatalog(opened.text, label);
  siteCache.set(p, { key, rows });
  return rows;
}

/** Every normalised name and alias, to its row. */
export function loadCatalog(env: NodeJS.ProcessEnv = process.env): Map<string, CatalogRow> {
  const byName = new Map<string, CatalogRow>();
  for (const row of shippedRows()) byName.set(normalise(row.name), row);
  const site = env[ENV_CATALOG];
  if (site) for (const row of siteRows(site)) byName.set(normalise(row.name), row); // replace by the same name only
  const index = new Map<string, CatalogRow>();
  for (const row of byName.values()) {
    for (const key of [row.name, ...(row.aliases ?? [])].map(normalise)) {
      const other = index.get(key);
      if (other !== undefined && other !== row) {
        throw err(`the session catalog: the name '${key}' is used by both '${other.name}' and '${row.name}'`);
      }
      index.set(key, row);
    }
  }
  return index;
}

function lookup(index: Map<string, CatalogRow>, name: string, source: string): CatalogRow {
  const row = index.get(normalise(name));
  if (row === undefined) throw err(`unknown session setting '${name}' (from ${source})`);
  if (!row.is_active) throw err(`session setting '${name}' is not enabled: ${row.reason_excluded ?? "no reason given"} (from ${source})`);
  return row;
}

// ---- values ---------------------------------------------------------------------

const INT_RE = /^[+-]?[0-9]+$/;
const NUMBER_RE = /^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$/;
const OFFSET_RE = /(^[+\-0-9])|((^|\/)(gmt|utc|ut|uct)[+-]?[0-9])|[+]/i;
const INT64_MIN = -(2n ** 63n);
const INT64_MAX = 2n ** 63n - 1n;
const BOOL_TRUE = ["true", "on", "1", "yes"];
const BOOL_FALSE = ["false", "off", "0", "no"];

function show(v: unknown): string {
  return typeof v === "string" ? JSON.stringify(v) : String(v);
}

/** Rule 9.9.5: integer digits when integral and below 1e15, else the scientific form. */
export function numberLiteral(n: number): string {
  if (Number.isInteger(n) && Math.abs(n) < 1e15) return String(n);
  // toExponential() with no argument gives the shortest round-trip digits.
  const [mant, exp] = n.toExponential().split("e");
  return `${mant}e${Number(exp)}`;
}

/** The canonical IANA spelling of a zone name, or undefined. */
function canonicalZone(text: string): string | undefined {
  try {
    const tz = new Intl.DateTimeFormat("en-US", { timeZone: text }).resolvedOptions().timeZone;
    return tz;
  } catch {
    return undefined;
  }
}

/** Check a value against its row; return the checked value and the SQL literal. */
export function toLiteral(row: CatalogRow, value: unknown, source: string): [ResolvedSetting["checked"], string] {
  const kind = row.type;
  const bad = (why: string): SmartWireError => err(`session setting '${row.name}': ${why} (from ${source})`);
  if (typeof value === "boolean" && kind !== "bool") throw bad(`a ${kind} value is needed, not ${value}`);
  if (kind === "string" && typeof value !== "string") throw bad(`a string is needed, not ${show(value)}`);
  if (typeof value !== "string" && typeof value !== "number" && typeof value !== "bigint" && typeof value !== "boolean") {
    throw bad(`a ${kind} value is needed, not ${show(value)}`);
  }
  const text = kind === "string" ? String(value) : String(value).trim();

  if (kind === "bool") {
    let flag: boolean;
    if (typeof value === "boolean") flag = value;
    else if (BOOL_TRUE.includes(text.toLowerCase())) flag = true;
    else if (BOOL_FALSE.includes(text.toLowerCase())) flag = false;
    else throw bad(`${show(value)} is not true/false/on/off/1/0/yes/no`);
    return [flag, flag ? "TRUE" : "FALSE"];
  }
  if ((kind === "int" || kind === "number") && text.length > 64) throw bad(`${text.length} characters is too long for a number`);
  if (kind === "int") {
    if (!INT_RE.test(text)) throw bad(`${show(value)} is not a decimal integer`);
    const n = BigInt(text);
    if (n < INT64_MIN || n > INT64_MAX) throw bad(`${show(value)} does not fit in a 64-bit integer`);
    checkRange(row, n, bad);
    return [n, n.toString()];
  }
  if (kind === "number") {
    if (!NUMBER_RE.test(text)) throw bad(`${show(value)} is not a decimal number`);
    const n = Number(text);
    if (!Number.isFinite(n)) throw bad(`${show(value)} is not a finite number`);
    checkRange(row, n, bad);
    return [n, numberLiteral(n)];
  }
  if (kind === "enum") {
    for (const a of row.allowed ?? []) {
      if (text.toLowerCase() === a.toLowerCase()) return [a.toUpperCase(), a.toUpperCase()];
    }
    throw bad(`${show(value)} is not one of ${(row.allowed ?? []).join(", ")}`);
  }
  if (kind === "string") {
    for (const ch of text) {
      if (ch < " " || ch > "~") throw bad(`only printable ASCII (0x20..0x7E) is accepted, not ${JSON.stringify(ch)}`);
    }
    if (row.max_length !== null && row.max_length !== undefined && text.length > row.max_length) {
      throw bad(`${text.length} characters is more than the maximum ${row.max_length}`);
    }
    return [text, "'" + text.replace(/'/g, "''") + "'"];
  }
  if (kind === "timezone") {
    if (OFFSET_RE.test(text)) throw bad(`${show(value)} is an offset; give an IANA zone name such as Europe/Warsaw`);
    let canonical: string | undefined;
    if (text.toLowerCase() === "utc") canonical = "UTC";
    else if (text.toLowerCase() === "etc/utc") canonical = "Etc/UTC";
    else if (/^[A-Za-z0-9_+\-/]+$/.test(text)) {
      canonical = canonicalZone(text);
      // Intl matches case-insensitively and may give the link target. Keep
      // the spelling of the zone list when the name itself is a zone.
      const listed = zoneList().get(text.toLowerCase());
      if (listed !== undefined) canonical = listed;
    }
    if (canonical === undefined) throw bad(`${show(value)} is not a time zone name that this client knows`);
    return [canonical, "'" + canonical + "'"];
  }
  throw bad(`the catalog type ${show(kind)} is not supported by this driver`);
}

let zones: Map<string, string> | undefined;
function zoneList(): Map<string, string> {
  if (zones === undefined) {
    zones = new Map();
    const intl = Intl as unknown as { supportedValuesOf?: (k: string) => string[] };
    for (const z of intl.supportedValuesOf?.("timeZone") ?? []) zones.set(z.toLowerCase(), z);
  }
  return zones;
}

function checkRange(row: CatalogRow, n: number | bigint, bad: (why: string) => SmartWireError): void {
  const lo = row.min;
  const hi = row.max;
  // A bigint compares exactly with an integral bound; a fractional bound
  // compares as a double.
  const cmp = (a: number | bigint, b: number): number => {
    if (typeof a === "bigint" && Number.isInteger(b)) return a < BigInt(b) ? -1 : a > BigInt(b) ? 1 : 0;
    const x = Number(a);
    return x < b ? -1 : x > b ? 1 : 0;
  };
  const lt = (a: number | bigint, b: number): boolean => cmp(a, b) < 0;
  const gt = (a: number | bigint, b: number): boolean => cmp(a, b) > 0;
  if (lo !== null && lo !== undefined && lt(n, lo)) throw bad(`${n} is less than the minimum ${lo}`);
  if (hi !== null && hi !== undefined && gt(n, hi)) throw bad(`${n} is more than the maximum ${hi}`);
}

// ---- files ---------------------------------------------------------------------

/** (machine file, user file); undefined for a file that is off or has no base folder. */
export function defaultPaths(env: NodeJS.ProcessEnv = process.env, log?: (m: string) => void): [string | undefined, string | undefined] {
  const win = process.platform === "win32";
  const pm = win ? path.win32 : path.posix;
  const missing = (v: string, which: string): undefined => {
    log?.(`session settings: ${v} is not set, so there is no ${which} file`);
    return undefined;
  };
  let machine: string | undefined;
  let user: string | undefined;
  if (win) {
    machine = env.ProgramData ? pm.join(env.ProgramData, "SmartWire", "session.conf") : missing("ProgramData", "machine");
    user = env.APPDATA ? pm.join(env.APPDATA, "SmartWire", "session.conf") : missing("APPDATA", "user");
  } else {
    machine = "/etc/smartwire/session.conf";
    user = env.HOME ? pm.join(env.HOME, ".smartwire", "session.conf") : missing("HOME", "user");
  }
  if (ENV_MACHINE_FILE in env) machine = env[ENV_MACHINE_FILE] || undefined;
  if (ENV_USER_FILE in env) user = env[ENV_USER_FILE] || undefined;
  for (const p of [machine, user]) {
    if (p !== undefined && !pm.isAbsolute(p)) throw err(`the session file path ${JSON.stringify(p)} is not absolute`);
  }
  return [machine, user];
}

/**
 * Refuse a link (the file or its folder), open the file, check it through
 * the open descriptor, and read it from that descriptor: the check and the
 * read use one file. undefined when the file does not exist.
 */
export function openChecked(p: string, kind: string, trustKind: "machine" | "user" = kind === "user" ? "user" : "machine"):
  { text: string; stat: fs.Stats } | undefined {
  let lst: fs.Stats;
  try {
    lst = fs.lstatSync(p);
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === "ENOENT") return undefined;
    throw err(`cannot read the ${kind} session file ${p}: ${(e as Error).message}`);
  }
  if (lst.isSymbolicLink()) throw err(`the ${kind} session file ${p} is refused: it is a symbolic link, junction or reparse point`);
  const folder = path.dirname(path.resolve(p));
  let folderStat: fs.Stats;
  try {
    folderStat = fs.lstatSync(folder);
  } catch (e) {
    throw err(`cannot read the folder of the ${kind} session file ${p}: ${(e as Error).message}`);
  }
  if (folderStat.isSymbolicLink()) {
    throw err(`the ${kind} session file ${p} is refused: its folder ${folder} is a symbolic link, junction or reparse point`);
  }
  if (process.platform === "win32") {
    // Fail closed: the Windows owner and ACL checks of the contract need
    // the Win32 security API, which pure JavaScript cannot call. A file
    // that nobody checked must never set a session value.
    throw err(`the ${kind} session file ${p} is refused: this driver cannot check the owner and the access rights ` +
      "of a file on Windows; give the settings in the environment or in connect({ session })");
  }
  let fd: number;
  try {
    fd = fs.openSync(p, fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW ?? 0));
  } catch (e) {
    throw err(`cannot read the ${kind} session file ${p}: ${(e as Error).message}`);
  }
  try {
    const st = fs.fstatSync(fd);
    if (!st.isFile()) throw err(`the ${kind} session file ${p} is refused: it is not a regular file`);
    if (st.mode & 0o022) throw err(`the ${kind} session file ${p} is refused: it is group-writable or world-writable`);
    const euid = typeof process.geteuid === "function" ? process.geteuid() : -1;
    const want = trustKind === "machine" ? [trust.machineOwnerUid] : [euid, trust.machineOwnerUid];
    if (!want.includes(st.uid)) {
      throw err(`the ${kind} session file ${p} is refused: it is owned by uid ${st.uid}, not ${trustKind === "machine" ? "root" : "the current user"}`);
    }
    let text: string;
    try {
      text = fs.readFileSync(fd, "utf8");
    } catch (e) {
      throw err(`cannot read the ${kind} session file ${p}: ${(e as Error).message}`);
    }
    return { text, stat: st };
  } finally {
    fs.closeSync(fd);
  }
}

interface IniSection { name: string; line: number; values: Map<string, string> }

/** INI: '#' and ';' start a comment line; only '=' separates key and value. */
export function parseIni(text: string, kind: string, p: string): IniSection[] {
  const sections: IniSection[] = [];
  let cur: IniSection | undefined;
  const lines = text.split(/\r?\n/);
  const fail = (n: number, why: string): SmartWireError => err(`cannot parse the ${kind} session file ${p}: line ${n}: ${why}`);
  lines.forEach((raw, idx) => {
    const n = idx + 1;
    const line = raw.trim();
    if (line === "" || line.startsWith("#") || line.startsWith(";")) return;
    if (/^\s/.test(raw)) throw fail(n, "not 'key = value'");
    const sec = /^\[([^\]]+)\]$/.exec(line);
    if (sec) {
      if (sections.some((s) => s.name === sec[1])) throw fail(n, `section [${sec[1]}] is given twice`);
      cur = { name: sec[1], line: n, values: new Map() };
      sections.push(cur);
      return;
    }
    const eq = line.indexOf("=");
    if (eq <= 0) throw fail(n, "not 'key = value'");
    if (cur === undefined) throw fail(n, "no [section] header before it");
    const key = line.slice(0, eq).trim().toLowerCase();
    if (cur.values.has(key)) throw fail(n, `key '${key}' is given twice in section [${cur.name}]`);
    cur.values.set(key, line.slice(eq + 1).trim());
  });
  return sections;
}

function sectionMatches(section: string, host: string, port: number, database: string): boolean {
  const m = /^(.+):([0-9]+)\/(.+)$/.exec(section.trim());
  return m !== null && m[1].toLowerCase() === host.toLowerCase() && Number(m[2]) === port
    && m[3].toLowerCase() === database.toLowerCase();
}

/** [default] first, then the one section of this target. */
function readFile(p: string, kind: "machine" | "user", host: string, port: number, database: string): [string, Map<string, string>][] {
  const opened = openChecked(p, kind, kind);
  if (opened === undefined) return [];
  const sections = parseIni(opened.text, kind, p);
  const out: [string, Map<string, string>][] = [];
  for (const s of sections) if (s.name.trim().toLowerCase() === "default") out.push([s.name, s.values]);
  const targets = sections.filter((s) => sectionMatches(s.name, host, port, database));
  if (targets.length > 1) {
    throw err(`the ${kind} session file ${p}: sections [${targets[0].name}] (line ${targets[0].line}) and ` +
      `[${targets[1].name}] (line ${targets[1].line}) both match this connection`);
  }
  for (const s of targets) out.push([s.name, s.values]);
  return out;
}

/** The settings of one connection, after precedence, in rule_order. */
export function resolveSettings(host: string, port: number, database: string, session?: Record<string, unknown>,
  env: NodeJS.ProcessEnv = process.env, log?: (m: string) => void): ResolvedSetting[] {
  const index = loadCatalog(env);
  const [machine, user] = defaultPaths(env, log);
  const sources: [string, Iterable<[string, unknown]>][] = [];
  for (const [p, kind] of [[machine, "machine"], [user, "user"]] as const) {
    if (p !== undefined) {
      for (const [section, values] of readFile(p, kind, host, port, database)) {
        sources.push([`${kind} file ${p} [${section}]`, values.entries()]);
      }
    }
  }
  const envValues: [string, unknown][] = [];
  for (const [k, v] of Object.entries(env)) {
    if (k.startsWith(ENV_PREFIX) && !RESERVED_ENV.has(k) && v !== undefined) envValues.push([k.slice(ENV_PREFIX.length), v]);
  }
  sources.push([`environment ${ENV_PREFIX}*`, envValues]);
  if (session !== undefined) {
    if (typeof session !== "object" || session === null || Array.isArray(session)) {
      throw err("connect({ session }) must be an object of setting names and values");
    }
    sources.push(["connect({ session })", Object.entries(session)]);
  }
  const chosen = new Map<string, [CatalogRow, unknown, string]>();
  for (const [source, values] of sources) {
    const seen = new Map<string, string>();
    for (const [name, value] of values) {
      const row = lookup(index, name, source);
      const key = normalise(row.name);
      const before = seen.get(key);
      if (before !== undefined) throw err(`session setting '${row.name}' is given twice in ${source} (as '${before}' and '${name}')`);
      seen.set(key, name);
      chosen.set(key, [row, value, source]);
    }
  }
  const out: ResolvedSetting[] = [];
  for (const [row, value, source] of chosen.values()) {
    const [checked, lit] = toLiteral(row, value, source);
    out.push({ row, checked, literal: lit, source });
  }
  out.sort((a, b) => a.row.rule_order - b.row.rule_order);
  return out;
}

/** The SQL of each active 'set' row. */
export function settingStatements(resolved: ResolvedSetting[]): { setting: ResolvedSetting; sql: string }[] {
  // Split and join, never String.replace with a string: replace reads "$'",
  // "$`" and "$&" in the literal as patterns, and a value such as "x$'; DROP
  // TABLE t; --" then ends the quoted literal early (SQL injection). Split and
  // join also fills every {value}, as the other drivers do.
  return resolved.filter((r) => r.row.apply === "set")
    .map((r) => ({ setting: r, sql: (r.row.sql_template as string).split("{value}").join(r.literal) }));
}

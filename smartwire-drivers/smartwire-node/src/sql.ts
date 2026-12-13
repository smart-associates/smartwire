// SQL text helpers: the literal function (the injection boundary), the '?'
// placeholder scan and the statement checks. NPS has no bind step on the
// simple-query channel, so parameters become literals on the client.

import { SmartWireError } from "./errors";

/**
 * The SQL literal of one parameter value. THIS FUNCTION IS THE INJECTION
 * BOUNDARY: every value that reaches SQL text goes through it.
 *
 * - A string is single-quoted with every quote doubled. On NPS a backslash
 *   is a literal character (verified on 7.2 and 11.2), so quote doubling is
 *   the complete defence. A NUL is refused: the query message ends at the
 *   first NUL, so a NUL in a value would cut the rest of the SQL away.
 * - A number gets a leading blank, so '100-?' with -1 gives '100- -1' and
 *   never the comment '--'. A non-integer number goes through a cast from
 *   its shortest round-trip text: NPS reads a bare number as NUMERIC first,
 *   and a large exponent fails there. NaN and Infinity are refused.
 * - A bigint is its exact digits. A Buffer is a hex literal.
 * - A plain object or array is JSON text (NaN and Infinity refused).
 * - null is NULL. undefined, a Date and any other type are refused: a Date
 *   is an instant, and NPS TIMESTAMP has no time zone, so the driver must
 *   not pick a zone in silence. Pass the timestamp text instead.
 */
export function literal(v: unknown): string {
  if (v === null) return "NULL";
  if (v === undefined) {
    throw new SmartWireError("parameter is undefined; use null for SQL NULL");
  }
  if (typeof v === "boolean") return v ? "true" : "false";
  if (typeof v === "bigint") return " " + v.toString();
  if (typeof v === "number") {
    if (!Number.isFinite(v)) throw new SmartWireError(`parameter ${String(v)} is not a finite number`);
    if (Number.isSafeInteger(v)) return " " + String(v);
    // String() of a double is its shortest round-trip text, which the
    // float8 input reads back bit for bit. The text has no quote.
    return " CAST('" + String(v) + "' AS DOUBLE PRECISION)";
  }
  let s: string;
  if (typeof v === "string") {
    s = v;
  } else if (Buffer.isBuffer(v) || v instanceof Uint8Array) {
    return "x'" + Buffer.from(v.buffer, v.byteOffset, v.byteLength).toString("hex") + "'";
  } else if (v instanceof Date) {
    throw new SmartWireError(
      "parameter is a Date; NPS TIMESTAMP has no time zone, so the driver does not choose one. " +
      "Pass the timestamp as text, for example '2026-12-11 10:30:00'");
  } else if (Array.isArray(v) || Object.getPrototypeOf(v) === Object.prototype || Object.getPrototypeOf(v) === null) {
    try {
      s = JSON.stringify(v, (_k, x: unknown) => {
        if (typeof x === "number" && !Number.isFinite(x)) throw new Error(`${String(x)} has no JSON form`);
        return x;
      });
    } catch (e) {
      throw new SmartWireError(`parameter has no JSON form: ${(e as Error).message}`);
    }
  } else {
    throw new SmartWireError(`unsupported parameter type ${typeof v === "object" ? (v as object).constructor?.name ?? "object" : typeof v}`);
  }
  if (s.includes("\0")) {
    throw new SmartWireError("parameter value contains a NUL character, which would cut the query on the wire");
  }
  return "'" + s.replace(/'/g, "''") + "'";
}

/**
 * The indexes of each character of `chars` outside '...' literals, "..."
 * identifiers (both with doubled-quote escapes), -- comments and block
 * comments. Block comments nest, as they do on NPS (proven on NPS 7.2 and
 * 11.2): the comment ends at the "*\/" that matches its first "/*". An
 * unterminated literal, identifier or block comment throws.
 */
export function codePositions(sql: string, chars: string): number[] {
  return scanCode(sql, (c) => chars.includes(c));
}

/**
 * The index after the '--' comment that starts at `start`: the character
 * after the first CR or LF, or the end of the text. NPS ends a '--' comment
 * at a bare CR too (live on NPS 7.2 and 11.2: 'SELECT 1 AS a --x' CR
 * ', 2 AS b' gives two columns). A scanner that waits for LF alone reads
 * code as comment: a '?' after the CR would not be bound, and a quote after
 * the CR would not open a literal, so a bound value could land inside a
 * literal that the server reads as code.
 */
export function lineCommentEnd(sql: string, start: number): number {
  const n = sql.length;
  for (let i = start; i < n; i++) {
    const c = sql[i];
    if (c === "\n" || c === "\r") return i + 1;
  }
  return n;
}

/**
 * The index after the block comment that starts at `start` (where "/*" is),
 * or -1 when it has no end. NPS block comments NEST: every "/*" inside opens
 * one more level, and the comment ends when the depth is 0 again. A scanner
 * that stops at the first "*\/" would read the text after it as code.
 */
export function blockCommentEnd(sql: string, start: number): number {
  let depth = 0;
  let i = start;
  const n = sql.length;
  while (i < n) {
    if (sql[i] === "/" && sql[i + 1] === "*") { depth++; i += 2; }
    else if (sql[i] === "*" && sql[i + 1] === "/") {
      depth--;
      i += 2;
      if (depth === 0) return i;
    } else i++;
  }
  return -1;
}

function scanCode(sql: string, want: (c: string) => boolean): number[] {
  const pos: number[] = [];
  const n = sql.length;
  let i = 0;
  while (i < n) {
    const c = sql[i];
    if (c === "'" || c === '"') {
      let j = i + 1;
      for (;;) {
        const k = sql.indexOf(c, j);
        if (k < 0) {
          throw new SmartWireError(`unterminated ${c === "'" ? "string literal" : "quoted identifier"} at offset ${i}`);
        }
        if (k + 1 < n && sql[k + 1] === c) { j = k + 2; continue; }
        i = k + 1;
        break;
      }
    } else if (sql.startsWith("--", i)) {
      i = lineCommentEnd(sql, i);
    } else if (sql.startsWith("/*", i)) {
      const end = blockCommentEnd(sql, i);
      if (end < 0) throw new SmartWireError(`unterminated /* comment at offset ${i}`);
      i = end;
    } else {
      if (want(c)) pos.push(i);
      i++;
    }
  }
  return pos;
}

/** Replace each '?' placeholder with the literal of its parameter. */
export function renderParams(sql: string, params: readonly unknown[]): string {
  const out: string[] = [];
  let prev = 0;
  let p = 0;
  for (const i of codePositions(sql, "?")) {
    if (p >= params.length) throw new SmartWireError(`parameter ${p + 1} not supplied`);
    out.push(sql.slice(prev, i));
    try {
      out.push(literal(params[p]));
    } catch (e) {
      if (e instanceof SmartWireError) throw new SmartWireError(`parameter ${p + 1}: ${e.message}`);
      throw e;
    }
    p++;
    prev = i + 1;
  }
  out.push(sql.slice(prev));
  if (p !== params.length) throw new SmartWireError(`${params.length} parameters supplied but ${p} placeholders`);
  return out.join("");
}

/** The first SQL word, upper case, after blanks and comments. */
export function firstKeyword(sql: string): string {
  const n = sql.length;
  let i = 0;
  while (i < n) {
    if (/\s/.test(sql[i])) i++;
    else if (sql.startsWith("--", i)) i = lineCommentEnd(sql, i);
    else if (sql.startsWith("/*", i)) {
      const e = blockCommentEnd(sql, i);
      if (e < 0) return "";
      i = e;
    } else break;
  }
  let j = i;
  while (j < n && /[\p{L}\p{N}_]/u.test(sql[j])) j++;
  return sql.slice(i, j).toUpperCase();
}

function statementStarts(sql: string): number[] {
  return [0, ...codePositions(sql, ";").map((k) => k + 1)];
}

/** The number of statements; 0 when the text cannot be split. */
export function statementCount(sql: string): number {
  try {
    return statementStarts(sql).filter((k) => firstKeyword(sql.slice(k)) !== "").length;
  } catch {
    return 0;
  }
}

/**
 * True when a statement of the SQL text is COMMIT, COMMIT WORK, END,
 * ROLLBACK or ABORT. When the text cannot be split, only its first keyword
 * counts.
 */
export function endsTransaction(sql: string): boolean {
  let starts: number[];
  try {
    starts = statementStarts(sql);
  } catch {
    starts = [0];
  }
  return starts.some((k) => ["COMMIT", "END", "ROLLBACK", "ABORT"].includes(firstKeyword(sql.slice(k))));
}

/**
 * (COMMIT statements, ROLLBACK statements) of the SQL text. COMMIT, COMMIT
 * WORK and END count as COMMIT; ROLLBACK and ABORT as ROLLBACK. When the
 * text cannot be split, only the first keyword counts as COMMIT, and every
 * ROLLBACK or ABORT word counts: the count may miss a case, never invent a
 * rolled-back error.
 */
export function txEndStatements(sql: string): [number, number] {
  if (!/\b(commit|end)\b/i.test(sql)) return [0, 0];
  let starts: number[];
  try {
    starts = statementStarts(sql);
  } catch {
    const commits = ["COMMIT", "END"].includes(firstKeyword(sql)) ? 1 : 0;
    return [commits, (sql.match(/\b(rollback|abort)\b/gi) ?? []).length];
  }
  const kws = starts.map((k) => firstKeyword(sql.slice(k)));
  return [kws.filter((k) => k === "COMMIT" || k === "END").length,
    kws.filter((k) => k === "ROLLBACK" || k === "ABORT").length];
}

// The first keywords of statements that cannot change the session. CREATE
// and ALTER have extra checks in changesSession.
const SESSION_SAFE = new Set([
  "SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT",
  "SHOW", "EXPLAIN", "DROP", "GRANT", "REVOKE", "COMMENT", "GROOM", "GENERATE",
]);

/** The SQL words of a statement outside literals, quoted identifiers and comments, upper case. */
function codeWords(part: string): string[] {
  const words: string[] = [];
  let cur = "";
  let last = -2;
  for (const i of scanCode(part, (c) => /[\p{L}\p{N}_]/u.test(c))) {
    if (i !== last + 1 && cur) {
      words.push(cur);
      cur = "";
    }
    cur += part[i];
    last = i;
  }
  if (cur) words.push(cur);
  return words.map((w) => w.toUpperCase());
}

/**
 * True when a statement of the text can change the session, so that a pool
 * must not give the session to another user. This is an allowlist and it
 * fails closed: a statement is clean only when its first keyword is in
 * SESSION_SAFE, or it is a CREATE that is not CREATE TEMP, TEMPORARY,
 * GLOBAL or LOCAL, or an ALTER that is not ALTER SESSION. Every other
 * statement (SET, RESET, CALL, EXEC, EXECUTE, an unknown keyword, text
 * that cannot be split) is a change. SELECT ... INTO TEMP makes a temporary
 * table (measured on NPS 7.2 and 11.2), so it is a change too. A false
 * change costs one new session; a false "clean" gives the next user a
 * changed session and wrong data with no error. Limit: a procedure called
 * inside a SELECT is not seen; call markSessionDirty() after such a call.
 */
export function changesSession(sql: string): boolean {
  let starts: number[];
  try {
    starts = statementStarts(sql);
  } catch {
    return true;
  }
  for (let k = 0; k < starts.length; k++) {
    const part = sql.slice(starts[k], k + 1 < starts.length ? starts[k + 1] - 1 : sql.length);
    const words = codeWords(part);
    const kw = words[0];
    if (kw === undefined) continue; // blank, or a comment only
    if (kw === "CREATE") {
      if (words[1] === undefined || ["TEMP", "TEMPORARY", "GLOBAL", "LOCAL"].includes(words[1])) return true;
      continue;
    }
    if (kw === "ALTER") {
      if (words[1] === undefined || words[1] === "SESSION") return true;
      continue;
    }
    if (!SESSION_SAFE.has(kw)) return true;
    if (kw === "SELECT" || kw === "WITH") {
      for (let i = 0; i + 1 < words.length; i++) {
        if (words[i] === "INTO" && ["TEMP", "TEMPORARY", "GLOBAL", "LOCAL"].includes(words[i + 1])) return true;
      }
    }
  }
  return false;
}

// NPS also takes the parameter name in double quotes, in any case:
// SET "DATESTYLE" TO 'SQL' and SET "datestyle" TO 'SQL' change the date
// style too (review of #1126, live on 7.2 and 11.2). A quoted name is read
// by its content; "DATESTYLE""x" is another name.
const DATESTYLE_NAME = String.raw`(?:DATESTYLE\b|"DATESTYLE"(?!"))`;
const SET_DATESTYLE = new RegExp(String.raw`SET\s+(?:(?:SESSION|LOCAL)\s+)?` + DATESTYLE_NAME, "iy");
const SET_DATESTYLE_ANYWHERE = new RegExp(String.raw`SET\s+(?:(?:SESSION|LOCAL)\s+)?` + DATESTYLE_NAME, "i");

/** The index of the first character at or after `i` that is no blank and in no comment. */
function skipBlanks(sql: string, i: number): number {
  const n = sql.length;
  while (i < n) {
    if (/\s/.test(sql[i])) i++;
    else if (sql.startsWith("--", i)) i = lineCommentEnd(sql, i);
    else if (sql.startsWith("/*", i)) {
      const e = blockCommentEnd(sql, i);
      if (e < 0) return n; // a comment with no end holds the rest of the text
      i = e;
    } else break;
  }
  return i;
}

/**
 * True when a statement of the text is SET DATESTYLE. The driver reads
 * DATE and TIMESTAMP text in the ISO style only. Text that cannot be split
 * counts as SET DATESTYLE when the words occur anywhere: the check may
 * refuse too much, never too little.
 */
export function setsDatestyle(sql: string): boolean {
  if (!SET_DATESTYLE_ANYWHERE.test(sql)) return false;
  let starts: number[];
  try {
    starts = statementStarts(sql);
  } catch {
    return true;
  }
  return starts.some((i) => {
    SET_DATESTYLE.lastIndex = skipBlanks(sql, i);
    return SET_DATESTYLE.test(sql);
  });
}


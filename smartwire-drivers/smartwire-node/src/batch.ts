// executeBatch (Issue #1059): one statement, many parameter sets.
//
// - Every parameter set is rendered before anything is sent. A bad set
//   fails the call before any I/O.
// - A DML batch of two or more sets runs in ONE transaction when the caller
//   has none open: under autocommit NPS commits after each statement, and a
//   commit for each row is slow. A failed set rolls the batch back, and the
//   error names the set. Inside a transaction of the caller, the batch stays
//   in that transaction.
// - A large plain INSERT batch loads its rows through an external table
//   (REMOTESOURCE 'odbc') from a temporary file in a private directory:
//   one statement in place of one round trip for each row. A value that the
//   text file cannot carry exactly keeps the statement path.

import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { CatalogError } from "./catalog";
import { normalPath, sqlPath } from "./exttab";
import { SmartWireError } from "./errors";
import { firstKeyword, renderParams, txEndStatements } from "./sql";
import type { BatchOptions, BatchResult, Column, Logger, QueryOptions } from "./types";

/** What executeBatch needs from a connection. */
export interface BatchHost {
  readonly inTransaction: boolean;
  readonly isClosed: boolean;
  begin(): Promise<void>;
  commit(): Promise<void>;
  rollback(): Promise<void>;
  execute(sql: string, params?: readonly unknown[], options?: QueryOptions): Promise<number>;
  query(sql: string, params?: readonly unknown[], options?: QueryOptions): Promise<{ columns: Column[] }>;
  /** @internal */
  batchEnv(): { localDataDir: string | undefined; log: Logger; closeNow(): void };
  /** @internal The one name rule of the driver (Catalog.resolveName). */
  resolveName(name: string): Promise<string>;
  /** @internal The load guard: the server may read only this file (see Connection.expectLoad). */
  expectLoad(file: string): void;
  /** @internal */
  endLoadExpect(): { served: boolean; refused: string | undefined };
}

/** Test hooks. */
export const batchHooks = {
  /** Runs after the data file is written, before the load statement. */
  beforeLoad: (_dir: string, _file: string): void => undefined,
};

const DML = new Set(["INSERT", "UPDATE", "DELETE"]);
const IDENT = "[A-Za-z_][A-Za-z0-9_$]*";
// The plain INSERT that the external-table path takes: INSERT INTO
// t [(columns)] VALUES (?, ..., ?), with unquoted names only. A statement
// that the statement path would refuse must not pass here.
const BULK_INSERT = new RegExp(
  `^\\s*INSERT\\s+INTO\\s+(${IDENT}(?:\\.${IDENT}){0,2})\\s*` +
  `(?:\\(\\s*(${IDENT}(?:\\s*,\\s*${IDENT})*)\\s*\\))?\\s*VALUES\\s*\\(\\s*(\\?(?:\\s*,\\s*\\?)*)\\s*\\)\\s*;?\\s*$`, "i");
// A line of the "Found bad records" list of an .nzlog file:
//   1: 6(16) [3, DATE] month greater than 12, "2024-13-45"[|]
const BAD_RECORD = /^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$/;
const INT_OIDS = new Set([2500, 21, 23, 20]);
const TEXT_OIDS = new Set([1042, 1043, 2522, 2530]);
const DATE_TEXT = /^\d{4}-\d{2}-\d{2}$/;
const TIME_TEXT = /^\d{2}:\d{2}:\d{2}(\.\d{1,6})?$/;
const TIMESTAMP_TEXT = /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(\.\d{1,6})?$/;
const WRITE_CHUNK = 1 << 20;

/** A value or a table that the external-table path does not take. */
class NotBulk extends Error {}

/** The positional text of a number, and its digits after the point. The external-table parser refuses an exponent. */
function numberText(v: unknown): [string, number] {
  if (typeof v === "bigint") return [v.toString(), 0];
  if (typeof v !== "number" || !Number.isFinite(v)) throw new NotBulk("not a finite number");
  if (Number.isInteger(v) && !Number.isSafeInteger(v)) throw new NotBulk("an integer past 2^53");
  const text = String(v);
  if (/e/i.test(text)) throw new NotBulk("a number with an exponent");
  const dot = text.indexOf(".");
  return [text, dot < 0 ? 0 : text.length - dot - 1];
}

/**
 * The external-table text of one value for a column. The file uses
 * DELIMITER '|', ESCAPECHAR '\' and NULLVALUE '\N': a NULL is the two
 * characters \N with no escape, and every backslash, '|', CR and LF of a
 * value is escaped, so a value never reads as NULL or as a delimiter.
 * Throws NotBulk when the value and the column type do not pair exactly as
 * on the statement path (for example a NUMERIC with more digits after the
 * point than the scale: a literal is rounded, the external table refuses).
 * @internal
 */
export function bulkText(v: unknown, col: Column): string {
  if (v === null) return "\\N";
  const oid = col.typeOid;
  if (INT_OIDS.has(oid)) {
    if (typeof v !== "bigint" && !(typeof v === "number" && Number.isSafeInteger(v))) throw new NotBulk("not an integer");
    return v.toString();
  }
  if (oid === 1700) {
    const [text, places] = numberText(v);
    if (places > 0 && (col.scale === undefined || places > col.scale)) throw new NotBulk("more digits after the point than the scale");
    return text;
  }
  if (oid === 700 || oid === 701) {
    // REAL holds fewer digits than a JavaScript number: a literal is rounded by the server cast.
    if (oid === 700 && typeof v === "number" && Math.fround(v) !== v) throw new NotBulk("a number that REAL cannot hold exactly");
    return numberText(v)[0];
  }
  if (oid === 16) {
    if (typeof v !== "boolean") throw new NotBulk("not a boolean");
    return v ? "1" : "0";
  }
  if (typeof v !== "string") throw new NotBulk("not text");
  if (oid === 1082) {
    if (!DATE_TEXT.test(v)) throw new NotBulk("not an ISO date");
    return v;
  }
  if (oid === 1083) {
    if (!TIME_TEXT.test(v)) throw new NotBulk("not an ISO time");
    return v;
  }
  if (oid === 1114 || oid === 1184) {
    if (!TIMESTAMP_TEXT.test(v)) throw new NotBulk("not an ISO timestamp");
    return v;
  }
  if (!TEXT_OIDS.has(oid)) throw new NotBulk(`column type ${oid}`);
  // Non-ASCII text depends on the column type (LATIN9 for CHAR and VARCHAR,
  // UTF-8 for NCHAR and NVARCHAR), and a NUL cannot travel: statement path.
  // eslint-disable-next-line no-control-regex
  if (/[^\x01-\x7f]/.test(v)) throw new NotBulk("text");
  return v.replace(/\\/g, "\\\\").replace(/\|/g, "\\|").replace(/\r/g, "\\\r").replace(/\n/g, "\\\n");
}

function decorate(e: unknown, index: number, total: number, state: string, rowCount: number): unknown {
  if (!(e instanceof SmartWireError)) return e;
  e.message = `executeBatch: the parameter set at index ${index} (set ${index + 1} of ${total}) failed: ${e.message}; ${state}`;
  e.batchIndex = index;
  e.batchRowCount = rowCount;
  return e;
}

/** The failure of one set, kept until the outcome of the ROLLBACK is known. */
class SetFailure {
  constructor(readonly error: unknown, readonly index: number) {}
}

/** @internal The implementation of Connection.executeBatch. */
export async function executeBatch(conn: BatchHost, sql: string, sets: readonly (readonly unknown[])[],
  options: BatchOptions = {}): Promise<BatchResult> {
  if (!Array.isArray(sets)) throw new SmartWireError("executeBatch: the parameter sets must be an array of arrays; nothing was sent");
  const bulkRows = options.bulkRows ?? 20;
  if (!Number.isInteger(bulkRows) || bulkRows < 0) {
    throw new SmartWireError("executeBatch: bulkRows must be an integer, 0 (off) or more; nothing was sent");
  }
  // Render every set first: a bad set fails before any I/O.
  const texts: string[] = [];
  for (let i = 0; i < sets.length; i++) {
    if (!Array.isArray(sets[i])) {
      throw Object.assign(new SmartWireError(`executeBatch: the parameter set at index ${i} is not an array; nothing was sent`), { batchIndex: i, batchRowCount: 0 });
    }
    try {
      texts.push(renderParams(sql, sets[i]));
    } catch (e) {
      if (!(e instanceof SmartWireError)) throw e;
      throw Object.assign(new SmartWireError(`executeBatch: the parameter set at index ${i} (set ${i + 1} of ${sets.length}) is not ` +
        `valid: ${e.message}; nothing was sent`, { cause: e }), { batchIndex: i, batchRowCount: 0 });
    }
  }
  const callOptions: QueryOptions = { timeout: options.timeout, signal: options.signal };
  const total = sets.length;
  const rowCounts: number[] = [];
  if (total === 0) return { rowCount: 0, rowCounts, bulk: 0 };
  const [commits, rollbacks] = txEndStatements(sql);
  const dml = DML.has(firstKeyword(sql)) && commits === 0 && rollbacks === 0;
  const callerTx = conn.inTransaction;
  // SQL text with its own COMMIT or ROLLBACK would end the batch
  // transaction in the middle: such text keeps the autocommit path.
  const batchTx = total > 1 && !callerTx && dml;
  let bulk = 0;

  const runSets = async (from: number): Promise<void> => {
    for (let i = from; i < total; i++) {
      try {
        rowCounts.push(await conn.execute(texts[i], undefined, callOptions));
      } catch (e) {
        throw new SetFailure(e, i);
      }
    }
  };

  /** End the batch transaction after a failure. True when no transaction is open afterwards. */
  const rollbackBatch = async (): Promise<boolean> => {
    if (conn.isClosed) return false;
    if (!conn.inTransaction) return true;
    try {
      await conn.rollback();
      if (!conn.inTransaction) return true;
    } catch (e) {
      conn.batchEnv().log.warn(`smartwire: executeBatch: the ROLLBACK of the batch transaction failed: ${(e as Error).message}`);
    }
    // Later autocommit statements would run inside the old transaction and
    // never commit. The server rolls back the transaction of a closed session.
    if (!conn.isClosed) conn.batchEnv().closeNow();
    return false;
  };

  if (!batchTx) {
    try {
      await runSets(0);
    } catch (f) {
      if (!(f instanceof SetFailure)) throw f;
      const done = rowCounts.reduce((a, b) => a + b, 0);
      const before = f.index === 0 ? "no set ran before it" : `${f.index} set(s) ran before it (${done} rows)`;
      const state = callerTx
        ? `${before}, in the open transaction of the caller; roll that transaction back`
        : dml || f.index === 0 ? `${before}${f.index ? " and are committed (autocommit)" : ""}`
          : `${before}; the server ran them outside a batch transaction`;
      throw decorate(f.error, f.index, total, state, done);
    }
    return { rowCount: rowCounts.reduce((a, b) => a + b, 0), rowCounts, bulk };
  }

  const ROLLED_BACK = "all sets are rolled back: executeBatch ran them in one transaction, none is committed";
  const NOT_CONFIRMED = "the ROLLBACK of the batch transaction was not confirmed, so the driver closed the connection; " +
    "the server rolls back the transaction of a closed session";
  await conn.begin();
  try {
    const m = bulkRows > 0 && total >= bulkRows ? BULK_INSERT.exec(sql) : null;
    if (m !== null) {
      bulk = await bulkLoad(conn, m, sets, callOptions);
      for (let i = 0; i < bulk; i++) rowCounts.push(1);
    }
    await runSets(bulk);
    await conn.commit();
  } catch (f) {
    const ok = await rollbackBatch();
    if (f instanceof SetFailure) throw decorate(f.error, f.index, total, ok ? ROLLED_BACK : NOT_CONFIRMED, 0);
    if (f instanceof SmartWireError) {
      // A failed COMMIT (40000), an unknown outcome (08007) or a bulk load
      // that names its bad sets: no row is reported as done.
      f.batchRowCount = f.sqlstate === "08007" ? -1 : 0;
      if (f.sqlstate !== "08007") f.message += `; ${ok ? ROLLED_BACK : NOT_CONFIRMED}`;
    }
    throw f;
  }
  return { rowCount: rowCounts.reduce((a, b) => a + b, 0), rowCounts, bulk };
}

/**
 * Load the sets through an external table from a temporary client file.
 * Returns the number of sets loaded: the sets before the first one that
 * the text form cannot carry exactly. That set and the rest run as
 * statements in the same transaction. A file setup error logs a warning
 * and returns 0. Runs inside the batch transaction: the caller commits, or
 * rolls back on an error.
 */
async function bulkLoad(conn: BatchHost, m: RegExpExecArray, sets: readonly (readonly unknown[])[],
  options: QueryOptions): Promise<number> {
  const env = conn.batchEnv();
  const table = m[1];
  const width = m[3].split(",").length;
  // SAMEAS needs the file columns in the table order: the INSERT must name
  // all columns in that order, or none. NPS folds an unquoted name to its
  // identifier_case; a quoted mixed-case column does not match an unquoted name.
  let cols: Column[];
  try {
    cols = (await conn.query(`SELECT * FROM ${table} LIMIT 0`, undefined, { ...options, rowMode: "array" })).columns;
  } catch (e) {
    // The INSERT of the first set would fail for the same reason.
    throw new SetFailure(e, 0);
  }
  if (cols.length !== width) return 0;
  if (m[2] !== undefined) {
    // The fold of the catalog (contract section 5.1), never a fold of its
    // own: toUpperCase() was wrong on a LOWERCASE server, and a second fold
    // can read one name in two ways.
    const names: string[] = [];
    try {
      for (const c of m[2].split(",")) names.push(await conn.resolveName(c.trim()));
    } catch (e) {
      if (!(e instanceof CatalogError)) throw new SetFailure(e, 0);
      // The statements need no fold: the server folds their names itself.
      env.log.warn(`smartwire: executeBatch: the column names cannot be read (${e.message}); the sets run as statements`);
      return 0;
    }
    if (names.some((n, k) => n !== cols[k].name)) return 0;
  }

  // The lines of the sets that the file can carry, up to the first that it cannot.
  const lines: string[] = [];
  for (const set of sets) {
    if (set.length !== width) break;
    try {
      lines.push(set.map((v, k) => bulkText(v, cols[k])).join("|") + "\n");
    } catch (e) {
      if (!(e instanceof NotBulk)) throw e;
      env.log.debug?.(`smartwire: executeBatch: the set at index ${lines.length} and later run as statements (${e.message})`);
      break;
    }
  }
  const n = lines.length;
  if (n === 0) return 0;

  // A private directory (mkdtemp gives mode 0700), inside localDataDir when
  // it is set, so the load passes the containment check of the driver.
  let work: string;
  try {
    work = await fs.promises.mkdtemp(path.join(sqlPath(fs.realpathSync.native(normalPath(env.localDataDir ?? os.tmpdir()))),
      "smartwire-batch-"));
  } catch (e) {
    env.log.warn(`smartwire: executeBatch: the external-table path cannot create its temporary directory (${(e as Error).message}); ` +
      "the sets run as statements");
    return 0;
  }
  try {
    const data = path.join(work, "rows.txt");
    // The path goes into SQL text as a literal. A NUL or a line end cannot be there.
    if (/[\0\r\n]/.test(data)) {
      env.log.warn("smartwire: executeBatch: the temporary directory name has a control character; the sets run as statements");
      return 0;
    }
    try {
      const C = fs.constants;
      // O_EXCL and O_NOFOLLOW: never write through a name that is there.
      const fh = await fs.promises.open(data, C.O_WRONLY | C.O_CREAT | C.O_EXCL | (C.O_NOFOLLOW ?? 0), 0o600);
      try {
        let chunk = "";
        for (const line of lines) {
          chunk += line;
          if (chunk.length >= WRITE_CHUNK) {
            await fh.writeFile(chunk, "latin1");
            chunk = "";
          }
        }
        if (chunk) await fh.writeFile(chunk, "latin1");
      } finally {
        await fh.close();
      }
    } catch (e) {
      env.log.warn(`smartwire: executeBatch: the external-table path cannot write its data file (${(e as Error).message}); ` +
        "the sets run as statements");
      return 0;
    }
    batchHooks.beforeLoad(work, data);
    // The paths go into SQL without a Windows \\?\ prefix (review of #1114, N6),
    // as in the load: the server and the guard see the same path.
    const lit = (p: string): string => sqlPath(p).replace(/'/g, "''");
    const load = `INSERT INTO ${table} SELECT * FROM EXTERNAL '${lit(data)}' SAMEAS ${table} ` +
      "USING (REMOTESOURCE 'odbc' DELIMITER '|' ESCAPECHAR '\\' NULLVALUE '\\N' ENCODING 'internal' " +
      `DATESTYLE 'YMD' DATEDELIM '-' CTRLCHARS TRUE CRINSTRING TRUE MAXERRORS ${n} LOGDIR '${lit(work)}')`;
    let loaded = 0;
    let failure: unknown;
    // The guard of the bulk load (contract section 7): during this statement
    // the server may read only this file, write its logs only into `work`,
    // and may not unload.
    conn.expectLoad(data);
    try {
      loaded = await conn.execute(load, undefined, options);
    } catch (e) {
      failure = e;
    }
    const guard = conn.endLoadExpect();
    if (guard.refused !== undefined) {
      // The server asked for another file, a log file elsewhere or an
      // unload. The batch fails: a run as statements would hide that.
      throw new SmartWireError(`executeBatch: the external-table load was refused: ${guard.refused}`, { cause: failure });
    }
    if (failure !== undefined) {
      const e = failure;
      // A statement error (for example a NUMERIC overflow in the INSERT)
      // names no set. Roll back and run every set as a statement: that
      // error then names the exact set. A cancel, a timeout or a lost
      // connection is not such an error.
      const state = e instanceof SmartWireError ? e.sqlstate : undefined;
      if (conn.isClosed || state === "57014" || state === "08006" || state === "08007") throw e;
      env.log.warn(`smartwire: executeBatch: the external-table load failed (${(e as Error).message}); the driver rolls back ` +
        "and runs the sets as statements");
      await conn.rollback();
      if (conn.inTransaction) throw e;
      await conn.begin();
      return 0;
    }
    // A count from a file that the driver did not send is no proof of a load.
    if (!guard.served) throw new SmartWireError("executeBatch: the server did not read the client file of the external-table load");
    if (loaded === n) return n;
    throw badRows(work, n, loaded);
  } finally {
    try {
      await fs.promises.rm(work, { recursive: true, force: true });
    } catch (e) {
      env.log.warn(`smartwire: executeBatch: cannot remove the temporary directory ${JSON.stringify(work)}: ${(e as Error).message}`);
    }
  }
}

/**
 * The error of a load that skipped rows. The set numbers come from the
 * "Found bad records" list of the .nzlog file: its input row number is the
 * set number. A load that lost rows never reads as a success.
 */
function badRows(work: string, n: number, loaded: number): SmartWireError {
  const bad: { index: number; text: string }[] = [];
  let names: string[] = [];
  try {
    names = fs.readdirSync(work).sort();
  } catch {
    // The count below still fails the batch.
  }
  for (const name of names) {
    if (!name.endsWith(".nzlog") && !name.includes(".nzlog.")) continue;
    let text: string;
    try {
      text = fs.readFileSync(path.join(work, name), "latin1");
    } catch {
      continue; // the count below still fails the batch
    }
    for (const line of text.split(/\r?\n/)) {
      const hit = BAD_RECORD.exec(line);
      if (hit !== null) bad.push({ index: Number(hit[1]) - 1, text: `index ${Number(hit[1]) - 1} (column ${hit[2]}, ${hit[3].trim()}): ${hit[4].trim()}` });
    }
  }
  const missing = n - Math.max(loaded, 0);
  let e: SmartWireError;
  if (bad.length > 0 && bad.length === missing) {
    const more = bad.length > 10 ? `; and ${bad.length - 10} more` : "";
    e = new SmartWireError(`executeBatch: ${bad.length} of ${n} parameter sets failed: ${bad.slice(0, 10).map((b) => b.text).join("; ")}${more}`);
    e.batchIndexes = bad.map((b) => b.index);
  } else {
    e = new SmartWireError(`executeBatch: the server loaded ${loaded} of ${n} parameter sets, and the driver cannot name the ` +
      `failed sets (the load log lists ${bad.length})`);
    e.batchIndexes = bad.map((b) => b.index);
  }
  e.batchIndex = e.batchIndexes[0];
  e.batchRowCount = 0;
  return e;
}

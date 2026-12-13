// Error classes of the smartwire Node.js driver.

import type { LoadBadRow, Result } from "./types";

/**
 * The server's error text, or a clear client-side message.
 *
 * `results` holds the results of the statements that completed before the
 * error, in order (multi-statement SQL). `sqlstate` is set for the errors
 * of the driver itself: 25P02 (the transaction is aborted), 40000 (rolled
 * back, not committed), 25001 (a transaction is already open), 57014 (the
 * statement was cancelled or timed out), 08006 (the connection is lost),
 * 22021 (CHAR or VARCHAR bytes that are not valid in the configured
 * encoding). NPS sends no SQLSTATE, so a server error has `sqlstate`
 * undefined.
 */
export class SmartWireError extends Error {
  readonly sqlstate: string | undefined;
  results: Result[];
  /** executeBatch: the index (from 0) of the first parameter set that failed. */
  batchIndex?: number;
  /** executeBatch: the indexes of every failed set, when the server names them (external-table path). */
  batchIndexes?: number[];
  /**
   * executeBatch: the rows that are done when the error is raised. 0 after
   * a rolled-back batch; -1 when the outcome of the COMMIT is not known.
   */
  batchRowCount?: number;
  /**
   * loadRows and loadCsv: the bad rows that the server logged for a failed
   * load, also when the error is another server error (for example 57014).
   */
  badRows?: LoadBadRow[];

  constructor(message: string, options: { sqlstate?: string; results?: Result[]; cause?: unknown } = {}) {
    super(message, options.cause === undefined ? undefined : { cause: options.cause });
    this.name = "SmartWireError";
    this.sqlstate = options.sqlstate;
    this.results = options.results ?? [];
  }
}

/**
 * The connection was lost during the COMMIT round trip, before the tag of
 * the server arrived. The server may have committed, so nobody can know the
 * outcome. Read the data again before you run the transaction again.
 * sqlstate 08007, the same as the other smartwire drivers.
 */
export class CommitOutcomeUnknownError extends SmartWireError {
  constructor(message: string, options: { results?: Result[]; cause?: unknown } = {}) {
    super(message, { ...options, sqlstate: "08007" });
    this.name = "CommitOutcomeUnknownError";
  }
}

/**
 * The server rolled the transaction back, or the driver did: the work is
 * not committed. A statement of the transaction failed, or COMMIT was
 * answered with ROLLBACK. sqlstate 40000. It is a SmartWireError, so a
 * catch of SmartWireError still sees it.
 */
export class TransactionRolledBackError extends SmartWireError {
  constructor(message: string, options: { sqlstate?: string; results?: Result[]; cause?: unknown } = {}) {
    super(message, { ...options, sqlstate: "40000" });
    this.name = "TransactionRolledBackError";
  }
}

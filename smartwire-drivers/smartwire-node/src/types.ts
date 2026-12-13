// Public data types of the smartwire Node.js driver.

import type { Connection } from "./connection";

/** The JavaScript value of one result cell. NULL is `null`. */
export type Value = null | boolean | number | bigint | string | Buffer;

/** One row: an object keyed by column name, or an array in column order. */
export type Row = Record<string, Value> | Value[];

/** How the driver gives a row. "object" is the default. */
export type RowMode = "object" | "array";

/**
 * One result column with its declared size. `precision` and `scale` are set
 * for NUMERIC; `length` (characters, or bytes for VARBINARY) for CHAR,
 * VARCHAR, NCHAR, NVARCHAR and VARBINARY. `undefined` means that the server
 * sent no size, never zero.
 */
export interface Column {
  name: string;
  typeOid: number;
  precision?: number;
  scale?: number;
  length?: number;
}

/** The result of one statement. */
export interface Result<R = Row> {
  /** The columns of a row-returning statement, in order. */
  columns: Column[];
  /** The rows, in the row mode of the call. */
  rows: R[];
  /**
   * The affected-row count of INSERT, UPDATE and DELETE. -1 when the
   * command tag carries no count.
   */
  rowCount: number;
  /** The command tag of the server, for example "INSERT 0 5" or "CREATE TABLE". */
  command: string;
  /** The server notices of the statement (EXPLAIN plans, warnings), at most 100. */
  notices: string[];
}

/** The encoding of CHAR, VARCHAR and VARFIXEDCHAR bytes of a table row. */
export type CharVarcharEncoding = "latin9" | "latin1" | "utf8";

/** The decode of JSON, JSONB and JSONPATH bytes. */
export type JsonEncoding = "auto" | "utf8" | "latin9";

/** Certificate check of a TLS session. */
export type SslVerify = "full" | "ca" | "none";

/** A row that the server refused in a bulk load (loadRows, loadCsv), from the .nzlog file of the load. */
export interface LoadBadRow {
  /** The record of the load file, from 1 (the row of loadRows, the data record of loadCsv). */
  row: number;
  /** loadCsv: the line of the CSV file where the record starts. */
  line?: number;
  /** The column name, or its number when the log names no loaded column. */
  column: string | number;
  /** The column type that the server read. */
  type: string;
  /** The reason of the server. */
  reason: string;
}

/** Something that can log the warnings, info and debug lines of the driver. */
export interface Logger {
  warn(message: string): void;
  /** Counts of the bulk load (rows sent, inserted, rejected); never a row value. Without it, the line goes to debug. */
  info?(message: string): void;
  debug?(message: string): void;
}

export interface ConnectOptions {
  /**
   * A function that gets the new connection after the login and before
   * connect() returns, for example to set the session up. If it throws (or
   * its promise rejects), the driver closes the connection and the error
   * goes to the caller. It must not leave a transaction open: commit() or
   * rollback() in it. A pool runs it for each connection that it opens.
   */
  onConnect?: (conn: Connection) => void | Promise<void>;
  host: string;
  /** Default 5480. */
  port?: number;
  database: string;
  user: string;
  /** The password. Not used (never sent) with `kerberos: true`. */
  password?: string;
  /**
   * Log in with the Kerberos ticket of the caller (kinit) instead of a
   * password. Needs the optional npm package "kerberos". The driver checks
   * the reply of the server (mutual authentication) and never falls back
   * to a password login. `host` must be the host name of the appliance
   * principal netezza/<host>, never an IP address. Default false.
   */
  kerberos?: boolean;
  /**
   * External tables with REMOTESOURCE 'odbc': the only directory where the
   * driver reads and writes the files that the server names. A path outside
   * it, a symlink at the last component and a file with more than one hard
   * link are refused. A relative name is below this directory. Default: no
   * confinement (the files are still created with O_EXCL and O_NOFOLLOW).
   */
  localDataDir?: string;
  /** An unload replaces a regular file that exists (never through a link). Default false. */
  unloadOverwrite?: boolean;
  /**
   * When the unload file exists, write to NAME.YYYYMMDD-HHMMSS (local time),
   * then NAME.YYYYMMDD-HHMMSS.2, and so on. Default false: the statement fails.
   */
  unloadTimestamp?: boolean;
  /**
   * 0 prefer cleartext (the default), 1 only cleartext, 2 prefer TLS,
   * 3 only TLS. Any other value fails before any network I/O.
   */
  securityLevel?: number;
  /**
   * The certificate check when the session uses TLS. "full" (the default
   * when no sslRootCert is given): the chain and the host name. "ca" (the
   * default when sslRootCert is given): the chain only; a stock appliance
   * certificate has no host name that a check can match. "none": encrypt
   * with no check, which gives no protection against an active attacker.
   * An explicit "full" or "ca", or an sslRootCert, demands TLS: level 0
   * then asks for TLS as level 2 does, and level 1 fails before any I/O.
   */
  sslVerify?: SslVerify;
  /** PEM text or the path of a PEM file: the appliance certificate or its CA. */
  sslRootCert?: string | Buffer;
  /** Refuse a TLS session without forward secrecy, before any login byte. */
  requireForwardSecrecy?: boolean;
  /** The decode of CHAR and VARCHAR bytes. Default "latin9". */
  charVarcharEncoding?: string;
  /**
   * The decode of JSON, JSONB and JSONPATH values. NPS sends them in UTF-8
   * or in LATIN9, with no marker. "auto" (the default): UTF-8, and LATIN9
   * when the bytes are not valid UTF-8. "utf8" or "latin9" forces one
   * decode; with "utf8", other bytes raise sqlstate 22021.
   */
  jsonEncoding?: string;
  /**
   * Session settings from session-settings.json, by name, for this
   * connection. They replace the values of the files and the environment.
   */
  session?: Record<string, unknown>;
  /** Default row mode of the queries. Default "object". */
  rowMode?: RowMode;
  /** Limit of the connect and login, in milliseconds. Default 30000. */
  connectTimeout?: number;
  /**
   * After an early end of a stream, the driver reads the rest of the
   * answer with no cancel. When the server sends nothing for this many
   * milliseconds, the driver closes the connection. Default 60000.
   */
  drainTimeout?: number;
  /** TCP keepalive (default true, first probe after 60 s). */
  tcpKeepAlive?: boolean;
  /** Where warnings go. Default: process.emitWarning. */
  logger?: Logger;
}

export interface QueryOptions {
  /** Row mode of this call. Default: the row mode of the connection. */
  rowMode?: RowMode;
  /**
   * Query timeout in milliseconds. 0 means no limit. Default: the session
   * setting query_timeout (seconds), or no limit.
   */
  timeout?: number;
  /** An AbortSignal that cancels the statement. */
  signal?: AbortSignal;
}

export interface BatchOptions extends Omit<QueryOptions, "rowMode"> {
  /**
   * The number of parameter sets from which a plain INSERT batch loads its
   * rows through an external table. Default 20. 0 turns that path off.
   * The timeout of the call applies to each statement of the batch.
   */
  bulkRows?: number;
}

/** The result of executeBatch. */
export interface BatchResult {
  /** The total of the affected rows. */
  rowCount: number;
  /** The affected rows of each parameter set, in order. */
  rowCounts: number[];
  /** The number of sets that the driver loaded through an external table. */
  bulk: number;
}

export interface StreamOptions extends QueryOptions {
  /** Rows per batch. The driver holds at most two batches. Default 1000. */
  fetchSize?: number;
}

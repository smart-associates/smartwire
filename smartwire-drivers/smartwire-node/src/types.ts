// Public data types of the smartwire Node.js driver.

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

/** Certificate check of a TLS session. */
export type SslVerify = "full" | "ca" | "none";

/** Something that can log the warnings and debug lines of the driver. */
export interface Logger {
  warn(message: string): void;
  debug?(message: string): void;
}

export interface ConnectOptions {
  host: string;
  /** Default 5480. */
  port?: number;
  database: string;
  user: string;
  password?: string;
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
   * Session settings from session-settings.json, by name, for this
   * connection. They replace the values of the files and the environment.
   */
  session?: Record<string, unknown>;
  /** Default row mode of the queries. Default "object". */
  rowMode?: RowMode;
  /** Limit of the connect and login, in milliseconds. Default 30000. */
  connectTimeout?: number;
  /**
   * After an early end of a stream in a transaction, the driver reads the
   * rest of the answer with no cancel. When the server sends nothing for
   * this many milliseconds, the driver closes the connection. Default 60000.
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

export interface StreamOptions extends QueryOptions {
  /** Rows per batch. The driver holds at most two batches. Default 1000. */
  fetchSize?: number;
}

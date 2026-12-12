// smartwire: the Smart Associates Node.js driver for IBM Netezza (NPS).
//
//     import { connect } from "smartwire";
//     const conn = await connect({ host, database, user, password });
//     const { rows } = await conn.query("SELECT * FROM t WHERE name = ?", ["O'Brien"]);
//     for await (const row of conn.stream("SELECT * FROM big")) { ... }
//     await conn.close();

export { connect, Connection } from "./connection";
export { RowStream } from "./stream";
export { Pool, type PoolOptions } from "./pool";
export { SmartWireError, CommitOutcomeUnknownError } from "./errors";
export { literal, renderParams } from "./sql";
export { Catalog, CatalogError, type CatalogParams, type CatalogRow, type TableKeys } from "./catalog";
export type {
  BatchOptions, BatchResult, CharVarcharEncoding, Column, ConnectOptions, JsonEncoding, Logger, QueryOptions, Result, Row, RowMode, SslVerify, StreamOptions, Value,
} from "./types";

// A connection pool. One NPS connection runs one statement at a time, so
// concurrency in Node.js comes from several connections.

import { connect, defaultLogger, type Connection } from "./connection";
import { SmartWireError } from "./errors";
import type { BatchOptions, BatchResult, ConnectOptions, Logger, QueryOptions, Result, Value } from "./types";

export interface PoolOptions extends ConnectOptions {
  /** The most connections open at one time. Default 10. */
  max?: number;
  /** Close a connection that stayed idle this many milliseconds. Default 30000; 0 keeps it. */
  idleTimeout?: number;
  /** The longest wait of acquire() for a free connection, in milliseconds. Default 30000. */
  acquireTimeout?: number;
}

interface Waiter {
  resolve: (c: Connection) => void;
  reject: (e: Error) => void;
  timer: NodeJS.Timeout;
}

export class Pool {
  private readonly opts: ConnectOptions;
  private readonly log: Logger;
  private readonly max: number;
  private readonly idleTimeout: number;
  private readonly acquireTimeout: number;
  private readonly idle: { conn: Connection; timer: NodeJS.Timeout | undefined }[] = [];
  private readonly busy = new Set<Connection>();
  private readonly releasing = new Set<Connection>();
  private readonly waiters: Waiter[] = [];
  private opening = 0;
  private ended = false;

  constructor(options: PoolOptions) {
    const { max = 10, idleTimeout = 30_000, acquireTimeout = 30_000, ...conn } = options;
    if (!Number.isInteger(max) || max < 1) throw new SmartWireError("max must be an integer of 1 or more");
    if (typeof idleTimeout !== "number" || !(idleTimeout >= 0)) throw new SmartWireError("idleTimeout must be 0 or more milliseconds");
    if (typeof acquireTimeout !== "number" || !(acquireTimeout > 0)) throw new SmartWireError("acquireTimeout must be above 0 milliseconds");
    this.opts = conn;
    this.log = conn.logger ?? defaultLogger;
    this.max = max;
    this.idleTimeout = idleTimeout;
    this.acquireTimeout = acquireTimeout;
  }

  /** Connections open now (idle, in use and in the connect phase). */
  get size(): number {
    return this.idle.length + this.busy.size + this.opening;
  }

  get idleCount(): number {
    return this.idle.length;
  }

  /** Take a connection. Give it back with release(). */
  async acquire(): Promise<Connection> {
    if (this.ended) throw new SmartWireError("the pool has ended");
    for (;;) {
      const item = this.idle.pop();
      if (item === undefined) break;
      clearTimeout(item.timer);
      if (item.conn.isClosed) continue; // the server or the network closed it
      this.busy.add(item.conn);
      return item.conn;
    }
    if (this.size < this.max) {
      this.opening++;
      let c: Connection;
      try {
        c = await connect(this.opts);
      } catch (e) {
        // The slot is free again: a waiter must get its own try now, not
        // wait for acquireTimeout.
        this.opening--;
        this.openForWaiter();
        throw e;
      }
      this.opening--;
      if (this.ended) {
        await c.close();
        throw new SmartWireError("the pool has ended");
      }
      this.busy.add(c);
      return c;
    }
    return new Promise<Connection>((resolve, reject) => {
      const w: Waiter = {
        resolve, reject,
        timer: setTimeout(() => {
          const i = this.waiters.indexOf(w);
          if (i >= 0) this.waiters.splice(i, 1);
          reject(new SmartWireError(`no pool connection was free within ${this.acquireTimeout} ms (max ${this.max})`));
        }, this.acquireTimeout),
      };
      this.waiters.push(w);
    });
  }

  /**
   * Give a connection back. A connection with an open transaction gets a
   * ROLLBACK first: the next user must never inherit it. A connection that
   * is closed, busy or cannot roll back leaves the pool.
   */
  async release(conn: Connection): Promise<void> {
    if (!this.busy.has(conn)) throw new SmartWireError("release(): the connection is not in use from this pool");
    // A second release() while the first one rolls back would see a busy
    // connection and close it under the first one.
    if (this.releasing.has(conn)) throw new SmartWireError("release(): the connection is already being released");
    this.releasing.add(conn);
    let usable = !conn.isClosed && !conn.isBusy;
    try {
      if (usable && conn.inTransaction) {
        try {
          await conn.rollback();
        } catch (e) {
          this.log.warn(`smartwire: the pool could not roll back a released connection, so it closes it: ${(e as Error).message}`);
          usable = false;
        }
      }
    } finally {
      this.releasing.delete(conn);
    }
    if (usable && this.waiters.length && !this.ended) {
      const w = this.waiters.shift() as Waiter;
      clearTimeout(w.timer);
      w.resolve(conn);
      return;
    }
    this.busy.delete(conn);
    if (!usable || this.ended) {
      await conn.close().catch(() => undefined);
      this.openForWaiter();
      return;
    }
    const item: { conn: Connection; timer: NodeJS.Timeout | undefined } = { conn, timer: undefined };
    if (this.idleTimeout > 0) {
      item.timer = setTimeout(() => {
        const i = this.idle.indexOf(item);
        if (i >= 0) {
          this.idle.splice(i, 1);
          void conn.close().catch(() => undefined);
        }
      }, this.idleTimeout);
      item.timer.unref();
    }
    this.idle.push(item);
  }

  /** A slot came free: open a connection for the first waiter. */
  private openForWaiter(): void {
    const w = this.waiters.shift();
    if (w === undefined || this.ended) return;
    clearTimeout(w.timer);
    this.opening++;
    connect(this.opts).then((c) => {
      this.opening--;
      this.busy.add(c);
      w.resolve(c);
    }, (e: Error) => {
      this.opening--;
      w.reject(e);
      // The slot is free again: give the next waiter its own try.
      this.openForWaiter();
    });
  }

  /** Run `fn` with a connection, and give it back after. */
  async use<T>(fn: (conn: Connection) => Promise<T>): Promise<T> {
    const c = await this.acquire();
    try {
      return await fn(c);
    } finally {
      await this.release(c);
    }
  }

  /** Run one statement on a pool connection. */
  query<R = Record<string, Value>>(sql: string, params?: readonly unknown[], options?: QueryOptions): Promise<Result<R>> {
    return this.use((c) => c.query<R>(sql, params, options));
  }

  /** Run one statement for each parameter set on a pool connection (Connection.executeBatch). */
  executeBatch(sql: string, sets: readonly (readonly unknown[])[], options?: BatchOptions): Promise<BatchResult> {
    return this.use((c) => c.executeBatch(sql, sets, options));
  }

  /** Close the idle connections and refuse new work. Connections in use close at release(). */
  async end(): Promise<void> {
    this.ended = true;
    for (const w of this.waiters.splice(0)) {
      clearTimeout(w.timer);
      w.reject(new SmartWireError("the pool has ended"));
    }
    const idle = this.idle.splice(0);
    await Promise.all(idle.map(async (i) => {
      clearTimeout(i.timer);
      await i.conn.close().catch(() => undefined);
    }));
  }
}

// A streamed result: the rows of one SELECT as an async iterator, read from
// the socket as the caller reads them.

import { SmartWireError } from "./errors";
import type { Connection } from "./connection";
import { objectKeys, toObject } from "./rows";
import type { Column, Result, Row, RowMode, StreamOptions, Value } from "./types";

/** @internal What the reader of the connection calls. */
export interface RowSink {
  attach(run: object, cancel: (reason: "timeout") => void, timeoutMs: number): void;
  setColumns(cols: Column[]): void;
  /** undefined, or a promise that resolves when the caller has taken rows. */
  push(row: Value[]): Promise<void> | undefined;
  /** Stop keeping rows and let the reader read on to the 'Z'. */
  release(): void;
}

interface RawResult { columns: Column[]; rows: Value[][]; rowCount: number; command: string; notices: string[] }

class StreamCore implements RowSink {
  private queue: Value[][] = [];
  private head = 0;
  private started = false;
  private finished = false;
  private discard = false;
  private byCaller = false;
  private timedOut = false;
  private work: Promise<RawResult[]> | undefined;
  private workDone = false;
  private workError: unknown;
  private results: RawResult[] = [];
  private ownError: SmartWireError | undefined;
  private wakeConsumer: (() => void) | undefined;
  private wakeProducer: (() => void) | undefined;
  private cancel: ((reason: "timeout") => void) | undefined;
  private timeoutMs = 0;
  private waitedMs = 0;
  private keys: string[] | undefined;
  columns: Column[] = [];
  result: Result | undefined;
  /** The lease of the pool connection at the creation of the stream. */
  private readonly epoch: number;

  constructor(private readonly conn: Connection, private readonly sql: string, private readonly opts: StreamOptions,
    private readonly mode: RowMode, private readonly fetchSize: number) {
    this.epoch = conn.leaseEpoch;
  }

  // -- the reader side --
  attach(_run: object, cancel: (reason: "timeout") => void, timeoutMs: number): void {
    this.cancel = cancel;
    this.timeoutMs = timeoutMs;
  }

  setColumns(cols: Column[]): void {
    this.columns = cols;
    if (this.mode !== "object") return;
    try {
      this.keys = objectKeys(cols);
    } catch (e) {
      // Two columns with one name: no row can be given. Read the rest of
      // the answer and drop it, as an early break does (no cancel request,
      // see stop()), and raise this error at the end.
      this.ownError = e as SmartWireError;
      this.release();
    }
  }

  push(row: Value[]): Promise<void> | undefined {
    if (this.discard) return undefined;
    this.queue.push(row);
    this.wake();
    // Backpressure: with two batches waiting, stop reading the socket
    // until the caller takes rows. The memory stays flat.
    if (this.queue.length - this.head >= 2 * this.fetchSize) {
      return new Promise<void>((resolve) => { this.wakeProducer = resolve; });
    }
    return undefined;
  }

  release(): void {
    this.discard = true;
    this.queue = [];
    this.head = 0;
    const w = this.wakeProducer;
    this.wakeProducer = undefined;
    w?.();
    this.wake();
  }

  private wake(): void {
    const w = this.wakeConsumer;
    this.wakeConsumer = undefined;
    w?.();
  }

  // -- the caller side --
  private start(): void {
    if (this.started) return;
    if (this.conn.leaseEpoch !== this.epoch) {
      // The connection went back to its pool. It can serve another user now.
      throw new SmartWireError("the connection of this stream was released to its pool; the stream did not start");
    }
    this.started = true;
    const w = this.conn.runCall(this.sql, this, { timeout: this.opts.timeout, signal: this.opts.signal });
    this.work = w;
    w.then((r) => { this.results = r; }, (e) => { this.workError = e; })
      .finally(() => { this.workDone = true; this.wake(); });
  }

  async next(): Promise<IteratorResult<Row>> {
    this.start();
    for (;;) {
      if (this.head < this.queue.length) {
        const row = this.queue[this.head++];
        if (this.head > 4096 && this.head * 2 > this.queue.length) {
          this.queue = this.queue.slice(this.head);
          this.head = 0;
        }
        if (this.wakeProducer !== undefined && this.queue.length - this.head < this.fetchSize) {
          const w = this.wakeProducer;
          this.wakeProducer = undefined;
          w();
        }
        return { value: this.keys !== undefined ? toObject(this.keys, row) : row, done: false };
      }
      if (this.finished) return { value: undefined, done: true };
      if (this.workDone) {
        this.end();
        return { value: undefined, done: true };
      }
      await this.waitServer();
    }
  }

  /** Wait for rows or the end. Only the time spent waiting for the SERVER counts against the timeout. */
  private async waitServer(): Promise<void> {
    const t0 = Date.now();
    let timer: NodeJS.Timeout | undefined;
    try {
      await new Promise<void>((resolve) => {
        this.wakeConsumer = resolve;
        if (this.timeoutMs > 0 && !this.timedOut) {
          timer = setTimeout(() => {
            this.timedOut = true;
            this.cancel?.("timeout"); // cancel and drain; the end raises 57014
            resolve();
          }, Math.max(this.timeoutMs - this.waitedMs, 0));
        }
      });
    } finally {
      clearTimeout(timer);
      this.waitedMs += Date.now() - t0;
    }
  }

  /** The end of the answer: raise its error, or keep its result. */
  private end(): void {
    this.finished = true;
    if (this.ownError !== undefined) throw this.ownError;
    if (this.workError !== undefined) {
      const e = this.workError;
      if (this.timedOut && e instanceof SmartWireError && e.sqlstate !== "57014") {
        throw new SmartWireError(`query timeout: the server sent no row within ${this.timeoutMs} ms; the driver ` +
          "cancelled the statement", { sqlstate: "57014", cause: e });
      }
      throw e;
    }
    if (this.discard && !this.byCaller) {
      // Rows were dropped (a timeout, an abort or close()). The statement
      // may have ended well, but the caller did not get every row: that
      // must never read as the end of the rows.
      if (this.conn.isClosed) throw new SmartWireError("the connection was closed before the end of the stream", { sqlstate: "08006" });
      throw new SmartWireError(this.timedOut ? `query timeout: the server sent no row within ${this.timeoutMs} ms; the ` +
        "driver cancelled the statement" : "the stream was cancelled before its end", { sqlstate: "57014" });
    }
    if (this.results.length > 1) {
      throw new SmartWireError(`the SQL text has ${this.results.length} statements and the server ran all of them; ` +
        "stream() reads one statement: use queryAll() for multi-statement SQL");
    }
    const r = this.results[0] ?? { columns: this.columns, rows: [], rowCount: -1, command: "", notices: [] };
    this.result = { ...r, rows: [] };
  }

  /**
   * An early end (a break out of the loop, or return()). Read the rest of
   * the answer to its 'Z' and drop it. Send NO cancel request, inside or
   * outside a transaction (owner rule, #816): on NPS 7.2 a cancel request
   * that reaches a backend while it sends the rows of a SELECT trips an
   * internal assertion of the server, and the whole system restarts (the
   * #969 incident). A cancel inside a transaction would also abort it.
   * The reader reads the socket with no pause from the break to the 'Z'.
   * Close the connection only when the server sends no message for
   * drainTimeout ms. The socket never closes while the server answers.
   */
  async stop(): Promise<void> {
    if (!this.started || this.finished) {
      this.finished = true;
      return;
    }
    this.byCaller = true;
    if (this.workDone) {
      try {
        this.end();
      } catch {
        // The caller ended the stream; an error of its statement is not news.
      }
      return;
    }
    this.finished = true;
    const wasClosed = this.conn.isClosed;
    const inTx = this.conn.inTransaction;
    this.release();
    let drainError: SmartWireError | undefined;
    const limit = this.conn.drainTimeout;
    let seen = this.conn.progress;
    const watchdog = setInterval(() => {
      if (this.conn.progress === seen) {
        drainError = new SmartWireError(`the server sent no message for ${limit} ms (drainTimeout) while the ended ` +
          "stream drained: the connection is closed. The server may still run the statement" +
          (inTx ? ", and it rolls back the open transaction" : ""), { sqlstate: "08006" });
        this.conn.abandonNow();
      }
      seen = this.conn.progress;
    }, limit);
    try {
      await (this.work as Promise<RawResult[]>).catch(() => undefined);
      while (!this.workDone) await new Promise<void>((r) => setImmediate(r));
    } finally {
      clearInterval(watchdog);
    }
    if (drainError !== undefined) throw drainError;
    if (!wasClosed && this.conn.isClosed) {
      throw new SmartWireError("the answer of the ended stream did not end in time: the connection is closed", { sqlstate: "08006" });
    }
  }

  /** The caller dropped the stream before its end: drain in the background. */
  dropped(): void {
    if (!this.started || this.finished) return;
    this.conn.setRecovery(this.stop().catch((e: Error) => {
      process.emitWarning(`smartwire: the drain of a dropped stream failed: ${e.message}`, "SmartWireWarning");
    }));
  }
}

const registry = new FinalizationRegistry<StreamCore>((core) => core.dropped());

/**
 * The rows of one SELECT, as an async iterator:
 *
 *     for await (const row of conn.stream("SELECT * FROM t")) { ... }
 *
 * `columns` is set when the row descriptor arrives. `result` is the
 * statement's result (command tag and notices, no rows) after the end.
 */
export class RowStream<R = Record<string, Value>> implements AsyncIterableIterator<R> {
  private readonly core: StreamCore;

  /** @internal Use Connection.stream(). */
  constructor(conn: Connection, sql: string, opts: StreamOptions, mode: RowMode) {
    const fetchSize = opts.fetchSize ?? 1000;
    if (!Number.isInteger(fetchSize) || fetchSize < 1) throw new SmartWireError("fetchSize must be an integer of 1 or more");
    if (opts.timeout !== undefined && (typeof opts.timeout !== "number" || !(opts.timeout >= 0))) {
      throw new SmartWireError("timeout must be a number of milliseconds, 0 or more");
    }
    this.core = new StreamCore(conn, sql, opts, mode, fetchSize);
    registry.register(this, this.core, this);
  }

  get columns(): Column[] {
    return this.core.columns;
  }

  get result(): Result | undefined {
    return this.core.result;
  }

  [Symbol.asyncIterator](): this {
    return this;
  }

  next(): Promise<IteratorResult<R>> {
    return this.core.next() as Promise<IteratorResult<R>>;
  }

  /** The end of a `for await` loop by break, return or throw. */
  async return(): Promise<IteratorResult<R>> {
    registry.unregister(this);
    await this.core.stop();
    return { value: undefined, done: true };
  }

  async throw(e?: unknown): Promise<IteratorResult<R>> {
    await this.return();
    throw e;
  }

  /** End the stream before its end (the same as a break). */
  async close(): Promise<void> {
    await this.return();
  }
}

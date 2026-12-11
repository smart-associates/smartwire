// The byte reader of one session socket. Bytes arrive in 'data' events; the
// protocol code asks for exact byte counts. When nobody reads and more than
// HIGH_WATER bytes wait, the reader pauses the socket, so TCP holds the
// server back (backpressure of a stream that the caller does not read).

import type { Socket } from "node:net";
import { SmartWireError } from "./errors";

const HIGH_WATER = 1 << 20;

export class WireReader {
  private buf: Buffer = Buffer.alloc(0);
  private off = 0;
  private waiter: { n: number; resolve: () => void; reject: (e: Error) => void } | undefined;
  private failure: SmartWireError | undefined;
  private sock: Socket | undefined;
  private paused = false;
  private readonly onData = (chunk: Buffer): void => this.push(chunk);
  private readonly onEnd = (): void => this.fail(new SmartWireError("connection closed by the server", { sqlstate: "08006" }));
  private readonly onError = (e: Error): void =>
    this.fail(new SmartWireError(`connection lost: ${e.message}`, { sqlstate: "08006", cause: e }));
  /** Called on every read of a message; the drain watchdog uses it. */
  progress = 0;
  /** Called once, when the socket ends, closes or fails (or fail() runs). */
  onFailure: ((e: SmartWireError) => void) | undefined;

  attach(sock: Socket): void {
    this.sock = sock;
    sock.on("data", this.onData);
    sock.on("end", this.onEnd);
    sock.on("close", this.onEnd);
    sock.on("error", this.onError);
  }

  /** Stop reading this socket (before a TLS upgrade takes it over). */
  detach(): void {
    const s = this.sock;
    if (s === undefined) return;
    s.off("data", this.onData);
    s.off("end", this.onEnd);
    s.off("close", this.onEnd);
    s.off("error", this.onError);
    this.sock = undefined;
  }

  get available(): number {
    return this.buf.length - this.off;
  }

  get failed(): SmartWireError | undefined {
    return this.failure;
  }

  private push(chunk: Buffer): void {
    if (this.off === this.buf.length) {
      this.buf = chunk;
    } else {
      this.buf = Buffer.concat([this.buf.subarray(this.off), chunk]);
    }
    this.off = 0;
    const w = this.waiter;
    if (w !== undefined && this.available >= w.n) {
      this.waiter = undefined;
      w.resolve();
    } else if (w === undefined && this.available > HIGH_WATER && this.sock !== undefined && !this.paused) {
      this.paused = true;
      this.sock.pause();
    }
  }

  /** Fail the pending and every later read. */
  fail(e: SmartWireError): void {
    if (this.failure !== undefined) return;
    this.failure = e;
    const w = this.waiter;
    this.waiter = undefined;
    w?.reject(e);
    this.onFailure?.(e);
  }

  /** undefined when n bytes are here; else a promise that waits for them. */
  need(n: number): Promise<void> | undefined {
    if (this.available >= n) return undefined;
    if (this.failure !== undefined) return Promise.reject(this.failure);
    if (this.waiter !== undefined) return Promise.reject(new SmartWireError("internal error: two reads at one time"));
    if (this.paused && this.sock !== undefined) {
      this.paused = false;
      this.sock.resume();
    }
    return new Promise<void>((resolve, reject) => {
      this.waiter = { n, resolve, reject };
    });
  }

  /** Take n bytes that need() has made available. */
  take(n: number): Buffer {
    if (this.available < n) throw new SmartWireError("internal error: take past the received bytes");
    const b = this.buf.subarray(this.off, this.off + n);
    this.off += n;
    return b;
  }

  async read(n: number): Promise<Buffer> {
    const p = this.need(n);
    if (p !== undefined) await p;
    return this.take(n);
  }

  async byte(): Promise<number> {
    return (await this.read(1))[0];
  }

  async int32(): Promise<number> {
    return (await this.read(4)).readInt32BE(0);
  }
}

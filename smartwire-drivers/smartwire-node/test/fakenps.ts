// A fake NPS server for the offline tests. It speaks the server side of the
// handshake, the login and the simple-query protocol, and it records what
// the client sent, so a test can assert on the wire bytes.

import * as crypto from "node:crypto";
import * as net from "node:net";
import { Duplex } from "node:stream";
import * as tls from "node:tls";
import { WireReader } from "../src/wire";

// ---- server message builders ------------------------------------------------

/** A backend message: type, a 4-byte marker, int32 length, body. */
export function msg(type: string, body: Buffer = Buffer.alloc(0)): Buffer {
  const h = Buffer.alloc(9);
  h[0] = type.charCodeAt(0);
  h.writeInt32BE(body.length, 5);
  return Buffer.concat([h, body]);
}

export const Z = (): Buffer => msg("Z");
export const C = (tag: string): Buffer => msg("C", Buffer.from(tag + "\0", "utf8"));
export const E = (text: string): Buffer => msg("E", Buffer.from(text + "\0", "utf8"));
export const N = (text: string): Buffer => msg("N", Buffer.from("NOTICE:  " + text + "\0", "utf8"));

export interface FakeCol { name: string; oid: number; typmod?: number }

export function T(cols: FakeCol[]): Buffer {
  const parts: Buffer[] = [];
  const n = Buffer.alloc(2);
  n.writeInt16BE(cols.length);
  parts.push(n);
  for (const c of cols) {
    const f = Buffer.alloc(11);
    f.writeInt32BE(c.oid, 0);
    f.writeInt16BE(-1, 4);
    f.writeInt32BE(c.typmod ?? -1, 6);
    parts.push(Buffer.from(c.name + "\0", "utf8"), f);
  }
  return msg("T", Buffer.concat(parts));
}

/** A text row: null bitmap (MSB first), then int32 length (counts itself) + bytes. */
export function D(values: (string | Buffer | null)[]): Buffer {
  const bm = Buffer.alloc((values.length + 7) >> 3);
  const parts: Buffer[] = [bm];
  values.forEach((v, i) => {
    if (v === null) return;
    bm[i >> 3] |= 0x80 >> (i & 7);
    const b = Buffer.isBuffer(v) ? v : Buffer.from(v, "utf8");
    const l = Buffer.alloc(4);
    l.writeInt32BE(b.length + 4);
    parts.push(l, b);
  });
  return msg("D", Buffer.concat(parts));
}

/** One DBOS field: its type code, size, and the encoded value (or null). */
export interface DbosField { type: number; size: number; fixed: boolean; value: Buffer | null }

/**
 * Build an 'X' descriptor and one 'Y' tuple per row. Fixed fields go at
 * byte offsets after a 2-byte header and the null bitmap; varying fields
 * follow, each with an LE u16 length that counts itself, padded to even.
 */
export function dbos(types: { type: number; size: number; fixed: boolean }[], rows: (Buffer | null)[][]): Buffer {
  const nf = types.length;
  const bitmapBytes = Math.max(1, (nf + 7) >> 3);
  let off = 2 + bitmapBytes;
  const offsets: number[] = [];
  let vi = 0;
  for (const t of types) {
    if (t.fixed) {
      offsets.push(off);
      off += t.size;
    } else {
      offsets.push(vi++);
    }
  }
  const fixedSize = off;
  const hdr = Buffer.alloc(36 + 36 * nf);
  hdr.writeInt32BE(1, 4); // nulls allowed
  hdr.writeInt32BE(fixedSize, 24);
  hdr.writeInt32BE(nf, 32);
  types.forEach((t, i) => {
    const p = 36 + 36 * i;
    hdr.writeInt32BE(t.type, p);
    hdr.writeInt32BE(t.size, p + 4);
    hdr.writeInt32BE(offsets[i], p + 12);
    hdr.writeInt32BE(i, p + 16);
    hdr.writeInt32BE(t.fixed ? 1 : 0, p + 28);
  });
  const out: Buffer[] = [msg("X", hdr)];
  for (const row of rows) {
    const fixed = Buffer.alloc(fixedSize);
    const vars: Buffer[] = [];
    row.forEach((v, i) => {
      const t = types[i];
      if (v === null) {
        fixed[2 + (i >> 3)] |= 1 << (i & 7);
        if (!t.fixed) vars.push(Buffer.from([2, 0]));
        return;
      }
      if (t.fixed) v.copy(fixed, offsets[i]);
      else {
        const l = Buffer.alloc(2);
        l.writeUInt16LE(v.length + 2);
        const pad = (v.length + 2) % 2 ? Buffer.alloc(1) : Buffer.alloc(0);
        vars.push(l, v, pad);
      }
    });
    const rec = Buffer.concat([fixed, ...vars]);
    const len = Buffer.alloc(4);
    len.writeInt32BE(rec.length);
    out.push(msg("Y", Buffer.concat([len, rec])));
  }
  return Buffer.concat(out);
}

// ---- the server ---------------------------------------------------------------

export interface FakeOptions {
  /** Versions the server pushes back before it accepts (each one an 'M' + digit). */
  pushBack?: number[];
  /** 'N' (cleartext) or 'S' (TLS) for the security negotiation. */
  security?: "N" | "S";
  /** The TLS options of the server when security is 'S'. */
  tlsOptions?: tls.TlsOptions;
  /** The authentication code (0 OK, 3 plaintext, 5 MD5, 6 SHA-256, 2 Kerberos). */
  authCode?: number;
  /** The expected password (checked against the hash). */
  password?: string;
  /** Send BackendKeyData. Default true. */
  backendKey?: boolean;
  /** Keep each cancel socket open this long after the request (ms). */
  cancelHoldMs?: number;
  /**
   * Replace the authentication: it runs after CLIENT_DONE and writes the
   * 'R' frames itself, AUTH_OK included. Return false to end the session.
   */
  onAuth?: (r: WireReader, sock: net.Socket) => Promise<boolean>;
  /** Answer one query. Default: the bootstrap SETs and anything else get "SET VARIABLE". */
  onQuery?: (sql: string, s: FakeSession) => void | Promise<void>;
}

export interface FakeSession {
  sock: net.Socket;
  write(b: Buffer): void;
  /** True when the client closed its socket (end or reset). */
  closed: boolean;
  /** Each 'P' query in order. */
  queries: string[];
  /** The reader of the client bytes (the external-table channel reads it in onQuery). */
  reader: WireReader;
}

export class FakeNps {
  readonly server: net.Server;
  port = 0;
  /** What the client sent in the handshake, in order: [opcode, payload]. */
  readonly handshake: [number, Buffer][] = [];
  /** The password answer of the client. */
  authAnswer: Buffer | undefined;
  readonly sessions: FakeSession[] = [];
  /** Each cancel request: [pid, key]. */
  readonly cancels: [number, number][] = [];
  onCancel: (() => void) | undefined;
  /** The number of cancel sockets that the server has ended. */
  cancelsEnded = 0;
  readonly salt = Buffer.from([0x12, 0x34]);
  readonly pid = 4242;
  readonly key = 777;

  constructor(readonly opts: FakeOptions = {}) {
    this.server = net.createServer((sock) => {
      void this.serve(sock).catch(() => sock.destroy());
    });
  }

  async start(): Promise<this> {
    await new Promise<void>((r) => this.server.listen(0, "127.0.0.1", r));
    this.port = (this.server.address() as net.AddressInfo).port;
    return this;
  }

  async stop(): Promise<void> {
    for (const s of this.sessions) s.sock.destroy();
    await new Promise<void>((r) => this.server.close(() => r()));
  }

  private async serve(raw: net.Socket): Promise<void> {
    let sock: net.Socket = raw;
    let r = new WireReader();
    r.attach(sock);
    const first = await r.read(8);
    const len = first.readInt32BE(0);
    if (len === 16 && first.readInt32BE(4) === 80877102) {
      const k = await r.read(8);
      this.cancels.push([k.readInt32BE(0), k.readInt32BE(4)]);
      this.onCancel?.();
      if (this.opts.cancelHoldMs) await new Promise((r) => setTimeout(r, this.opts.cancelHoldMs));
      this.cancelsEnded++;
      sock.end();
      return;
    }
    // CLIENT_BEGIN: int16 1, int16 version.
    const push = [...(this.opts.pushBack ?? [])];
    this.handshake.push([first.readInt16BE(4), first.subarray(6)]);
    for (const v of push) {
      sock.write(Buffer.from([0x4d, 0x30 + v]));
      const m = await r.read(8);
      this.handshake.push([m.readInt16BE(4), m.subarray(6)]);
    }
    sock.write("N");
    const readFramed = async (): Promise<[number, Buffer]> => {
      const l = await r.int32();
      const body = Buffer.from(await r.read(l - 4));
      const item: [number, Buffer] = [body.readInt16BE(0), body.subarray(2)];
      this.handshake.push(item);
      return item;
    };
    await readFramed(); // DB
    sock.write("N");
    await readFramed(); // SSL_NEGOTIATE
    const security = this.opts.security ?? "N";
    sock.write(security);
    if (security === "S") {
      await readFramed(); // SSL_CONNECT
      // The ClientHello can come in the same chunk as SSL_CONNECT. Those
      // bytes are in the reader now, so TLS runs over a Duplex that gives
      // them first and then the rest of the socket.
      const rest = r.available > 0 ? Buffer.from(r.take(r.available)) : undefined;
      r.detach();
      const duplex = new Duplex({
        read() { /* data is pushed below */ },
        write(chunk: Buffer, _enc, cb) { raw.write(chunk, cb); },
        final(cb) { raw.end(); cb(); },
      });
      if (rest !== undefined) duplex.push(rest);
      raw.on("data", (c: Buffer) => duplex.push(c));
      raw.on("end", () => duplex.push(null));
      raw.on("close", () => duplex.destroy());
      const t = new tls.TLSSocket(duplex as unknown as net.Socket, { isServer: true, ...this.opts.tlsOptions });
      sock = t;
      r = new WireReader();
      r.attach(t);
      t.on("error", () => undefined);
    }
    for (;;) {
      const [op] = await readFramed();
      if (op === 1000) break; // CLIENT_DONE: no ack
      sock.write("N");
    }
    if (this.opts.onAuth !== undefined) {
      this.authRan = true;
      if (!(await this.opts.onAuth(r, sock))) return;
      this.sendReady(sock);
      await this.session(sock, r);
      return;
    }
    const code = this.opts.authCode ?? 5;
    const auth = Buffer.alloc(5);
    auth[0] = 0x52;
    auth.writeInt32BE(code, 1);
    sock.write(auth);
    if (code === 5 || code === 6) sock.write(this.salt);
    if (code === 3 || code === 5 || code === 6) {
      const l = await r.int32();
      this.authAnswer = Buffer.from(await r.read(l - 4));
      const want = this.expectedAnswer(code);
      if (this.opts.password !== undefined && !this.authAnswer.equals(want)) {
        sock.write(Buffer.concat([Buffer.from("E"), Buffer.from("password authentication failed for user 'x'\0")]));
        sock.end();
        return;
      }
    }
    if (code === 2) {
      // The client must refuse; wait for its close.
      await r.read(1).catch(() => undefined);
      return;
    }
    // AUTH_OK, BackendKeyData, ReadyForQuery (the shape the client reads).
    sock.write(Buffer.from([0x52, 0, 0, 0, 0]));
    this.sendReady(sock);
    await this.session(sock, r);
  }

  /** True when onAuth ran. */
  authRan = false;

  private sendReady(sock: net.Socket): void {
    const parts: Buffer[] = [];
    if (this.opts.backendKey ?? true) {
      const k = Buffer.alloc(17);
      k[0] = 0x4b;
      k.writeInt32BE(8, 5);
      k.writeInt32BE(this.pid, 9);
      k.writeInt32BE(this.key, 13);
      parts.push(k);
    }
    parts.push(Buffer.from([0x5a, 0, 0, 0, 0, 0, 0, 0, 0]));
    sock.write(Buffer.concat(parts));
  }

  private async session(sock: net.Socket, r: WireReader): Promise<void> {
    const session: FakeSession = { sock, write: (b) => sock.write(b), closed: false, queries: [], reader: r };
    const markClosed = (): void => { session.closed = true; };
    sock.on("end", markClosed);
    sock.on("close", markClosed);
    this.sessions.push(session);
    for (;;) {
      let head: Buffer;
      try {
        head = await r.read(5);
      } catch {
        return;
      }
      if (head[0] !== 0x50) throw new Error(`fake: unexpected client message ${head[0]}`);
      const bytes: number[] = [];
      for (;;) {
        const b = await r.byte();
        if (b === 0) break;
        bytes.push(b);
      }
      const sql = Buffer.from(bytes).toString("utf8");
      session.queries.push(sql);
      if (this.opts.onQuery !== undefined && !/^(set (nz_encoding|DateStyle)|SET CLIENT_VERSION )/.test(sql)) await this.opts.onQuery(sql, session);
      else sock.write(Buffer.concat([C("SET VARIABLE"), Z()]));
    }
  }

  expectedAnswer(code: number): Buffer {
    const pw = Buffer.from(this.opts.password ?? "", "utf8");
    if (code === 3) return Buffer.concat([pw, Buffer.from([0])]);
    const d = crypto.createHash(code === 5 ? "md5" : "sha256").update(Buffer.concat([this.salt, pw])).digest("base64").replace(/=+$/, "");
    return Buffer.concat([Buffer.from(d), Buffer.from([0])]);
  }

  /** The handshake payload of one opcode. */
  sent(op: number): Buffer[] {
    return this.handshake.filter(([o]) => o === op).map(([, b]) => b);
  }
}

/** Options to reach a fake server. */
export function target(f: FakeNps): { host: string; port: number; database: string; user: string; password: string } {
  return { host: "127.0.0.1", port: f.port, database: "TESTDB", user: "tester", password: f.opts.password ?? "pw" };
}

/** Wait until cond() is true (at most ms). */
export async function until(cond: () => boolean, ms = 3000): Promise<void> {
  const end = Date.now() + ms;
  while (!cond()) {
    if (Date.now() > end) throw new Error("condition not met in time");
    await new Promise((r) => setTimeout(r, 5));
  }
}

/**
 * The answer of the catalog reads that a name fold needs (contract section
 * 5.1): the version query and the identifier_case query. undefined for any
 * other SQL.
 */
export function catalogReads(sql: string, identifierCase = "UPPERCASE", version = "Release 11.2.1.10 [Build 300]"): Buffer | undefined {
  if (sql === "SELECT version() AS version") return Buffer.concat([T([{ name: "VERSION", oid: 1043 }]), D([version]), C("SELECT 1"), Z()]);
  if (sql === "SELECT identifier_case") return Buffer.concat([T([{ name: "IDENTIFIER_CASE", oid: 1043 }]), D([identifierCase]), C("SELECT 1"), Z()]);
  return undefined;
}

// One NPS connection: the handshake, the login, the simple-query protocol,
// transactions, cancel and drain. The behaviour copies smartwire-python-async.

import * as crypto from "node:crypto";
import * as fs from "node:fs";
import * as net from "node:net";
import * as path from "node:path";
import { promisify } from "node:util";
import * as tls from "node:tls";
import { executeBatch } from "./batch";
import { Catalog } from "./catalog";
import { parseCharVarcharEncoding, parseJsonEncoding } from "./charenc";
import { DbosDescriptor, parseDataRow, parseRowDescription } from "./decode";
import { CommitOutcomeUnknownError, SmartWireError, TransactionRolledBackError } from "./errors";
import { checkExtOptions, ExtStatement, extHooks, guardPath, MAX_EXT_NAME, type ExtOptions, type LoadExpect, type LoadFile, type Sink } from "./exttab";
import { kerberosError, kerberosLoader, servicePrincipal, stripGss, wrapGss, type GssClient, type KerberosModule } from "./kerberos";
import { resolveSettings, settingStatements } from "./session";
import {
  changesSession, endsTransaction, firstKeyword, renderParams, setsDatestyle, statementCount, txEndStatements,
} from "./sql";
import { checkTlsOptions, forwardSecret, tlsConnectOptions, tlsError, type TlsChoice } from "./tlsopts";
import type {
  BatchOptions, BatchResult, CharVarcharEncoding, Column, ConnectOptions, JsonEncoding, Logger, QueryOptions, Result, RowMode, StreamOptions, Value,
} from "./types";
import { WireReader } from "./wire";
import { objectKeys, toObject } from "./rows";
import { RowStream, type RowSink } from "./stream";

// HSV2 handshake opcodes.
const HSV2_CLIENT_BEGIN = 1;
const HSV2_DB = 2;
const HSV2_USER = 3;
const HSV2_REMOTE_PID = 6;
const HSV2_CLIENT_TYPE = 8;
const HSV2_PROTOCOL = 9;
const HSV2_SSL_NEGOTIATE = 11;
const HSV2_SSL_CONNECT = 12;
const HSV2_64BIT_VARLENA = 17;
const HSV2_CLIENT_DONE = 1000;
const CP_VERSION_5 = 5;
// The driver announces ODBC (2): NPS treats it as a trusted client on every
// generation, and NPS 7.2 can abort a session of a client type it knows.
const CLIENT_TYPE_ODBC = 2;

const AUTH_OK = 0;
const AUTH_KRB5 = 2;
const AUTH_PASSWORD = 3;
const AUTH_CRYPT = 4;
const AUTH_MD5 = 5;
const AUTH_SHA256 = 6;
const AUTH_GSS = 7;
const AUTH_GSS_CONTINUE = 8;
/** The longest Kerberos field that the driver reads from the server. */
const MAX_KRB_FIELD = 1 << 20;

const CANCEL_REQUEST_CODE = 80877102;
/**
 * The deadlines of a cancel (seconds). cancel: the connect, the write and
 * the EOF read of a cancel socket. drain: the cancel and the read of the
 * answer to its 'Z'. Tests make them short.
 */
export const timing = {
  cancel: 5,
  drain: 10,
  // The bounds of a held cancel (session-settings.md 9.10.1, #1071).
  /** A probe: no byte from the server within this many ms sends the held cancel. */
  probeMs: 5,
  /** The held cancel goes out after this many bytes read with no 'Z'. */
  holdBytes: 8 << 20,
  /** The held cancel goes out after this many ms of reading with no 'Z'. */
  holdReadMs: 1000,
  /** The held cancel goes out after this many ms of wall-clock time. */
  holdCapMs: 30_000,
  /** The wait for the late 'E' of a cancel that crossed a complete answer. */
  lateErrorMs: 500,
};
const HS_ERROR_SECONDS = 5;
const HS_ERROR_MAX = 1024;
const MAX_MESSAGE = 1 << 30;
const MAX_NOTICES = 100;
const MAX_NOTICE_CHARS = 1 << 20;

// The external-table data channel (REMOTESOURCE 'odbc').
const EXTAB_DATA = 1;
const EXTAB_ERROR = 2;
const EXTAB_DONE = 3;
/**
 * #292: the answer of the client to a load that it cannot finish. NPS reads
 * exactly 8 bytes after the int32 status, whatever the int16 lengths say.
 * The server answers with 'x', 'e', 'E' and 'Z', and the session stays
 * usable. The server never shows the two strings; the local reason stays
 * in the local error, so a false server cannot probe the client files.
 */
const EXTAB_ERROR_FRAME = Buffer.from([0, 0, 0, 2, 0, 2, 0x45, 0x52, 0, 2, 0x4f, 0x52]);
const LOG_SUFFIX: Record<number, string> = { 1: ".nzlog", 2: ".nzbad", 3: ".nzstats" };
const fsOpen = promisify(fs.open);
const fsRead = promisify(fs.read);
/** A wait on a local file ended because the statement stopped. */
const STOPPED = Symbol("stopped");

const ABORT_STATE = "*ABORT STATE*";
const TX_ABORTED = "the transaction is aborted because an earlier statement failed; roll back " +
  "(rollback() or ROLLBACK) before the next statement";
const TX_ROLLED_BACK = "the transaction was rolled back, not committed: a statement in it failed";
const DATESTYLE_REFUSED = "SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP text in the ISO style " +
  "only, and another DateStyle makes it decode dates wrongly; nothing was sent. Format a date in SQL with TO_CHAR.";
const FS_NEEDS_TLS = "requireForwardSecrecy needs a TLS session, but the server declined TLS (or the security " +
  "level allows cleartext); the connection was closed before authentication.";

/** The internal result: rows are arrays in column order. */
interface RawResult {
  columns: Column[];
  rows: Value[][];
  rowCount: number;
  command: string;
  notices: string[];
}

function newRaw(): RawResult {
  return { columns: [], rows: [], rowCount: -1, command: "", notices: [] };
}

function addNotices(keep: string[], text: string): void {
  keep.push(text.length > MAX_NOTICE_CHARS ? text.slice(0, MAX_NOTICE_CHARS - 20) + " [notice truncated]" : text);
  if (keep.length > MAX_NOTICES) keep.splice(0, keep.length - MAX_NOTICES);
  let total = keep.reduce((a, t) => a + t.length, 0);
  while (total > MAX_NOTICE_CHARS) total -= (keep.shift() as string).length;
}

function noticeText(body: Buffer): string {
  const z = body.indexOf(0);
  let text = body.toString("utf8", 0, z < 0 ? body.length : z);
  if (text.startsWith("NOTICE:")) text = text.slice("NOTICE:".length);
  return text.trim();
}

/** The client version that the driver announces (owner decision, #1024). */
const CLIENT_VERSION_SQL = "SET CLIENT_VERSION = 'Release 12.0.5.0'";

export const defaultLogger: Logger = {
  warn(message: string): void {
    process.emitWarning(message, "SmartWireWarning");
  },
};

/** Why the driver cancels the running statement. */
type CancelReason = "timeout" | "abort" | "user" | "close";

/** The state of one statement on the wire (one simple query). */
interface Run {
  cancelReason: CancelReason | undefined;
  cancelling: Promise<void> | undefined;
  done: boolean;
  /** Cancel requests that really went out for this statement. */
  sent: number;
  /** True while a cancel send of this statement runs (one at a time). */
  sending: boolean;
  /** True while the cancel waits for the reader (9.10.1). */
  held: boolean;
  /** True when a close of the socket sent the held cancel itself. */
  flushed: boolean;
  timeoutMs: number;
  abortReason?: unknown;
  /** Called once when a cancel starts (a wait on a local file stops then). */
  wake?: () => void;
}

/** Errors that mean the link to the server is lost. */
/** The 22021 text of a value that does not decode, with the column number and name. */
function columnText(columns: Column[], e: { col: number; text: string }): string {
  const name = columns[e.col]?.name;
  return `column ${e.col + 1}${name !== undefined ? ` (${name})` : ""}: ${e.text}`;
}

function linkLost(e: unknown): boolean {
  return e instanceof SmartWireError && e.sqlstate === "08006";
}

export class Connection {
  readonly host: string;
  readonly port: number;
  readonly database: string;
  readonly user: string;
  /** The notices of the last call, at most 100. */
  notices: string[] = [];
  /** Cancel requests that the driver really sent. */
  cancelsSent = 0;

  private sock: net.Socket;
  private readonly reader = new WireReader();
  private log: Logger;
  private enc: CharVarcharEncoding = "latin9";
  private jsonEnc: JsonEncoding = "auto";
  private rowMode: RowMode = "object";
  private drainTimeoutMs = 60_000;
  private defaultTimeoutMs = 0;
  private varlena64 = false;
  private tls = false;
  private cancelTlsWarned = false;
  private backendKey: [number, number] | undefined;
  private peer: { address: string; port: number } | undefined;
  private closed = false;
  private inStep = true;
  /** Why an idle connection closed, for the error of the next call. */
  private lostReason: string | undefined;
  /** True when the SQL of the current call has gone to the socket. */
  private querySent = false;
  private busy = false;
  private ownDatestyle = false;
  private inTx = false;
  private txFailed = false;
  /** True inside transaction(): only the end of the block may commit or roll back. */
  private txBlock = false;
  private txEndTags = { COMMIT: 0, ROLLBACK: 0 };
  private commitIgnored = false;
  private execSeq = 0;
  private run: Run | undefined;
  private sink: RowSink | undefined;
  /** The background drain of a stream that its caller dropped. */
  private recovery: Promise<void> | undefined;
  private pendingCancels = new Set<Promise<boolean>>();
  private extOpts: ExtOptions = { localDataDir: undefined, unloadOverwrite: false, unloadTimestamp: false };
  /** The external-table file state of the running statement. */
  private ext: ExtStatement | undefined;
  /** The guard of a load statement of the bulk load (expectLoad); undefined at every other time. */
  private loadExpect: LoadExpect | undefined;
  /** #292: the guard of a failed load. */
  private loadGuard: { timers: NodeJS.Timeout[]; fired: boolean; sent: number } | undefined;
  /** True when a statement of the caller can have changed the session (see changesSession). */
  private dirty = false;
  /** @internal The pool raises it at each release: a stream of an old lease refuses. */
  leaseEpoch = 0;
  /** True while an external-table load sends its file: a cancel goes out at once. */
  private extLoading = false;
  /**
   * #1071: the number of next statements that look for the late answer of
   * a cancel ('E' and 'Z' after the 'Z' of a complete answer).
   */
  private lateWatch = 0;

  /** @internal Use connect(). */
  constructor(sock: net.Socket, opts: { host: string; port: number; database: string; user: string; log: Logger }) {
    this.sock = sock;
    this.host = opts.host;
    this.port = opts.port;
    this.database = opts.database;
    this.user = opts.user;
    this.log = opts.log;
    this.reader.onFailure = (e) => this.lostWhileIdle(e);
    this.reader.attach(sock);
    if (sock.remoteAddress !== undefined && sock.remotePort !== undefined) {
      // The cancel dials the CONNECTED peer address, never a new DNS lookup.
      this.peer = { address: sock.remoteAddress, port: sock.remotePort };
    }
  }

  /** True while a transaction is open on the server. */
  get inTransaction(): boolean {
    return this.inTx;
  }

  /** True when a statement of the open transaction failed: only ROLLBACK can run. */
  get transactionFailed(): boolean {
    return this.txFailed;
  }

  /** True after close() or after the driver closed a broken connection. */
  get isClosed(): boolean {
    return this.closed;
  }

  /**
   * True when a statement on this connection can have changed the session:
   * SET, ALTER SESSION, CALL, EXEC, CREATE TEMP TABLE, SELECT ... INTO TEMP,
   * or any statement that the driver does not know. A Pool closes such a
   * connection at release() and never gives it to another user.
   */
  get sessionDirty(): boolean {
    return this.dirty;
  }

  /**
   * Tell the pool that the session is changed, for a change that the
   * driver cannot see (a procedure called inside a SELECT).
   */
  markSessionDirty(): void {
    this.dirty = true;
  }

  /** True while a statement or a stream runs. */
  get isBusy(): boolean {
    return this.busy;
  }

  // ---- transport ------------------------------------------------------------------

  private write(b: Buffer): void {
    if (this.closed) throw new SmartWireError("connection closed", { sqlstate: "08006" });
    this.sock.write(b);
  }

  /** A handshake message: int32 length (counts itself) and the payload. */
  private sendFramed(payload: Buffer): void {
    const head = Buffer.alloc(4);
    head.writeInt32BE(payload.length + 4, 0);
    this.write(Buffer.concat([head, payload]));
  }

  /**
   * The stream is out of step (or the session is over). Close the socket,
   * so that no later call reads the rest of an answer as its own.
   */
  private abandon(peerClosed = false): void {
    if (!this.inStep && !this.closed) {
      if (peerClosed) {
        this.log.warn(`smartwire: the server closed the connection to ${this.host} during a query; the connection is closed`);
      } else {
        // NPS 7.2 aborts the backend and restarts the system when a client
        // closes its socket while a query runs. Say so in the log.
        this.log.warn(`smartwire: closing the connection to ${this.host} while a query still runs (NPS 7.2 restarts in this case)`);
      }
    }
    this.closed = true;
    this.inTx = this.txFailed = false;
    this.reader.fail(new SmartWireError("connection closed", { sqlstate: "08006" }));
    this.sock.destroy();
  }

  /**
   * The socket ended, closed or failed. While a statement runs, its reader
   * gets the error and closes the connection. With nothing running, nobody
   * reads: mark the connection closed here, so that isClosed is true and a
   * pool never hands out a dead connection.
   */
  private lostWhileIdle(e: SmartWireError): void {
    if (this.closed || this.busy) return;
    this.closed = true;
    this.lostReason = e.message;
    this.inTx = this.txFailed = false;
    this.sock.destroy();
  }

  private malformed(msg: string): never {
    this.abandon();
    throw new SmartWireError(`malformed server message: ${msg}; the connection is closed`, { sqlstate: "08006" });
  }

  private async readBody(): Promise<Buffer> {
    const n = await this.reader.int32();
    if (n < 0 || n > MAX_MESSAGE) this.malformed(`message length ${n}`);
    return this.reader.read(n);
  }

  /**
   * The text after a handshake or login 'E'. NPS sends it in three forms:
   * bare text up to a NUL; a 4-byte marker (0 or -1), an int32 length and
   * the text; or an int32 length and the text. Text never starts with 0x00
   * or 0xFF, and a length always starts with 0x00, so the first byte
   * decides. One deadline bounds the whole read.
   */
  private async readErrorBody(): Promise<string> {
    const text: number[] = [];
    let problem = "";
    const work = (async () => {
      const first = await this.reader.byte();
      if (first !== 0x00 && first !== 0xff) {
        text.push(first);
        while (text.length < HS_ERROR_MAX) {
          const b = await this.reader.byte();
          if (b === 0) return;
          text.push(b);
        }
        return;
      }
      const rest = await this.reader.read(3);
      let length = Buffer.from([first, ...rest]).readInt32BE(0);
      if (length === 0 || length === -1) length = await this.reader.int32();
      if (length < 0 || length > 1 << 20) throw new SmartWireError("the error message length is out of range");
      const want = Math.min(length, HS_ERROR_MAX);
      for (const b of await this.reader.read(want)) text.push(b);
    })();
    let timer: NodeJS.Timeout | undefined;
    try {
      await Promise.race([work, new Promise<void>((_r, rej) => {
        timer = setTimeout(() => rej(new SmartWireError(`the server sent no more within ${HS_ERROR_SECONDS} s`)), HS_ERROR_SECONDS * 1000);
      })]);
    } catch (e) {
      // A close inside or after the text keeps what came.
      if (!linkLost(e)) problem = ` (${(e as Error).message})`;
    } finally {
      clearTimeout(timer);
    }
    work.catch(() => undefined);
    const raw = Buffer.from(text);
    const z = raw.indexOf(0);
    let why = raw.toString("utf8", 0, z < 0 ? raw.length : z).trim();
    why = why.split(/\r?\n/)[0]?.trim() ?? "";
    return (why || "the server gave no reason") + problem;
  }

  private async expectN(step: string): Promise<void> {
    const r = await this.reader.byte();
    if (r === 0x45) throw new SmartWireError(`${step}: authentication failed: ${await this.readErrorBody()} (frame 'E')`);
    if (r !== 0x4e) throw new SmartWireError(`${step}: expected 'N' got 0x${r.toString(16).padStart(2, "0")}`);
  }

  // ---- login -----------------------------------------------------------------------

  /** @internal The handshake, the TLS upgrade, the authentication and the bootstrap. */
  async login(o: {
    password: string | undefined; securityLevel: number; tls: TlsChoice; requireForwardSecrecy: boolean;
    kerberos?: KerberosModule;
  }): Promise<void> {
    const i16 = (...v: number[]): Buffer => {
      const b = Buffer.alloc(2 * v.length);
      v.forEach((x, k) => b.writeInt16BE(x, 2 * k));
      return b;
    };
    const i16i32 = (a: number, b: number): Buffer => {
      const buf = Buffer.alloc(6);
      buf.writeInt16BE(a, 0);
      buf.writeInt32BE(b, 2);
      return buf;
    };
    const str = (op: number, s: string): Buffer => Buffer.concat([i16(op), Buffer.from(s, "utf8"), Buffer.from([0])]);

    // 1. Version negotiation: propose 6, walk down on 'M' + an ASCII digit.
    let version = 6;
    this.sendFramed(i16(HSV2_CLIENT_BEGIN, version));
    for (;;) {
      const r = await this.reader.byte();
      if (r === 0x4e) break;
      if (r === 0x4d) {
        version = (await this.reader.byte()) - 0x30;
        if (version < 2 || version > 6) throw new SmartWireError(`version negotiation: protocol version ${version} offered`);
        this.sendFramed(i16(HSV2_CLIENT_BEGIN, version));
      } else if (r === 0x45) {
        throw new SmartWireError(`version negotiation: authentication failed: ${await this.readErrorBody()} (frame 'E')`);
      } else {
        throw new SmartWireError(`version negotiation: byte 0x${r.toString(16).padStart(2, "0")}`);
      }
    }

    // 2. The database.
    this.sendFramed(str(HSV2_DB, this.database));
    await this.expectN("send_database");

    // 3. The secure session. The answer byte arrives in CLEARTEXT, so an
    // on-path attacker can change 'S' to 'N': refuse 'N' whenever the
    // caller demanded TLS.
    this.sendFramed(i16i32(HSV2_SSL_NEGOTIATE, o.securityLevel));
    const sec = await this.reader.byte();
    if (sec === 0x4e) {
      if (o.securityLevel >= 3) {
        throw new SmartWireError("server (or an on-path attacker) refused TLS ('N') but securityLevel 3 requires a " +
          "secured session; refusing to continue in cleartext");
      }
      if (o.tls.explicit) {
        throw new SmartWireError("server (or an on-path attacker) refused TLS ('N') but sslVerify/sslRootCert requires " +
          "a checked TLS session; refusing to continue in cleartext");
      }
      if (o.requireForwardSecrecy) throw new SmartWireError(FS_NEEDS_TLS);
    } else if (sec === 0x53) {
      this.sendFramed(i16i32(HSV2_SSL_CONNECT, 0));
      await this.upgradeTls(o.tls, o.requireForwardSecrecy);
    } else if (sec === 0x45) {
      throw new SmartWireError(`secure_session: authentication failed: ${await this.readErrorBody()} ` +
        `(frame 'E', securityLevel ${o.securityLevel})`);
    } else {
      throw new SmartWireError(`secure_session: byte 0x${sec.toString(16).padStart(2, "0")} (securityLevel ${o.securityLevel})`);
    }

    // 4. The HSV2 handshake.
    this.sendFramed(str(HSV2_USER, this.user));
    await this.expectN("USER");
    this.sendFramed(i16(HSV2_PROTOCOL, 3, 5));
    await this.expectN("PROTOCOL");
    this.sendFramed(i16i32(HSV2_REMOTE_PID, process.pid));
    await this.expectN("REMOTE_PID");
    this.sendFramed(i16(HSV2_CLIENT_TYPE, CLIENT_TYPE_ODBC));
    await this.expectN("CLIENT_TYPE");
    if (version === CP_VERSION_5) {
      this.sendFramed(i16(HSV2_64BIT_VARLENA, 1));
      await this.expectN("64BIT_VARLENA");
      this.varlena64 = true; // the typmod header is 16
    }
    this.sendFramed(Buffer.concat([i16(HSV2_CLIENT_DONE), Buffer.from([0])])); // no ack

    // 5. Authentication: 'R' + int32 code.
    let t = await this.reader.byte();
    if (t === 0x4e) t = await this.reader.byte();
    if (t === 0x45) throw new SmartWireError(`auth: authentication failed: ${await this.readErrorBody()} (frame 'E')`);
    if (t !== 0x52) throw new SmartWireError(`auth: expected 'R' got 0x${t.toString(16).padStart(2, "0")}`);
    const code = await this.reader.int32();
    if (code === AUTH_KRB5 || code === AUTH_GSS) {
      if (o.kerberos === undefined) {
        // NPS sends the same code for a user name that does not exist.
        throw new SmartWireError(`the server asks for Kerberos login for user '${this.user}' (authentication code ${code}). ` +
          "NPS sends this code also when the user name does not exist: check the user name, or connect with " +
          "kerberos: true to use Kerberos");
      }
      if (code === AUTH_KRB5) await this.kerberosSendauth(o.kerberos);
      else await this.kerberosGss(o.kerberos);
    } else if (o.kerberos !== undefined) {
      // kerberos: true never falls back to another login. A bare AUTH_OK
      // proves nothing about the server (anybody can send it), and a
      // password code would send a password that the caller did not offer.
      if (code === AUTH_OK) {
        throw new SmartWireError("kerberos: true was requested but the server sent AUTH_OK with no Kerberos exchange; " +
          "the server is not authenticated, so the driver refuses to continue");
      }
      throw new SmartWireError(`kerberos: true was requested but the server offered authentication code ${code} for user ` +
        `'${this.user}', not Kerberos: this user is not Kerberos-mapped on this appliance. The driver sent no password`);
    } else if (code === AUTH_CRYPT) {
      // AUTH_REQ_CRYPT is Unix crypt(3): a weak hash with a 2-byte salt
      // that the server chooses. Refuse it: never send a password that way.
      throw new SmartWireError("the server asks for crypt password authentication (code 4), which the driver refuses: " +
        "crypt(3) is weak. Use MD5 or SHA-256 password authentication on the server, or Kerberos");
    } else if (code === AUTH_PASSWORD || code === AUTH_MD5 || code === AUTH_SHA256) {
      if (o.password === undefined || o.password === null) {
        throw new SmartWireError("the server asks for a password but no password was provided");
      }
      const pw = Buffer.from(o.password, "utf8");
      if (code === AUTH_PASSWORD) {
        this.sendFramed(Buffer.concat([pw, Buffer.from([0])]));
      } else {
        const salt = await this.reader.read(2);
        const digest = crypto.createHash(code === AUTH_MD5 ? "md5" : "sha256").update(Buffer.concat([salt, pw])).digest("base64");
        this.sendFramed(Buffer.concat([Buffer.from(digest.replace(/=+$/, ""), "ascii"), Buffer.from([0])]));
      }
    } else if (code !== AUTH_OK) {
      throw new SmartWireError(`unsupported authentication code ${code}`);
    }
    // The answer up to ReadyForQuery.
    for (;;) {
      const r = await this.reader.byte();
      if (r !== 0x52 && r !== 0x4e && r !== 0x45) await this.reader.read(8);
      if (r === 0x52) await this.reader.read(4);
      else if (r === 0x4b) {
        // BackendKeyData: int32 pid, int32 secret key, for the cancel request.
        const k = await this.reader.read(8);
        this.backendKey = [k.readInt32BE(0), k.readInt32BE(4)];
      } else if (r === 0x5a) break;
      else if (r === 0x45) throw new SmartWireError("authentication failed: " + (await this.readErrorBody()));
    }
  }

  // ---- Kerberos --------------------------------------------------------------------
  // Two length conventions. In the sendauth exchange each int32 length
  // counts only the bytes after it (writeLp, readLp). Every other message
  // on this socket, and the GSS tokens of code 7, use a length that counts
  // its own 4 bytes too (sendFramed). Do not mix them: one wrong length
  // makes the server wait for bytes that never come.

  private writeLp(payload: Buffer): void {
    const head = Buffer.alloc(4);
    head.writeInt32BE(payload.length, 0);
    this.write(Buffer.concat([head, payload]));
  }

  private async readLp(what: string): Promise<Buffer> {
    const n = await this.reader.int32();
    if (n < 0 || n > MAX_KRB_FIELD) throw new SmartWireError(`Kerberos: the ${what} length ${n} from the server is out of range`);
    return n ? Buffer.from(await this.reader.read(n)) : Buffer.alloc(0);
  }

  /** The first GSS token. Every local failure comes before the first byte goes out. */
  private async gssStart(mod: KerberosModule): Promise<[GssClient, Buffer]> {
    let client: GssClient;
    let first: Buffer;
    try {
      client = await mod.initializeClient(servicePrincipal(this.host), {
        flags: mod.GSS_C_MUTUAL_FLAG, mechOID: mod.GSS_MECH_OID_KRB5,
      });
      first = Buffer.from((await client.step("")) ?? "", "base64");
    } catch (e) {
      throw kerberosError("context initialisation", e);
    }
    // With mutual authentication the context must wait for the reply of
    // the server. Complete now means that the server is never checked.
    // (SSPI on Windows marks every step complete, so the check is POSIX only.)
    if (kerberosLoader.platform !== "win32" && client.contextComplete) {
      throw new SmartWireError("Kerberos: the security context completed with no reply from the server, so mutual " +
        "authentication is not in effect; the driver refuses to continue");
    }
    return [client, first];
  }

  /**
   * AUTH_REQ_KRB5 (code 2): the krb5_sendauth exchange. The same bytes as
   * smartwire-python-async and the C driver. The AP-REP of the server must
   * pass the GSSAPI check (mutual authentication): a false server can send
   * any blob with the tag 0x6f, but only the real one can make a valid AP-REP.
   */
  private async kerberosSendauth(mod: KerberosModule): Promise<void> {
    const [client, token] = await this.gssStart(mod);
    const apReq = stripGss(token);
    // Two separate fields, each with its NUL in the counted length.
    this.writeLp(Buffer.from("KRB5_SENDAUTH_V1.0\0", "ascii"));
    this.writeLp(Buffer.from("netezza\0", "ascii"));
    // ONE ack byte (0 = accepted) before the server reads the AP-REQ.
    const ack = await this.reader.byte();
    if (ack !== 0) {
      throw new SmartWireError(`Kerberos: the server refused the sendauth handshake (ack byte 0x${ack.toString(16).padStart(2, "0")}); ` +
        "Kerberos may be off for this database or user on the appliance");
    }
    this.writeLp(apReq);
    const status = await this.reader.int32();
    if (status !== 0) {
      throw new SmartWireError(`Kerberos: the appliance refused the AP-REQ (status ${status}): the ticket is for another ` +
        "service principal, or the keytab of the appliance does not match the KDC");
    }
    const apRep = await this.readLp("AP-REP");
    if (apRep.length === 0 || apRep[0] !== 0x6f) {
      const got = apRep.length ? `${apRep.length} bytes that start with 0x${apRep[0].toString(16).padStart(2, "0")}` : "0 bytes";
      throw new SmartWireError(`Kerberos: expected the AP-REP of the server (tag 0x6f), got ${got}; the server is not authenticated`);
    }
    try {
      await client.step(wrapGss(apRep).toString("base64"));
    } catch (e) {
      throw kerberosError("check of the server reply (AP-REP)", e);
    }
    if (!client.contextComplete) {
      throw new SmartWireError("Kerberos: the AP-REP did not complete mutual authentication; the server is not authenticated");
    }
    // The server sends 'R' + AUTH_OK next; the login loop reads it.
  }

  /**
   * AUTH_REQ_GSS (code 7): the GSS exchange. Tokens go in sendFramed
   * framing; a server token comes as 'R', int32 8 (continue), int32 length
   * (not counting itself) and the token. AUTH_OK counts only after the
   * client has checked at least one server token and the context is
   * complete: NPS 11.2 sends AUTH_OK with no AP-REP on this path, and the
   * driver refuses that (the server is not authenticated).
   */
  private async kerberosGss(mod: KerberosModule): Promise<void> {
    const [client, token] = await this.gssStart(mod);
    if (token.length === 0) throw new SmartWireError("Kerberos: GSSAPI gave no first token");
    this.sendFramed(token);
    let serverTokens = 0;
    let lastOut = token.length;
    for (;;) {
      const tag = await this.reader.byte();
      if (tag === 0x45) throw new SmartWireError(`GSS auth: authentication failed: ${await this.readErrorBody()} (frame 'E')`);
      if (tag !== 0x52) throw new SmartWireError(`GSS auth: expected 'R', got 0x${tag.toString(16).padStart(2, "0")}`);
      const code = await this.reader.int32();
      if (code === AUTH_OK) {
        // The context is complete only when GSSAPI has checked a server
        // token and gave no token back. SSPI on Windows sets
        // contextComplete after every step, so the "no output token" rule
        // is the check that holds on every platform.
        if (serverTokens === 0 || lastOut !== 0 || !client.contextComplete) {
          throw new SmartWireError("Kerberos: the server sent AUTH_OK before mutual authentication was complete (no " +
            "verified reply token from the server); the server is not authenticated, so the driver refuses to continue");
        }
        return;
      }
      if (code !== AUTH_GSS_CONTINUE) throw new SmartWireError(`GSS auth: unexpected authentication code ${code} (expected 8 or 0)`);
      const tokenIn = await this.readLp("GSS token");
      let out: Buffer;
      try {
        // The "kerberos" package gives null when GSSAPI has no token to send.
        out = Buffer.from((await client.step(tokenIn.toString("base64"))) ?? "", "base64");
      } catch (e) {
        throw kerberosError("check of the server token", e);
      }
      serverTokens++;
      lastOut = out.length;
      if (out.length) this.sendFramed(out);
    }
  }

  private async upgradeTls(choice: TlsChoice, requireFs: boolean): Promise<void> {
    if (this.reader.available > 0) this.malformed("bytes after 'S', before the TLS handshake");
    const raw = this.sock;
    this.reader.detach();
    const sock = await new Promise<tls.TLSSocket>((resolve, reject) => {
      const s = tls.connect(tlsConnectOptions(raw, this.host, choice, this.log));
      const fail = (e: Error): void => {
        s.destroy();
        raw.destroy();
        reject(tlsError(e as NodeJS.ErrnoException));
      };
      s.once("secureConnect", () => {
        s.off("error", fail);
        resolve(s);
      });
      s.once("error", fail);
    });
    this.sock = sock;
    this.reader.attach(sock);
    this.tls = true;
    const proto = sock.getProtocol();
    const cipher = sock.getCipher()?.name;
    if (!forwardSecret(proto, cipher)) {
      if (requireFs) {
        throw new SmartWireError(`TLS session without forward secrecy (${proto} ${cipher}) refused: requireForwardSecrecy ` +
          "is set; nothing of the login was sent");
      }
      this.log.warn(`smartwire: TLS session without forward secrecy (${proto} ${cipher}) to ${this.host}: a recorded ` +
        "session can be decrypted later with the server's RSA key; set requireForwardSecrecy to refuse such sessions");
    }
  }

  /**
   * @internal The session bootstrap and the session settings. Each
   * statement runs with the rest of the connectTimeout as its timeout, so a
   * statement that hangs ends through the cancel and the drain. A close in
   * a running statement restarts NPS 7.2.
   */
  async bootstrap(settings: ReturnType<typeof resolveSettings>, deadline: number, connectTimeout: number): Promise<void> {
    if (this.backendKey === undefined) {
      this.log.warn("smartwire: no BackendKeyData from the server, so connectTimeout cannot limit the session statements");
    }
    const run = async (sql: string): Promise<void> => {
      const left = deadline - Date.now();
      const late = (cause?: unknown): SmartWireError => new SmartWireError(`connect to ${this.host}:${this.port}: the session ` +
        `statements did not end within the connectTimeout of ${connectTimeout} ms`, { sqlstate: "08001", cause });
      if (left <= 0) throw late();
      try {
        await this.runCall(sql, undefined, { timeout: this.backendKey === undefined ? 0 : left });
      } catch (e) {
        if (e instanceof SmartWireError && e.sqlstate === "57014") throw late(e);
        throw e;
      }
    };
    // Owner decision (#1024): announce a current client version first. With
    // an older one, NPS 11.2 refuses JSON, JSONB and JSONPATH columns
    // ("Client does not support JSON datatype"). NPS 7.2 accepts the SET.
    await run(CLIENT_VERSION_SQL);
    await run("set nz_encoding to 'utf8'");
    this.ownDatestyle = true;
    try {
      await run("set DateStyle to 'ISO'");
    } finally {
      this.ownDatestyle = false;
    }
    for (const { setting, sql } of settingStatements(settings)) {
      try {
        await run(sql);
      } catch (e) {
        throw new SmartWireError(`session setting '${setting.row.name}' failed: ${(e as Error).message} ` +
          `(from ${setting.source})`, { sqlstate: (e as SmartWireError).sqlstate === "08001" ? "08001" : undefined, cause: e });
      }
      this.log.debug?.(`smartwire: session setting ${setting.row.name} = ${String(setting.checked)} (from ${setting.source})`);
    }
    const qt = settings.find((s) => s.row.name === "query_timeout");
    if (qt !== undefined) this.defaultTimeoutMs = Number(qt.checked) * 1000;
    // The session statements of the driver are the clean state of a session.
    this.dirty = false;
  }

  /** @internal */
  configure(o: { enc: CharVarcharEncoding; jsonEnc?: JsonEncoding; rowMode: RowMode; drainTimeoutMs: number; ext?: ExtOptions }): void {
    if (o.ext !== undefined) this.extOpts = o.ext;
    if (o.jsonEnc !== undefined) this.jsonEnc = o.jsonEnc;
    this.enc = o.enc;
    this.rowMode = o.rowMode;
    this.drainTimeoutMs = o.drainTimeoutMs;
  }

  // ---- public query API -------------------------------------------------------------

  /**
   * Run ONE statement and return its result. `params` fill the '?'
   * placeholders as safe literals. SQL text with more than one statement
   * throws; the server has run all of them (`error.results`). Use
   * queryAll() for multi-statement SQL.
   */
  async query<R = Record<string, Value>>(sql: string, params?: readonly unknown[], options?: QueryOptions): Promise<Result<R>> {
    const results = await this.queryAll<R>(sql, params, options);
    if (results.length > 1) {
      throw new SmartWireError(`the SQL text has ${results.length} statements and the server ran all of them; ` +
        "query() returns one result: use queryAll() for multi-statement SQL", { results: results as Result[] });
    }
    return results[0] ?? { columns: [], rows: [], rowCount: -1, command: "", notices: [] };
  }

  /**
   * Run SQL text with one or more statements. One result per statement, in
   * order. On a server error in statement k, `error.results` holds the
   * results before k; the server does not run the rest.
   */
  async queryAll<R = Record<string, Value>>(sql: string, params?: readonly unknown[], options: QueryOptions = {}): Promise<Result<R>[]> {
    const text = params === undefined ? sql : renderParams(sql, params);
    const mode = options.rowMode ?? this.rowMode;
    let raw: RawResult[];
    try {
      raw = await this.runCall(text, undefined, options);
    } catch (e) {
      // The results before the failed statement get the row mode of the call too.
      if (e instanceof SmartWireError && e.results.length) {
        try {
          e.results = (e.results as unknown as RawResult[]).map((r) => shape(r, mode));
        } catch {
          // Duplicate column names: keep the array rows; the error stays the error.
        }
      }
      throw e;
    }
    return raw.map((r) => shape<R>(r, mode));
  }

  /**
   * Run DDL or DML; return the affected-row count. For SQL text with
   * several statements it is the TOTAL of the INSERT, UPDATE and DELETE
   * statements.
   */
  async execute(sql: string, params?: readonly unknown[], options?: QueryOptions): Promise<number> {
    const results = await this.queryAll(sql, params, options);
    const dml = results.filter((r) => /^(INSERT|UPDATE|DELETE)\b/.test(r.command) && r.rowCount >= 0).map((r) => r.rowCount);
    if (dml.length) return dml.reduce((a, b) => a + b, 0);
    return results.length ? Math.max(results[results.length - 1].rowCount, 0) : 0;
  }

  /**
   * Run one statement once for each parameter set. Every set is rendered
   * before anything is sent, so a bad set fails the call before any I/O.
   * A batch of two or more INSERT, UPDATE or DELETE sets runs in ONE
   * transaction when none is open: a failed set rolls the whole batch back,
   * and the error names the set (`error.batchIndex`). Inside a transaction
   * of the caller, the batch stays in that transaction. A plain
   * `INSERT INTO t [(all columns)] VALUES (?, ..., ?)` batch of `bulkRows`
   * sets or more loads its rows through an external table from a temporary
   * file in a private directory (inside localDataDir when it is set).
   */
  executeBatch(sql: string, sets: readonly (readonly unknown[])[], options?: BatchOptions): Promise<BatchResult> {
    return executeBatch(this, sql, sets, options);
  }

  /**
   * @internal The name as NPS stores it, by the ONE name rule of the
   * driver (Catalog.resolveName, contract section 5.1): a plain name folds
   * to the identifier_case of the server, a quoted name keeps its case.
   * executeBatch and the bulk load use it, so that no code has a second fold.
   */
  resolveName(name: string): Promise<string> {
    return new Catalog(this).resolveName(name);
  }

  /**
   * @internal Before ONE load statement from the driver's own temporary
   * file (the bulk load and the external-table path of executeBatch): the
   * server may read only `file`, may write its log files only into the
   * directory of `file`, and may not unload. Any other request is refused,
   * and the statement fails after its 'Z'. endLoadExpect() ends it.
   */
  expectLoad(file: string): void {
    const canonical = guardPath(file);
    this.loadExpect = { file: canonical, dir: path.dirname(canonical), served: false, refused: undefined };
  }

  /** @internal End expectLoad(): served is true when the driver sent the whole file; refused is the first refusal. */
  endLoadExpect(): { served: boolean; refused: string | undefined } {
    const e = this.loadExpect;
    this.loadExpect = undefined;
    return { served: e?.served ?? false, refused: e?.refused };
  }

  /**
   * @internal The driver cannot trust what a statement of the open
   * transaction did (for example, a load that the server answered with
   * success, but that failed a check of the driver after the INSERT). Only
   * ROLLBACK can run after this, and commit() rolls back and throws, so the
   * rows of that statement are never committed.
   */
  failTransaction(): void {
    if (this.inTx) this.txFailed = true;
  }

  /** @internal What executeBatch needs. */
  batchEnv(): { localDataDir: string | undefined; log: Logger; closeNow(): void } {
    return { localDataDir: this.extOpts.localDataDir, log: this.log, closeNow: () => this.abandon() };
  }

  /**
   * Run ONE SELECT and give its rows as an async iterator, read from the
   * socket as the caller reads them. The driver holds at most two batches
   * of `fetchSize` rows; then it stops reading the socket, and TCP holds the
   * server back. A `break` out of the loop ends the stream: the driver
   * reads the rest of the answer to its end and drops it. It sends no
   * cancel request (a cancel of a streamed SELECT restarts NPS 7.2, and
   * inside a transaction it would abort the transaction). The socket never
   * closes in the middle of an answer while the server sends.
   */
  stream<R = Record<string, Value>>(sql: string, params?: readonly unknown[], options: StreamOptions = {}): RowStream<R> {
    const text = params === undefined ? sql : renderParams(sql, params);
    return new RowStream<R>(this, text, options, options.rowMode ?? this.rowMode);
  }

  /** Open a transaction. Throws when one is already open (sqlstate 25001). */
  async begin(): Promise<void> {
    this.refuseInBlock("begin()");
    if (this.inTx) {
      throw new SmartWireError("a transaction is already open: commit() or rollback() it first", { sqlstate: "25001" });
    }
    await this.queryAll("BEGIN");
    if (!this.inTx) throw new SmartWireError("BEGIN did not open a transaction");
  }

  /**
   * Commit the open transaction. If a statement in it failed, the driver
   * sends ROLLBACK and throws (sqlstate 40000): nothing reads as committed.
   * The server answers COMMIT with ROLLBACK: sqlstate 40000. The connection
   * is lost before the tag: CommitOutcomeUnknownError (08007).
   */
  async commit(): Promise<void> {
    this.refuseInBlock("commit()");
    if (this.closed) throw new SmartWireError("connection closed: commit() sent nothing", { sqlstate: "08006" });
    if (!this.inTx) return;
    if (this.txFailed) {
      await this.queryAll("ROLLBACK");
      throw new TransactionRolledBackError(TX_ROLLED_BACK, { sqlstate: "40000" });
    }
    const seq = this.execSeq;
    try {
      await this.queryAll("COMMIT");
    } catch (e) {
      if (e instanceof SmartWireError && (e.sqlstate === "40000" || e.sqlstate === "08007")) throw e;
      if (this.execSeq === seq) throw e; // COMMIT was not sent
      if (this.commitIgnored) throw new TransactionRolledBackError(TX_ROLLED_BACK + " (the server ignored COMMIT)", { sqlstate: "40000", cause: e });
      if (this.txEndTags.COMMIT) {
        this.log.warn(`smartwire: COMMIT was committed, then the answer failed: ${(e as Error).message}`);
        return;
      }
      if (this.closed) throw e;
      if (this.inTx) await this.queryAll("ROLLBACK");
      throw new TransactionRolledBackError("COMMIT failed, the transaction is rolled back: " + (e as Error).message, { sqlstate: "40000", cause: e });
    }
    if (this.inTx) throw new TransactionRolledBackError("COMMIT did not end the transaction", { sqlstate: "40000" });
  }

  /** Roll back the open transaction. With none open, do nothing. */
  async rollback(): Promise<void> {
    this.refuseInBlock("rollback()");
    if (!this.inTx) return;
    await this.queryAll("ROLLBACK");
  }

  /**
   * Inside transaction() only the end of the block may end the transaction.
   * An early commit would make the rest of the block a second transaction,
   * and an error after it could no longer undo the part that is committed.
   */
  private refuseInBlock(what: string): void {
    if (this.txBlock) {
      throw new SmartWireError(`${what} inside transaction(): the block commits or rolls back at its end`, { sqlstate: "25001" });
    }
  }

  /**
   * Run `fn` in a transaction: commit when it returns, roll back when it
   * throws. `fn` gets the connection (a pooled connection gives the lease
   * of the caller, never the raw connection). The block must start with no
   * open transaction: NPS has no savepoints, so a nested call, or a call
   * while a transaction is open, throws sqlstate 25001 and sends nothing.
   * Inside the block, begin(), commit(), rollback() and COMMIT or ROLLBACK
   * in SQL text throw. A block that swallowed a failed statement does not
   * commit: the end of the block throws TransactionRolledBackError (sqlstate
   * 40000). A failed ROLLBACK after an error is a warning; the error of
   * the block is the one that the caller gets.
   */
  async transaction<T>(fn: (conn: Connection) => Promise<T>, handle: Connection = this): Promise<T> {
    if (typeof fn !== "function") throw new SmartWireError("transaction() needs an async function; nothing was sent");
    if (this.txBlock) {
      throw new SmartWireError("nested transaction(): NPS has no savepoints, so a block cannot hold another block", { sqlstate: "25001" });
    }
    if (this.inTx) {
      throw new SmartWireError("transaction(): a transaction is already open; commit() or rollback() it before the block", { sqlstate: "25001" });
    }
    await this.begin();
    this.txBlock = true;
    let value: T;
    try {
      value = await fn(handle);
    } catch (e) {
      this.txBlock = false;
      if (this.inTx && !this.closed) {
        try {
          await this.rollback();
        } catch (re) {
          this.log.warn(`smartwire: ROLLBACK after a failed transaction block failed: ${(re as Error).message}`);
        }
      }
      throw e;
    }
    this.txBlock = false;
    // commit() rolls a failed transaction back and throws: never a false success.
    await this.commit();
    return value;
  }

  /**
   * Cancel the running statement. The driver sends the cancel request
   * when the answer is not complete in its buffers (a cancel after the
   * complete answer would abort an open transaction). The call of that
   * statement then fails with sqlstate 57014 after the driver has read its
   * answer to the end; a statement whose answer was complete ends well.
   * With nothing running, do nothing.
   */
  async cancel(): Promise<void> {
    const run = this.run;
    if (run === undefined || run.done) return;
    this.requestCancel(run, "user");
    await run.cancelling;
  }

  /**
   * Close the connection. If a statement still runs, the driver sends the
   * cancel request and reads its answer to the end first (at most about
   * 10 s): NPS 7.2 restarts when a socket closes in the middle of a query (Issue #188).
   */
  async close(): Promise<void> {
    if (this.closed) return;
    const run = this.run;
    if (run !== undefined && !run.done) {
      this.requestCancel(run, "close");
      this.sink?.release();
      await this.waitIdle();
    }
    if (this.recovery !== undefined) await this.recovery.catch(() => undefined);
    await this.waitCancels();
    if (this.closed) return;
    this.closed = true;
    this.inTx = this.txFailed = false;
    const sock = this.sock;
    await new Promise<void>((resolve) => {
      const t = setTimeout(() => { sock.destroy(); resolve(); }, 2000);
      sock.once("close", () => { clearTimeout(t); resolve(); });
      sock.end();
    });
  }

  // ---- the call machinery ---------------------------------------------------------

  private idleWaiters: (() => void)[] = [];

  private waitIdle(): Promise<void> {
    if (!this.busy) return Promise.resolve();
    return new Promise((resolve) => this.idleWaiters.push(resolve));
  }

  private setIdle(): void {
    this.busy = false;
    this.run = undefined;
    this.sink = undefined;
    const w = this.idleWaiters;
    this.idleWaiters = [];
    for (const f of w) f();
  }

  /** The checks before a statement is sent. */
  private checkCanRun(sql: string): void {
    if (this.closed) {
      this.notices = [];
      const why = this.lostReason !== undefined ? ` (${this.lostReason}, while the connection was idle)` : "";
      throw new SmartWireError("connection closed" + why, { sqlstate: "08006" });
    }
    if (this.busy) {
      // One answer is in flight. Refuse before the write.
      if (this.sink !== undefined) {
        throw new SmartWireError("connection busy: a stream is open on this connection; read it to its end or " +
          "break out of its loop first");
      }
      throw new SmartWireError("connection busy: another call runs a statement on this connection; await it, or " +
        "use a Pool");
    }
    this.notices = [];
    if (!sql || !sql.trim()) throw new SmartWireError("empty SQL: the statement text is empty or blank; nothing was sent");
    if (sql.includes("\0")) throw new SmartWireError("the SQL text contains a NUL character, which would cut the query on the wire; nothing was sent");
    if (!this.ownDatestyle && setsDatestyle(sql)) throw new SmartWireError(DATESTYLE_REFUSED);
  }

  /** @internal One call: the checks, the run, the timeout and the cancel. */
  async runCall(sql: string, sink: RowSink | undefined, options: QueryOptions): Promise<RawResult[]> {
    if (this.recovery !== undefined) await this.recovery.catch(() => undefined);
    const timeoutMs = options.timeout ?? this.defaultTimeoutMs;
    if (typeof timeoutMs !== "number" || !Number.isFinite(timeoutMs) || timeoutMs < 0) {
      throw new SmartWireError("timeout must be a number of milliseconds, 0 or more");
    }
    this.checkCanRun(sql);
    if (timeoutMs > 0 && this.backendKey === undefined) {
      throw new SmartWireError("a query timeout is set but the server sent no cancel key, so the driver cannot enforce it; nothing was sent");
    }
    const signal = options.signal;
    if (signal?.aborted) throw new SmartWireError("the statement was cancelled before it was sent", { sqlstate: "57014", cause: signal.reason });
    this.busy = true;
    const run: Run = {
      cancelReason: undefined, cancelling: undefined, done: false, sent: 0, sending: false, held: false, flushed: false, timeoutMs,
    };
    this.run = run;
    this.sink = sink;
    let timer: NodeJS.Timeout | undefined;
    const onAbort = (): void => {
      run.abortReason = signal?.reason;
      this.requestCancel(run, "abort");
    };
    if (timeoutMs > 0 && sink === undefined) timer = setTimeout(() => this.requestCancel(run, "timeout"), timeoutMs);
    signal?.addEventListener("abort", onAbort, { once: true });
    if (sink !== undefined) sink.attach(run, (reason) => this.requestCancel(run, reason), timeoutMs);
    const watched = this.lateWatch;
    try {
      const out = await this.exec(sql, sink);
      await this.lateCancelError(run);
      return out;
    } catch (e) {
      throw this.cancelError(run, e);
    } finally {
      run.done = true;
      clearTimeout(timer);
      signal?.removeEventListener("abort", onAbort);
      // The end of every call waits until every cancel send has read its
      // EOF, so a late cancel cannot reach the next statement.
      await this.waitCancels();
      // A statement that sent no cancel uses up one turn of the late watch.
      if (this.lateWatch > 0 && this.lateWatch === watched) this.lateWatch--;
      this.setIdle();
    }
  }

  private cancelError(run: Run, e: unknown): unknown {
    const reason = run.cancelReason;
    if (reason === undefined || !(e instanceof SmartWireError)) return e;
    if (e.sqlstate !== undefined && e.sqlstate !== "08006") return e; // a driver error of its own (25P02, 40000, ...)
    const closed = this.closed ? "; the connection is closed" : "";
    if (reason === "timeout") {
      const t = run.timeoutMs;
      return new SmartWireError(`query timeout: the statement did not end within ${t} ms; the driver cancelled it${closed}`,
        { sqlstate: "57014", results: e.results, cause: e });
    }
    return new SmartWireError(`the statement was cancelled (${reason})${closed}`,
      { sqlstate: "57014", results: e.results, cause: reason === "abort" ? run.abortReason ?? e : e });
  }

  /**
   * Cancel and drain (session-settings.md 9.10 and 9.10.1).
   * 1. Hold the cancel while the reader takes bytes that are already here:
   *    a cancel that reaches NPS after the 'Z', in a transaction, aborts
   *    that transaction (#1071). The 'Z' makes the held cancel void.
   * 2. Send the cancel request. Only a request that really went out starts
   *    the drain deadline.
   * 3. At half the deadline, send the cancel once more (a cancel can be lost).
   * 4. Close only at the full deadline: a close in the middle of a query
   *    restarts NPS 7.2.
   */
  private requestCancel(run: Run, reason: CancelReason): void {
    if (run.done || run.cancelReason !== undefined) return;
    run.cancelReason = reason;
    run.wake?.();
    this.sink?.release();
    run.cancelling = this.cancelAndDrain(run);
  }

  /** True while the statement of `run` is on the wire and its 'Z' has not been read. */
  private onWire(run: Run): boolean {
    return !run.done && !this.closed && !this.inStep;
  }

  private async cancelAndDrain(run: Run): Promise<void> {
    if (this.backendKey === undefined) {
      this.log.warn("smartwire: no BackendKeyData from the server, so no cancel request; reading the answer to its end");
      return;
    }
    if (!(await this.holdCancel(run))) return; // the 'Z' came: the cancel is void
    const drainMs = timing.drain * 1000;
    const half = setTimeout(() => {
      if (!this.onWire(run)) return;
      this.log.warn("smartwire: no answer at half the drain time; sending the cancel request again");
      void this.trySendCancel(run);
    }, drainMs / 2);
    const full = setTimeout(() => {
      if (!this.onWire(run)) return;
      if (run.sent === 0 && run.cancelReason !== "close") {
        // Only a request that went out starts the deadline. The statement runs on.
        this.log.warn("smartwire: no cancel request could be sent; the statement runs on");
        return;
      }
      this.log.warn(`smartwire: the answer did not end within ${timing.drain} s after the cancel request; closing the connection`);
      this.abandon();
    }, drainMs);
    half.unref();
    full.unref();
    const clear = (): void => { clearTimeout(half); clearTimeout(full); };
    void this.waitIdle().then(clear);
    await this.trySendCancel(run);
  }

  /** One cancel send for the statement of `run`. Never two at one time. */
  private async trySendCancel(run: Run): Promise<void> {
    if (run.sending || !this.onWire(run)) return;
    run.sending = true;
    try {
      // The answer can end while the cancel socket connects. Check again at the write.
      if (await this.sendCancel(() => this.onWire(run))) run.sent++;
    } catch (e) {
      this.log.warn(`smartwire: the cancel request failed: ${(e as Error).message}`);
    } finally {
      run.sending = false;
    }
  }

  /**
   * 9.10.1: hold the cancel while the complete answer can be in the
   * buffers of the client. Returns true when the cancel must go out now,
   * false when the 'Z' made it void. The cancel goes out when:
   * - an external-table load sends its file, or a cancel already went out;
   * - the reader waits on the server and no byte came within one probe;
   * - the reader has read holdBytes, or has read for holdReadMs, with no 'Z';
   * - holdCapMs of wall-clock time have passed. A timer drives this loop,
   *   so the bound also holds when nobody reads.
   */
  private async holdCancel(run: Run): Promise<boolean> {
    if (run.sent > 0) return this.onWire(run);
    const r = this.reader;
    const start = Date.now();
    let from = r.consumed;
    let lastReceived = r.received;
    let lastConsumed = from;
    let lastTick = start;
    let readMs = 0;
    let probed = false; // true after one wait in which the socket could deliver
    run.held = true;
    try {
      for (;;) {
        if (run.done || this.closed || run.flushed) return false;
        if (this.inStep && this.querySent) return false; // the 'Z' was read
        if (!this.inStep) {
          if (this.extLoading) return true;
          const now = Date.now();
          const received = r.received;
          const consumed = r.consumed;
          if (probed && r.waiting && received === lastReceived) return true; // a probe with no byte
          if (consumed - from >= timing.holdBytes) return true;
          if (consumed !== lastConsumed) readMs += now - lastTick;
          if (readMs >= timing.holdReadMs) return true;
          lastReceived = received;
          lastConsumed = consumed;
          lastTick = now;
          probed = true;
        } else {
          // The statement has not gone out yet: keep the cancel for it.
          from = lastConsumed = r.consumed;
          lastReceived = r.received;
          lastTick = Date.now();
          probed = false;
        }
        if (Date.now() - start >= timing.holdCapMs) return this.onWire(run);
        await pollTurn(timing.probeMs);
      }
    } finally {
      run.held = false;
    }
  }

  /**
   * The NPS CancelRequest: a new plaintext TCP connection to the connected
   * peer, 16 bytes: int32 16, int32 80877102, int32 pid, int32 key. Then
   * read that socket to EOF: the server closes it after it applied the
   * cancel. One deadline of 5 s covers the connect, the write and the read.
   * Resolves true when the request went out, false when it was not needed.
   */
  private sendCancel(stillNeeded: () => boolean): Promise<boolean> {
    const [pid, key] = this.backendKey as [number, number];
    if (this.tls && !this.cancelTlsWarned) {
      this.cancelTlsWarned = true;
      this.log.warn("smartwire: the cancel request of a TLS session goes in plaintext (NPS has no TLS on a cancel " +
        "socket); an observer can learn the cancel key of this session, not its data");
    }
    const target = this.peer ?? { address: this.host, port: this.port };
    const p = new Promise<boolean>((resolve, reject) => {
      const s = net.connect({ host: target.address, port: target.port });
      const timer = setTimeout(() => {
        s.destroy();
        reject(new SmartWireError(`the cancel socket did not finish within ${timing.cancel} s`));
      }, timing.cancel * 1000);
      let sent = false;
      let skipped = false;
      s.on("connect", () => {
        if (!stillNeeded()) {
          // The statement ended after the cancel started: send nothing.
          skipped = true;
          s.destroy();
          return;
        }
        const b = Buffer.alloc(16);
        b.writeInt32BE(16, 0);
        b.writeInt32BE(CANCEL_REQUEST_CODE, 4);
        b.writeInt32BE(pid, 8);
        b.writeInt32BE(key, 12);
        s.write(b, () => {
          sent = true;
          this.cancelsSent++;
          // #1071: this cancel can reach the server after the 'Z'. The
          // next two statements look for its late answer first.
          this.lateWatch = 2;
        });
      });
      s.on("data", () => undefined);
      s.on("error", (e) => {
        clearTimeout(timer);
        s.destroy();
        reject(e);
      });
      s.on("close", () => {
        clearTimeout(timer);
        if (sent || skipped) resolve(sent);
        else reject(new SmartWireError("the cancel socket closed before the request was sent"));
      });
    });
    this.pendingCancels.add(p);
    const forget = (): void => { this.pendingCancels.delete(p); };
    p.then(forget, forget);
    return p;
  }

  private async waitCancels(): Promise<void> {
    while (this.pendingCancels.size) {
      await Promise.allSettled([...this.pendingCancels]);
    }
  }

  /**
   * #1071: read the late answer of a cancel: 'E', then every message up to
   * 'Z'. Measured on NPS 11.2: the server sends both when a cancel reaches
   * a session that is idle in a transaction, and it aborts the transaction.
   * Mark the transaction failed, so that nothing reads as committed. The
   * connection stays open. The drain deadline bounds the read.
   */
  private async readLate(): Promise<string> {
    const guard = setTimeout(() => {
      this.log.warn(`smartwire: the late answer of a cancel did not end within ${timing.drain} s; closing the connection`);
      this.abandon();
    }, timing.drain * 1000);
    try {
      const head = await this.reader.read(5);
      if (head[0] !== 0x45) this.malformed("bytes after ReadyForQuery, before the next query");
      this.inStep = false;
      const body = await this.readBody();
      const z = body.indexOf(0);
      const text = body.toString("utf8", 0, z < 0 ? body.length : z).trim();
      await this.drainToReady(newRaw());
      this.log.warn(`smartwire: a cancel request reached the server after its statement had ended; server: ${text}` +
        (this.inTx ? "; the open transaction is aborted" : ""));
      if (this.inTx) this.txFailed = true;
      return text;
    } catch (e) {
      if (!this.closed) this.abandon(linkLost(e));
      throw e;
    } finally {
      clearTimeout(guard);
    }
  }

  /**
   * #1071: before a statement goes out, read a late cancel answer that is
   * already here (at most two: the cancel and its repeat). Without this,
   * the statement would read the late 'E' as its own answer, and every
   * later statement the answer of the one before it.
   */
  private async absorbLate(): Promise<void> {
    if (this.lateWatch === 0 || this.closed) return;
    for (let k = 0; k < 2; k++) {
      await pollTurn(0); // let the socket deliver what the kernel holds
      if (this.reader.peek(1)?.[0] !== 0x45) return;
      await this.readLate();
    }
  }

  /**
   * #1071: a cancel went out for the statement that just ended, and the
   * statement ended with no error: the cancel crossed the complete answer.
   * In a transaction NPS then aborts the transaction and sends 'E' and 'Z'.
   * Wait for them (bounded), and raise: the work of the transaction is lost.
   */
  private async lateCancelError(run: Run): Promise<void> {
    if (run.sent === 0 && !run.sending) return;
    await this.waitCancels(); // the server closes the cancel socket after it applied the cancel
    if (run.sent === 0 || !this.inTx || this.closed) return;
    let here: boolean;
    try {
      here = await this.reader.waitBytes(timing.lateErrorMs);
    } catch {
      return; // the link is lost; the next call reports it
    }
    if (!here) return;
    const text = await this.readLate();
    const why = "the statement ended, but its cancel request reached the server after the end: the server aborted the " +
      `open transaction; roll back before the next statement; server: ${text}`;
    throw new SmartWireError(run.cancelReason === "timeout" ? `query timeout: ${why}` : `the statement was cancelled (${run.cancelReason}): ${why}`,
      { sqlstate: "57014", cause: run.cancelReason === "abort" ? run.abortReason : undefined });
  }

  /** The transaction gate and one simple query. */
  private async exec(sql: string, sink?: RowSink): Promise<RawResult[]> {
    await this.absorbLate();
    // Before the send: a statement that fails half-way can still have changed the session.
    if (!this.dirty && changesSession(sql)) this.dirty = true;
    this.txEndTags = { COMMIT: 0, ROLLBACK: 0 };
    this.commitIgnored = false;
    this.execSeq++;
    if (this.txFailed) {
      // The server would ignore the statement (*ABORT STATE*), and a COMMIT
      // would roll back. Send nothing that can read as success.
      const kw = firstKeyword(sql);
      if (kw === "COMMIT") {
        await this.runText("ROLLBACK");
        throw new TransactionRolledBackError(TX_ROLLED_BACK + "; the driver sent ROLLBACK", { sqlstate: "40000" });
      }
      if (kw !== "ROLLBACK") throw new SmartWireError(TX_ABORTED, { sqlstate: "25P02" });
    }
    if (this.txBlock && endsTransaction(sql)) {
      throw new SmartWireError("COMMIT or ROLLBACK in SQL text inside transaction(): the block commits or rolls back at its end; nothing was sent", { sqlstate: "25001" });
    }
    const [commits, rollbacks] = txEndStatements(sql);
    if (!commits) return this.runText(sql, sink);
    let results: RawResult[];
    try {
      results = await this.runText(sql, sink);
    } catch (e) {
      if (e instanceof SmartWireError && (e.sqlstate === "40000" || e.sqlstate === "08007")) throw e;
      const done = e instanceof SmartWireError ? e.results : [];
      const tags = this.txEndTags;
      const msg = (e as Error).message;
      if (this.commitIgnored) {
        throw new TransactionRolledBackError(TX_ROLLED_BACK + ` (the server ignored COMMIT), then the answer failed (${msg})`,
          { sqlstate: "40000", results: done, cause: e });
      }
      if (commits === 1 && rollbacks === 0 && tags.COMMIT === 1 && tags.ROLLBACK === 0 && statementCount(sql) === 1) {
        this.log.warn(`smartwire: COMMIT in the SQL text was committed, then the answer failed: ${msg}`);
        return done.length ? done as unknown as RawResult[] : [{ ...newRaw(), command: "COMMIT" }];
      }
      if (tags.ROLLBACK > rollbacks) {
        throw new TransactionRolledBackError(`COMMIT was answered with ROLLBACK, then the statement failed (${msg}): the transaction ` +
          "is rolled back, not committed", { sqlstate: "40000", results: done, cause: e });
      }
      // 08007 only when COMMIT left the client: a refusal before the send
      // (closed socket, stray bytes) means the server never saw it.
      if (this.querySent && (this.closed || linkLost(e)) && tags.COMMIT + tags.ROLLBACK < commits + rollbacks) {
        this.log.warn(`smartwire: the connection to ${this.host} was lost during COMMIT (${msg}): the commit outcome is unknown`);
        throw new CommitOutcomeUnknownError(`the connection was lost during COMMIT (${msg}): the commit outcome is ` +
          "unknown; the server may have committed the transaction. Read the data again before you retry", { results: done, cause: e });
      }
      throw e;
    }
    if (this.txEndTags.ROLLBACK > rollbacks) {
      throw new TransactionRolledBackError("COMMIT was answered with ROLLBACK: the transaction is rolled back, not committed",
        { sqlstate: "40000", results: results as unknown as Result[] });
    }
    return results;
  }

  /**
   * Send one simple query and read its answer to the 'Z'. Any error before
   * the 'Z' leaves the rest of the answer in the stream: then the
   * connection closes. A server error and the transaction errors of the
   * driver are raised in step, after the 'Z'.
   */
  private async runText(sql: string, sink?: RowSink): Promise<RawResult[]> {
    try {
      return await this.readAnswer(sql, sink);
    } catch (e) {
      const fired = this.stopLoadGuard();
      if (!this.inStep && !this.closed) this.abandon(linkLost(e));
      let err = e;
      if (fired.fired && e instanceof SmartWireError) {
        // #292: the server did not end the failed load after the cancels.
        err = new SmartWireError(`external table load failed: ${this.ext?.loadError ?? this.ext?.refused ?? "the server " +
          "stopped the load"}; the server did not end the failed load within ${timing.drain} s after ${fired.sent} ` +
          `cancel(s), so the connection is closed (${e.message})`, { sqlstate: "08006", results: e.results, cause: e });
      }
      // #862: a failed statement removes each unload file that it created.
      // The error stays the error; a failed removal is added to its text.
      const problems = this.ext?.removeCreated() ?? [];
      if (problems.length && err instanceof Error) err.message += "; " + problems.join("; ");
      throw err;
    } finally {
      this.stopLoadGuard();
      this.ext = undefined;
    }
  }

  /**
   * #292: after the ERROR frame (or a parser abort of the server), the
   * server can wait for bytes that never come. At half the drain time the
   * guard sends a cancel request, at the full drain time a second one;
   * only then, if the answer has still not ended, it closes the socket
   * (a close while a query runs restarts NPS 7.2).
   */
  private startLoadGuard(): void {
    this.stopLoadGuard();
    const g = { timers: [] as NodeJS.Timeout[], fired: false, sent: 0 };
    const active = (): boolean => this.loadGuard === g && !this.closed && !this.inStep;
    const cancel = async (part: string): Promise<void> => {
      if (!active()) return;
      if (this.backendKey === undefined) {
        this.log.warn(`smartwire: external table load: no answer at ${part} the drain time, and the server sent no cancel key`);
        return;
      }
      this.log.warn(`smartwire: external table load: no answer at ${part} the drain time (${timing.drain} s); sending a cancel request`);
      const before = this.cancelsSent;
      try {
        await this.sendCancel(active);
      } catch (e) {
        this.log.warn(`smartwire: external table load: the cancel at ${part} the drain time was not sent: ${(e as Error).message}`);
      }
      g.sent += this.cancelsSent - before;
    };
    const half = setTimeout(() => void cancel("half of"), (timing.drain / 2) * 1000);
    const full = setTimeout(() => {
      void cancel("all of").then(() => {
        if (!active()) return;
        g.fired = true;
        this.log.warn(`smartwire: external table load: no answer from the server after ${g.sent} cancel(s) in ` +
          `${timing.drain} s; the connection is closed`);
        this.abandon();
      });
    }, timing.drain * 1000);
    half.unref();
    full.unref();
    g.timers.push(half, full);
    this.loadGuard = g;
  }

  /** End the guard. Returns whether it closed the socket, and its cancel count. */
  private stopLoadGuard(): { fired: boolean; sent: number } {
    const g = this.loadGuard;
    this.loadGuard = undefined;
    if (g === undefined) return { fired: false, sent: 0 };
    for (const t of g.timers) clearTimeout(t);
    return { fired: g.fired, sent: g.sent };
  }

  /** A write that waits for the socket buffer (the data blocks of a load). */
  private async writeWait(b: Buffer): Promise<void> {
    this.write(b);
    if (!this.sock.writableNeedDrain) return;
    const sock = this.sock;
    await new Promise<void>((resolve, reject) => {
      const done = (): void => { sock.off("close", lost); resolve(); };
      const lost = (): void => { sock.off("drain", done); reject(new SmartWireError("connection closed", { sqlstate: "08006" })); };
      sock.once("drain", done);
      sock.once("close", lost);
    });
  }

  /** #123: a NUL-terminated file name of the external-table channel. */
  private async readCname(): Promise<string> {
    const name: number[] = [];
    for (;;) {
      const b = await this.reader.byte();
      if (b === 0) break;
      if (name.length >= MAX_EXT_NAME - 1) this.malformed(`external table file name of ${MAX_EXT_NAME} bytes or more`);
      name.push(b);
    }
    return Buffer.from(name).toString("utf8");
  }

  /** 'u': the server starts an unload and names the file. The driver acks with 4 zero bytes. */
  private async extUnloadStart(ext: ExtStatement): Promise<Sink> {
    await this.reader.read(26); // 10 bytes of preamble, 16 reserved
    const n = await this.reader.int32();
    if (n < 0 || n > MAX_EXT_NAME) this.malformed(`external table file name length ${n}`);
    const raw = await this.reader.read(n);
    const z = raw.indexOf(0);
    const name = raw.toString("utf8", 0, z < 0 ? raw.length : z).trim();
    const out = ext.openUnload(name);
    this.write(Buffer.alloc(4));
    return out;
  }

  /** 'U': the data blocks of an unload, up to DONE. */
  private async extUnloadData(ext: ExtStatement, out: Sink): Promise<void> {
    await this.reader.read(4); // pad
    try {
      for (;;) {
        const status = await this.reader.int32();
        if (status === EXTAB_DATA) {
          const n = await this.reader.int32();
          if (n < 0 || n > MAX_MESSAGE) this.malformed(`external table data block length ${n}`);
          await out.write(await this.reader.read(n), () => this.stopReason());
          if (out.error !== undefined) ext.refuse(`unload: ${out.error}`);
        } else if (status === EXTAB_DONE) {
          return;
        } else if (status === EXTAB_ERROR) {
          const l1 = (await this.reader.read(2)).readUInt16BE(0);
          const emsg = (await this.reader.read(l1)).toString("utf8");
          const l2 = (await this.reader.read(2)).readUInt16BE(0);
          const eobj = (await this.reader.read(l2)).toString("utf8");
          // The statement fails after the 'Z'; read on to keep the stream in step.
          ext.refuse(`external table unload failed: ${emsg} (${eobj})`);
          return;
        } else {
          this.malformed(`external table unload status ${status}`);
        }
      }
    } finally {
      out.close();
      if (out.error !== undefined) ext.refuse(`unload: ${out.error}`);
    }
  }

  /** The ERROR frame, then the guard of the wait for the answer. */
  private extSendLoadError(guard: boolean): void {
    this.write(EXTAB_ERROR_FRAME);
    if (guard) this.startLoadGuard();
  }

  /** Why the running statement stops, or undefined while it runs. */
  private stopReason(): string | undefined {
    if (this.closed) return "the connection is closed";
    const r = this.run?.cancelReason;
    return r === undefined ? undefined : `the statement was cancelled (${r})`;
  }

  /**
   * A promise that resolves when the running statement is cancelled (also
   * by its timeout or AbortSignal) or the socket closes. A wait on a local
   * file races it, so the event loop and the cancel stay in charge.
   */
  private stopWaiter(): { stopped: Promise<typeof STOPPED>; dispose: () => void } {
    const run = this.run;
    const sock = this.sock;
    let resolve: (v: typeof STOPPED) => void = () => undefined;
    const stopped = new Promise<typeof STOPPED>((r) => { resolve = r; });
    const fire = (): void => resolve(STOPPED);
    if (this.stopReason() !== undefined) fire();
    if (run !== undefined) run.wake = fire;
    sock.once("close", fire);
    return {
      stopped,
      dispose: () => {
        if (run !== undefined && run.wake === fire) run.wake = undefined;
        sock.off("close", fire);
      },
    };
  }

  /**
   * 'l': the server asks for the file of a load. A refused or failed file
   * gets the ERROR frame, never DONE: DONE reads as an empty file, and an
   * autocommit load would commit 0 rows. A cancel of the caller during the
   * load also sends the ERROR frame and stops the data.
   *
   * The reads run in the thread pool (fs.read), never on the event loop,
   * and a FIFO is read non-blocking: a slow or silent writer must not stop
   * the timers of the query timeout, the cancel and the guard, and must not
   * hold a thread of the pool. Only a read of 0 bytes is the end of the
   * file: a pipe gives short reads in the middle of its data.
   */
  private async extLoad(ext: ExtStatement): Promise<void> {
    // 9.10.1: the server waits for the file, so the answer is not complete:
    // a cancel during the load goes out at once.
    this.extLoading = true;
    try {
      await this.extLoadFile(ext);
    } finally {
      this.extLoading = false;
    }
  }

  private async extLoadFile(ext: ExtStatement): Promise<void> {
    await this.reader.read(4); // pad
    const name = await this.readCname();
    await this.reader.read(4); // host version
    const v = Buffer.alloc(4);
    v.writeInt32BE(1, 0); // client version 1
    this.write(v);
    await this.reader.read(4); // format
    const block = await this.reader.int32();
    let file: LoadFile | undefined;
    try {
      file = ext.openLoad(name, block);
    } catch (e) {
      ext.loadError = `load: cannot read ${name}: ${(e as Error).message}`;
      this.extSendLoadError(true);
      return;
    }
    if (file === undefined) {
      this.extSendLoadError(true);
      return;
    }
    const f = file;
    const stop = this.stopWaiter();
    // A thread-pool open or read that a stop left behind: close its file when it ends.
    let pending: Promise<unknown> | undefined;
    const cancelled = (): void => {
      ext.loadError = `the statement stopped during the load: ${this.stopReason() ?? "stopped"}`;
      // The cancel request is on its way; the cancel drain bounds the wait.
      if (!this.closed) this.extSendLoadError(false);
    };
    try {
      if (f.fifo) {
        // The checked descriptor is non-blocking: a read of it gives 0 bytes
        // before any writer opens. Wait for the writer: open the FIFO again,
        // blocking, in the thread pool, and require the same file. A stop
        // ends that open (unblockFifo). The reads then use the checked,
        // non-blocking descriptor, so a silent writer never holds a thread
        // of the pool (four stalled loads would stop all file I/O and DNS).
        extHooks.beforeFifoOpen(f.target);
        const op = fsOpen(f.target, f.reopenFlags);
        const got = await Promise.race([op, stop.stopped]);
        if (got === STOPPED) {
          pending = op.then((x) => fs.close(x, () => undefined), () => undefined);
          this.unblockFifo(f.target);
          cancelled();
          return;
        }
        let same: boolean;
        try {
          const st = fs.fstatSync(got, { bigint: true });
          same = st.isFIFO() && st.dev === f.dev && st.ino === f.ino;
        } finally {
          fs.closeSync(got);
        }
        if (!same) {
          ext.loadError = `load: ${name} changed between the check and the open`;
          this.extSendLoadError(true);
          return;
        }
      }
      const buf = Buffer.alloc(block);
      let idle = 1; // the wait after a read that found no data in the FIFO (ms)
      for (;;) {
        if (this.stopReason() !== undefined) {
          cancelled();
          return;
        }
        // Fill the block; only a read of 0 bytes ends the file.
        let n = 0;
        let eof = false;
        while (n < block) {
          const op = fsRead(f.fd, buf, n, block - n, null);
          let got: { bytesRead: number } | typeof STOPPED;
          try {
            got = await Promise.race([op, stop.stopped]);
          } catch (e) {
            if (f.fifo && (e as NodeJS.ErrnoException).code === "EAGAIN") {
              // A writer has the FIFO open and is silent. Wait off the
              // event loop queue, at most 50 ms a turn, until data or a stop.
              let timer: NodeJS.Timeout | undefined;
              const woke = await Promise.race([new Promise<void>((r) => { timer = setTimeout(r, idle); }), stop.stopped]);
              clearTimeout(timer);
              if (woke === STOPPED) {
                cancelled();
                return;
              }
              idle = Math.min(idle * 2, 50);
              continue;
            }
            ext.loadError = `load: cannot read ${name}: ${(e as Error).message}`;
            this.extSendLoadError(true);
            return;
          }
          if (got === STOPPED) {
            pending = op.catch(() => undefined);
            cancelled();
            return;
          }
          if (got.bytesRead === 0) {
            eof = true;
            break;
          }
          idle = 1;
          n += got.bytesRead;
        }
        if (n > 0) {
          const head = Buffer.alloc(8);
          head.writeInt32BE(EXTAB_DATA, 0);
          head.writeInt32BE(n, 4);
          await this.writeWait(Buffer.concat([head, buf.subarray(0, n)]));
        }
        if (eof) break;
      }
      const done = Buffer.alloc(4);
      done.writeInt32BE(EXTAB_DONE, 0);
      this.write(done);
      // The load helper checks that the server read its file.
      ext.markServed();
    } finally {
      stop.dispose();
      const close = f.fd;
      if (pending !== undefined) void pending.finally(() => fs.close(close, () => undefined));
      else fs.closeSync(close);
    }
  }

  /**
   * After a stop, a thread-pool open of a FIFO waits for a writer. Open the
   * FIFO for write (non-blocking) and close it: the waiting open then ends.
   */
  private unblockFifo(target: string): void {
    try {
      fs.closeSync(fs.openSync(target, fs.constants.O_WRONLY | (fs.constants.O_NONBLOCK ?? 0)));
    } catch {
      // No reader is waiting (ENXIO), or the FIFO is gone: nothing to wake.
    }
  }

  /** 'e': a log, bad-row or statistics file of a load, up to a zero length. */
  private async extLog(ext: ExtStatement): Promise<void> {
    const n = await this.reader.int32();
    if (n < 0 || n > MAX_EXT_NAME) this.malformed(`external table log directory length ${n}`);
    const raw = await this.reader.read(n);
    const z = raw.indexOf(0);
    const dir = raw.toString("utf8", 0, z < 0 ? raw.length : z).trim();
    const name = await this.readCname();
    const kind = await this.reader.int32();
    const out = ext.openLog(path.join(dir, name + (LOG_SUFFIX[kind] ?? ".log")));
    try {
      for (;;) {
        const len = await this.reader.int32();
        if (len === 0) break;
        if (len < 0 || len > MAX_MESSAGE) this.malformed(`external table log block length ${len}`);
        await out.write(await this.reader.read(len));
      }
    } finally {
      out.close();
      if (out.error !== undefined) {
        // A log file never fails the statement: the load is done.
        this.log.warn(`smartwire: the external-table log file was not written completely: ${out.error}`);
        addNotices(this.notices, `the external-table log file was not written completely: ${out.error}`);
      }
    }
  }

  private async readAnswer(sql: string, sink?: RowSink): Promise<RawResult[]> {
    // After 'Z' the server sends nothing until the next query. Bytes that
    // wait here would be read as the start of this answer. The stream is
    // still in step at this check: no statement has gone out, so the refusal
    // must not log "while a query still runs".
    this.querySent = false;
    if (this.reader.available > 0) this.malformed("bytes after ReadyForQuery, before the next query");
    this.inStep = false;
    const head = Buffer.from([0x50, 0xff, 0xff, 0xff, 0xff]);
    this.write(Buffer.concat([head, Buffer.from(sql, "utf8"), Buffer.from([0])]));
    this.querySent = true;

    const results: RawResult[] = [];
    let res = newRaw();
    let dbos: DbosDescriptor | undefined;
    let abortState = false;
    let commitIgnored = false;
    let decodeError: string | undefined;
    let serverAbort = false;
    const ext = new ExtStatement(this.extOpts, this.log, (text) => {
      addNotices(res.notices, text);
      addNotices(this.notices, text);
    }, this.loadExpect);
    this.ext = ext;
    let unload: Sink | undefined;
    const r = this.reader;
    // #1071: the late 'E' of an earlier cancel can come first.
    let lateFirst = this.lateWatch > 0;
    try {
      for (;;) {
        // Every message starts with its type and a 4-byte marker. The
        // external-table messages have their own layout after it; every other
        // message has an int32 length and a body.
        const hp = r.need(5);
        if (hp !== undefined) await hp;
        const t = r.take(5)[0];
        r.progress++;
        if (t !== 0x45) lateFirst = false;
        switch (t) {
          case 0x75: // 'u' unload start
            unload?.close();
            unload = await this.extUnloadStart(ext);
            continue;
          case 0x55: { // 'U' unload data
            if (unload === undefined) this.malformed("'U' before 'u'");
            const u = unload;
            unload = undefined;
            await this.extUnloadData(ext, u);
            continue;
          }
          case 0x6c: // 'l' load
            await this.extLoad(ext);
            continue;
          case 0x78: // 'x' the load has ended
            await r.read(4);
            if (this.loadGuard === undefined && ext.loadError === undefined) {
              // #477: the server stopped the load itself (MAXERRORS reached).
              // It sends 'e', 'E' and 'Z' next: read on, under the guard.
              this.log.warn("smartwire: external table: the server cancelled the load (parser abort); reading its answer");
              serverAbort = true;
              this.startLoadGuard();
            }
            continue;
          case 0x65: // 'e' a log file
            await this.extLog(ext);
            continue;
          default:
            break;
        }
        const lp = r.need(4);
        if (lp !== undefined) await lp;
        const len = r.take(4).readInt32BE(0);
        if (len < 0 || len > MAX_MESSAGE) this.malformed(`message 0x${t.toString(16)} length ${len}`);
        const bp = r.need(len);
        if (bp !== undefined) await bp;
        const body = r.take(len);
        switch (t) {
          case 0x5a: { // 'Z' ReadyForQuery
            this.inStep = true;
            this.stopLoadGuard();
            if (res.columns.length || res.rows.length) results.push(res);
            else if (res.notices.length) {
              if (results.length) for (const n of res.notices) addNotices(results[results.length - 1].notices, n);
              else results.push(res);
            }
            const out = results as unknown as Result[];
            if (ext.loadError !== undefined) {
              // #292: the ERROR frame keeps the session; the server ended the
              // load with no 'E'. Report the local reason.
              if (this.inTx) this.txFailed = true;
              const also = ext.refused !== undefined ? `; also: ${ext.refused}` : "";
              throw new SmartWireError(`external table load failed: ${ext.loadError}${also}; the server sent no error`, { results: out });
            }
            if (ext.refused !== undefined) {
              // The server can have ended the statement with success (for
              // example, it inserted the rows of a load). The driver refused a
              // part of the exchange, so that work must never be committed.
              if (this.inTx) this.txFailed = true;
              throw new SmartWireError(ext.refused, { results: out });
            }
            if (serverAbort) {
              // #477: an abort with no 'E' must never read as a success.
              if (this.inTx) this.txFailed = true;
              throw new SmartWireError("external table: cancelled by the server (parser abort); the server sent no error", { results: out });
            }
            if (commitIgnored) throw new TransactionRolledBackError(TX_ROLLED_BACK + " (the server ignored COMMIT)", { sqlstate: "40000", results: out });
            if (abortState) throw new SmartWireError("the server ignored the statement: " + TX_ABORTED, { sqlstate: "25P02", results: out });
            if (decodeError !== undefined) throw new SmartWireError(decodeError, { sqlstate: "22021", results: out });
            return results;
          }
          case 0x49: // 'I' EmptyQueryResponse: NPS sends it with a body, and a 'Z' follows
            break;
          case 0x54: // 'T' row descriptor
            res.columns = this.parse(() => parseRowDescription(body, this.varlena64));
            if (sink !== undefined && results.length === 0) sink.setColumns(res.columns);
            break;
          case 0x44: { // 'D' text row
            let bad: { col: number; text: string } | undefined;
            const row = this.parse(() => parseDataRow(body, res.columns, (col, text) => { bad ??= { col, text }; }, this.jsonEnc));
            if (bad !== undefined) decodeError ??= columnText(res.columns, bad);
            if (decodeError !== undefined) break; // no value of a failed decode reaches the caller
            if (sink === undefined) res.rows.push(row);
            else if (results.length === 0 && decodeError === undefined) {
              const p = sink.push(row);
              if (p !== undefined) await p;
            }
            break;
          }
          case 0x58: // 'X' DBOS tuple descriptor
            dbos = this.parse(() => new DbosDescriptor(body, this.enc, this.jsonEnc));
            break;
          case 0x59: { // 'Y' DBOS tuple
            if (dbos === undefined) this.malformed("'Y' before 'X'");
            const d = dbos;
            const row = this.parse(() => d.decode(body, res.columns.length));
            if (dbos.decodeError !== undefined) decodeError ??= columnText(res.columns, dbos.decodeError);
            if (decodeError !== undefined) break; // no value of a failed decode reaches the caller
            if (sink === undefined) res.rows.push(row);
            else if (results.length === 0) {
              const p = sink.push(row);
              if (p !== undefined) await p;
            }
            break;
          }
          case 0x43: { // 'C' CommandComplete
            // #862: this statement ended well, so its unload file is a good
            // result; an error of a LATER statement must not remove it.
            if (ext.refused === undefined) ext.forget();
            const z = body.indexOf(0);
            res.command = body.toString("utf8", 0, z < 0 ? body.length : z).trim();
            const tag = res.command.split(/\s+/);
            if (tag.length >= 3 && tag[0] === "INSERT") res.rowCount = Number(tag[2]);
            else if (tag.length >= 2 && (tag[0] === "UPDATE" || tag[0] === "DELETE")) res.rowCount = Number(tag[1]);
            const head = (tag[0] ?? "").toUpperCase();
            if (res.command === ABORT_STATE) {
              abortState = true;
              this.inTx = this.txFailed = true;
            } else if (head === "BEGIN") {
              this.inTx = true;
              this.txFailed = false;
            } else if (head === "COMMIT" || head === "ROLLBACK") {
              this.txEndTags[head]++;
              if (head === "COMMIT" && res.notices.some((n) => n.includes("COMMIT ignored"))) {
                commitIgnored = true;
                this.commitIgnored = true;
              }
              this.inTx = this.txFailed = false;
            }
            results.push(res);
            res = newRaw();
            dbos = undefined;
            break;
          }
          case 0x45: { // 'E' server error: read to 'Z' first, or the stream desyncs
            const z = body.indexOf(0);
            let text = body.toString("utf8", 0, z < 0 ? body.length : z).trim();
            const late = lateFirst && (this.run?.sent ?? 0) === 0 && /Query was cancell?ed/i.test(text);
            await this.drainToReady(res);
            this.stopLoadGuard();
            if (this.inTx) this.txFailed = true;
            if (late && await r.waitBytes(timing.lateErrorMs)) {
              // #1071: no cancel went out for this statement, so this 'E' is
              // the late answer of an earlier cancel, and more bytes follow:
              // the answer of this statement. In the aborted transaction the
              // server answers at once. Read on; never give this statement
              // the answer of another one.
              this.log.warn(`smartwire: a cancel request reached the server after its statement had ended; server: ${text}`);
              this.inStep = false;
              lateFirst = false;
              res = newRaw();
              continue;
            }
            // A refusal or a load error of this statement belongs to this error.
            if (ext.refused !== undefined) text = `${text}; also: ${ext.refused}`;
            if (ext.loadError !== undefined) text = `external table load failed: ${ext.loadError}; server: ${text}`;
            throw new SmartWireError(text, { results: results as unknown as Result[] });
          }
          case 0x4e: { // 'N' notice: EXPLAIN and SHOW answer only with a notice
            const text = noticeText(body);
            addNotices(res.notices, text);
            addNotices(this.notices, text);
            break;
          }
          case 0x50: case 0x4c: // 'P' portal, 'L' log
            break;
          default:
            // The position in the stream is unknown after an unknown message.
            // Close: never read the next answer as this one.
            this.malformed(`unexpected message type 0x${t.toString(16).padStart(2, "0")}`);
        }
      }
    } finally {
      unload?.close(); // never leak the file on an error path
    }
  }

  /** A decode error of a server message: the stream position is unknown, so close. */
  private parse<V>(f: () => V): V {
    try {
      return f();
    } catch (e) {
      if (e instanceof SmartWireError) this.malformed(e.message);
      throw e;
    }
  }

  /** After a server error: read up to ReadyForQuery, so the connection stays usable. */
  private async drainToReady(res: RawResult): Promise<void> {
    for (;;) {
      const hdr = await this.reader.read(5);
      this.reader.progress++;
      const body = await this.readBody();
      if (hdr[0] === 0x4e) {
        const text = noticeText(body);
        addNotices(this.notices, text);
        addNotices(res.notices, text);
      }
      if (hdr[0] === 0x43) {
        // The same verdict rules as the main loop: a COMMIT or ROLLBACK
        // tag in a drained answer still ends the transaction.
        const z = body.indexOf(0);
        const head = body.toString("utf8", 0, z < 0 ? body.length : z).trim().split(/\s+/)[0]?.toUpperCase();
        if (head === "COMMIT" || head === "ROLLBACK") {
          this.txEndTags[head]++;
          this.inTx = this.txFailed = false;
        }
      }
      if (hdr[0] === 0x5a) {
        this.inStep = true;
        return;
      }
    }
  }

  /** @internal The no-message limit of a drain with no cancel. */
  get drainTimeout(): number {
    return this.drainTimeoutMs;
  }

  /** @internal The drain of a dropped stream runs here; the next call waits for it. */
  setRecovery(p: Promise<void>): void {
    const tracked = p.finally(() => {
      if (this.recovery === tracked) this.recovery = undefined;
    });
    this.recovery = tracked;
  }

  /**
   * @internal Close a connection whose drain failed. A cancel that is
   * still held goes out first (9.10.1): the server must not run the
   * statement on after the socket closes.
   */
  abandonNow(): void {
    const run = this.run;
    if (run !== undefined && run.held && this.onWire(run) && this.backendKey !== undefined) {
      run.flushed = true;
      const done = (): void => this.abandon();
      this.sendCancel(() => !this.closed).then((sent) => { if (sent) run.sent++; }).catch(() => undefined).then(done, done);
      return;
    }
    this.abandon();
  }

  /** @internal Messages read so far (the drain watchdog). */
  get progress(): number {
    return this.reader.progress;
  }
}

/**
 * Wait ms, then one more turn of the event loop. The socket delivers the
 * bytes that the kernel holds in the poll phase, between the timer and the
 * setImmediate, so a probe after this wait sees every byte that is here.
 */
function pollTurn(ms: number): Promise<void> {
  return new Promise((resolve) => { setTimeout(() => setImmediate(resolve), ms); });
}

/** Convert an internal result to the row mode of the call. */
function shape<R>(r: RawResult, mode: RowMode): Result<R> {
  if (mode === "array") return r as unknown as Result<R>;
  const keys = objectKeys(r.columns);
  return { ...r, rows: r.rows.map((row) => toObject(keys, row)) as R[] };
}

/** Check a number option. */
function checkMs(name: string, v: unknown, dflt: number): number {
  if (v === undefined) return dflt;
  if (typeof v !== "number" || !Number.isFinite(v) || v <= 0) {
    throw new SmartWireError(`${name} must be a number of milliseconds above 0; no connection was opened`);
  }
  return v;
}

/**
 * Open a connection. Every option is checked before any network I/O. A
 * failed connect closes its socket before the error reaches the caller.
 */
export async function connect(options: ConnectOptions): Promise<Connection> {
  const o = options;
  if (typeof o !== "object" || o === null) throw new SmartWireError("connect() needs an options object");
  // A wrong onConnect is refused before any network I/O.
  if (o.onConnect !== undefined && typeof o.onConnect !== "function") {
    throw new SmartWireError(`onConnect must be a function that takes the connection (got ${typeof o.onConnect}); no connection was opened`);
  }
  for (const k of ["host", "database", "user"] as const) {
    if (typeof o[k] !== "string" || o[k] === "") throw new SmartWireError(`${k} must be a non-empty string; no connection was opened`);
  }
  const port = o.port ?? 5480;
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new SmartWireError("port must be an integer from 1 to 65535; no connection was opened");
  }
  let level = o.securityLevel ?? 0;
  if (!Number.isInteger(level) || level < 0 || level > 3) {
    throw new SmartWireError("securityLevel must be the integer 0, 1, 2 or 3; no connection was opened");
  }
  const tlsChoice = checkTlsOptions(o.sslVerify, o.sslRootCert);
  const requireFs = o.requireForwardSecrecy ?? false;
  if (typeof requireFs !== "boolean") throw new SmartWireError("requireForwardSecrecy must be true or false; no connection was opened");
  if (requireFs || tlsChoice.explicit) {
    // A demand for TLS: level 1 contradicts it, level 0 asks for TLS as level 2 does.
    if (level === 1) {
      throw new SmartWireError(`${requireFs ? "requireForwardSecrecy" : "sslVerify/sslRootCert"} needs TLS, but ` +
        "securityLevel 1 allows only cleartext; use securityLevel 2 or 3. No connection was opened.");
    }
    if (level === 0) level = 2;
  }
  const enc = parseCharVarcharEncoding(o.charVarcharEncoding);
  const jsonEnc = parseJsonEncoding(o.jsonEncoding);
  const rowMode = o.rowMode ?? "object";
  if (rowMode !== "object" && rowMode !== "array") throw new SmartWireError('rowMode must be "object" or "array"; no connection was opened');
  const connectTimeout = checkMs("connectTimeout", o.connectTimeout, 30_000);
  const drainTimeout = checkMs("drainTimeout", o.drainTimeout, 60_000);
  const keepAlive = o.tcpKeepAlive ?? true;
  if (typeof keepAlive !== "boolean") throw new SmartWireError("tcpKeepAlive must be true or false; no connection was opened");
  const log = o.logger ?? defaultLogger;
  const ext = checkExtOptions(o);
  const useKerberos = o.kerberos ?? false;
  if (typeof useKerberos !== "boolean") throw new SmartWireError("kerberos must be true or false; no connection was opened");
  // The optional "kerberos" package loads here, before any network I/O:
  // a host without it fails at once with the install hint.
  const krb = useKerberos ? kerberosLoader.load() : undefined;
  // Bad session names or values fail here, before any network I/O.
  const settings = resolveSettings(o.host, port, o.database, o.session, process.env, (m) => log.debug?.(m));

  // One deadline covers the TCP connect, the login and the session statements.
  const deadline = Date.now() + connectTimeout;
  const sock = await new Promise<net.Socket>((resolve, reject) => {
    const s = net.connect({ host: o.host, port });
    const timer = setTimeout(() => {
      s.destroy();
      reject(new SmartWireError(`connection to ${o.host}:${port} timed out after ${connectTimeout} ms`, { sqlstate: "08001" }));
    }, connectTimeout);
    s.once("connect", () => {
      clearTimeout(timer);
      s.removeAllListeners("error");
      resolve(s);
    });
    s.once("error", (e) => {
      clearTimeout(timer);
      s.destroy();
      reject(new SmartWireError(`connection to ${o.host}:${port} failed: ${e.message}`, { sqlstate: "08001", cause: e }));
    });
  });
  sock.setNoDelay(true);
  if (keepAlive) sock.setKeepAlive(true, 60_000);
  const c = new Connection(sock, { host: o.host, port, database: o.database, user: o.user, log });
  c.configure({ enc, jsonEnc, rowMode, drainTimeoutMs: drainTimeout, ext });
  let timer: NodeJS.Timeout | undefined;
  try {
    // No statement runs during the login, so a close at the deadline is safe.
    const login = c.login({
      password: o.password, securityLevel: level, tls: tlsChoice, requireForwardSecrecy: requireFs, kerberos: krb,
    });
    login.catch(() => undefined); // the race below reports it
    await Promise.race([
      login,
      new Promise<never>((_r, rej) => {
        timer = setTimeout(() => rej(new SmartWireError(`login to ${o.host}:${port} did not end within the connectTimeout ` +
          `of ${connectTimeout} ms`, { sqlstate: "08001" })), Math.max(0, deadline - Date.now()));
      }),
    ]);
    clearTimeout(timer);
    await c.bootstrap(settings, deadline, connectTimeout);
  } catch (e) {
    clearTimeout(timer);
    // A failed login or bootstrap closes the socket before the error
    // reaches the caller: never a leaked socket and a half-open session.
    // A failed bootstrap statement has read its answer to the 'Z' (or the
    // reader closed the out-of-step socket already).
    if (!c.isClosed) c.abandonNow();
    throw e;
  }
  if (o.onConnect !== undefined) {
    try {
      await o.onConnect(c);
      if (c.inTransaction) {
        // The first statement of the caller would join this transaction, and
        // a pool would roll back the set-up.
        throw new SmartWireError("onConnect left a transaction open: call commit() or rollback() in onConnect", { sqlstate: "25001" });
      }
    } catch (e) {
      // A half set-up session must not reach the caller.
      try {
        await c.close();
      } catch (ce) {
        log.warn(`smartwire: onConnect failed, and the close of the connection failed too: ${(ce as Error).message}`);
      }
      throw e;
    }
  }
  return c;
}


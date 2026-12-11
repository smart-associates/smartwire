// External-table load and unload with REMOTESOURCE 'odbc' (Issue #970)
// against the fake server: the wire bytes and the file-safety rules.

import { strict as assert } from "node:assert";
import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { afterEach, beforeEach, describe, it } from "node:test";
import { connect, type Connection, type SmartWireError } from "../src/index";
import { timing } from "../src/connection";
import { extHooks, inside } from "../src/exttab";
import { C, E, FakeNps, Z, target, until, type FakeSession } from "./fakenps";

const warnings: string[] = [];
const log = { warn: (m: string): void => { warnings.push(m); } };

// ---- server side of the external-table channel ---------------------------------

function head(type: string): Buffer {
  const b = Buffer.alloc(5);
  b[0] = type.charCodeAt(0);
  return b;
}
function i32(...v: number[]): Buffer {
  const b = Buffer.alloc(4 * v.length);
  v.forEach((x, k) => b.writeInt32BE(x, 4 * k));
  return b;
}
const cstr = (s: string): Buffer => Buffer.from(s + "\0", "utf8");

/** 'u': start an unload into `name`. */
function u(name: string): Buffer {
  const p = cstr(name);
  return Buffer.concat([head("u"), Buffer.alloc(26), i32(p.length), p]);
}
/** 'U': the data blocks, then DONE. */
function U(chunks: Buffer[]): Buffer {
  return Buffer.concat([head("U"), Buffer.alloc(4), ...chunks.map((c) => Buffer.concat([i32(1, c.length), c])), i32(3)]);
}
/** 'U' with data and no DONE yet. */
function Upart(chunks: Buffer[]): Buffer {
  return Buffer.concat([head("U"), Buffer.alloc(4), ...chunks.map((c) => Buffer.concat([i32(1, c.length), c]))]);
}
/** 'l' up to the host version; then the format and the block size. */
function l(name: string): Buffer {
  return Buffer.concat([head("l"), Buffer.alloc(4), cstr(name), i32(7)]);
}
const x = (): Buffer => Buffer.concat([head("x"), Buffer.alloc(4)]);
/** 'e': a log file in dir, name + suffix of the kind, with the data. */
function e(dir: string, name: string, kind: number, data: Buffer[]): Buffer {
  const d = cstr(dir);
  return Buffer.concat([head("e"), i32(d.length), d, cstr(name), i32(kind), ...data.map((c) => Buffer.concat([i32(c.length), c])), i32(0)]);
}

/** The server reads the load data of the client: [blocks, how it ended]. */
async function readLoad(s: FakeSession): Promise<{ data: Buffer; end: "done" | "error"; version: number }> {
  const r = s.reader;
  const version = await r.int32();
  const parts: Buffer[] = [];
  for (;;) {
    const st = await r.int32();
    if (st === 1) parts.push(Buffer.from(await r.read(await r.int32())));
    else if (st === 3) return { data: Buffer.concat(parts), end: "done", version };
    else if (st === 2) {
      const rest = await r.read(8);
      assert.deepEqual(rest, Buffer.from([0, 2, 0x45, 0x52, 0, 2, 0x4f, 0x52]), "the fixed 12-byte ERROR frame");
      return { data: Buffer.concat(parts), end: "error", version };
    } else throw new Error(`fake: load status ${st}`);
  }
}

// ---- harness --------------------------------------------------------------------

let dir = "";
let f: FakeNps | undefined;
let c: Connection | undefined;
const saved = { ...timing };
const savedHooks = { ...extHooks };
beforeEach(() => {
  dir = fs.mkdtempSync(path.join(os.tmpdir(), "sw970-"));
  warnings.length = 0;
});
afterEach(async () => {
  Object.assign(timing, saved);
  Object.assign(extHooks, savedHooks);
  if (c !== undefined && !c.isClosed) await c.close();
  if (f !== undefined) await f.stop();
  c = f = undefined;
  fs.rmSync(dir, { recursive: true, force: true });
});

type Handler = (sql: string, s: FakeSession) => Promise<void>;
let handler: Handler = async () => undefined;

async function open(opts: Record<string, unknown> = {}, h?: Handler): Promise<Connection> {
  if (h !== undefined) handler = h;
  f = await new FakeNps({
    onQuery: async (sql, s) => {
      if (sql === "SELECT 1" || sql === "BEGIN" || sql === "ROLLBACK") s.write(Buffer.concat([C(sql), Z()]));
      else await handler(sql, s);
    },
  }).start();
  c = await connect({ ...target(f), logger: log, ...opts });
  return c;
}

/** An unload of `data` into `name`, as NPS answers it. */
function unloadAnswer(name: string, data: Buffer[]): Handler {
  return async (_sql, s) => {
    s.write(u(name));
    await s.reader.read(4); // the ack
    s.write(Buffer.concat([U(data), C("INSERT 0 2"), Z()]));
  };
}

const usable = async (conn: Connection): Promise<void> => {
  assert.equal(conn.isClosed, false, "the connection stays open");
  assert.equal((await conn.query("SELECT 1")).command, "SELECT 1", "and in step");
};

// ---- unload --------------------------------------------------------------------

describe("unload", () => {
  it("writes the data of the server to a new file", async () => {
    const out = path.join(dir, "t.dat");
    const conn = await open({}, unloadAnswer(out, [Buffer.from("1|a\n"), Buffer.from("2|b\n")]));
    const r = await conn.query(`CREATE EXTERNAL TABLE '${out}' USING (REMOTESOURCE 'odbc') AS SELECT * FROM t`);
    assert.equal(r.rowCount, 2);
    assert.equal(fs.readFileSync(out, "utf8"), "1|a\n2|b\n");
  });

  it("never replaces a file that exists: the data goes nowhere, the statement fails, the session stays", async () => {
    const out = path.join(dir, "t.dat");
    fs.writeFileSync(out, "keep");
    const conn = await open({}, unloadAnswer(out, [Buffer.from("new")]));
    await assert.rejects(conn.query("unload"), /exists; the driver does not replace it.*unloadOverwrite/);
    assert.equal(fs.readFileSync(out, "utf8"), "keep");
    await usable(conn);
  });

  it("never writes through a symlink at the file name", async () => {
    const victim = path.join(dir, "victim");
    fs.writeFileSync(victim, "keep");
    const out = path.join(dir, "link.dat");
    fs.symlinkSync(victim, out);
    const conn = await open({}, unloadAnswer(out, [Buffer.from("new")]));
    await assert.rejects(conn.query("unload"), /exists; the driver does not replace it/);
    assert.equal(fs.readFileSync(victim, "utf8"), "keep");
    assert.equal(fs.lstatSync(out).isSymbolicLink(), true);
  });

  it("unloadOverwrite replaces a regular file, never a symlink", async () => {
    const out = path.join(dir, "t.dat");
    fs.writeFileSync(out, "old old old");
    const conn = await open({ unloadOverwrite: true }, unloadAnswer(out, [Buffer.from("new")]));
    await conn.query("unload");
    assert.equal(fs.readFileSync(out, "utf8"), "new");
    const victim = path.join(dir, "victim");
    fs.writeFileSync(victim, "keep");
    const link = path.join(dir, "link.dat");
    fs.symlinkSync(victim, link);
    handler = unloadAnswer(link, [Buffer.from("new")]);
    await assert.rejects(conn.query("unload"), /cannot open the file/);
    assert.equal(fs.readFileSync(victim, "utf8"), "keep");
  });

  it("unloadTimestamp writes to NAME.YYYYMMDD-HHMMSS when the file exists, then .2", async () => {
    extHooks.now = () => new Date(2026, 11, 11, 9, 8, 7);
    const out = path.join(dir, "t.dat");
    fs.writeFileSync(out, "keep");
    const conn = await open({ unloadTimestamp: true }, unloadAnswer(out, [Buffer.from("A")]));
    const r = await conn.query("unload");
    assert.equal(fs.readFileSync(out + ".20261211-090807", "utf8"), "A");
    assert.match(r.notices.join(), /wrote the data to .*t\.dat\.20261211-090807/);
    handler = unloadAnswer(out, [Buffer.from("B")]);
    await conn.query("unload");
    assert.equal(fs.readFileSync(out + ".20261211-090807.2", "utf8"), "B");
    assert.equal(fs.readFileSync(out, "utf8"), "keep");
  });

  it("a failed unload removes the file that it created (#862)", async () => {
    const out = path.join(dir, "t.dat");
    const conn = await open({}, async (_sql, s) => {
      s.write(u(out));
      await s.reader.read(4);
      s.write(Buffer.concat([U([Buffer.from("partial")]), E("ERROR:  disk full on the host"), Z()]));
    });
    await assert.rejects(conn.query("unload"), /disk full/);
    assert.equal(fs.existsSync(out), false, "the partial file is removed");
    await usable(conn);
  });

  it("a failed unload never removes a file that replaced its file during the statement", async () => {
    const out = path.join(dir, "t.dat");
    const conn = await open({}, async (_sql, s) => {
      s.write(u(out));
      await s.reader.read(4);
      s.write(Upart([Buffer.from("partial")]));
      await until(() => fs.existsSync(out) && fs.statSync(out).size === 7);
      // Somebody else puts a new file at the name.
      fs.unlinkSync(out);
      fs.writeFileSync(out, "theirs");
      s.write(Buffer.concat([i32(3), E("ERROR:  failed"), Z()]));
    });
    await assert.rejects(conn.query("unload"), /failed/);
    assert.equal(fs.readFileSync(out, "utf8"), "theirs");
    assert.ok(warnings.some((w) => /now points at another file/.test(w)));
  });

  it("a statement that ended keeps its file when a LATER statement fails", async () => {
    const out = path.join(dir, "t.dat");
    const conn = await open({}, async (_sql, s) => {
      s.write(u(out));
      await s.reader.read(4);
      s.write(Buffer.concat([U([Buffer.from("rows")]), C("INSERT 0 1"), E("ERROR:  second statement"), Z()]));
    });
    await assert.rejects(conn.queryAll("unload; bad"), /second statement/);
    assert.equal(fs.readFileSync(out, "utf8"), "rows");
  });

  it("a failed removal is added to the error, never hidden", async () => {
    extHooks.unlink = () => {
      throw new Error("EPERM: operation not permitted");
    };
    const out = path.join(dir, "t.dat");
    const conn = await open({}, async (_sql, s) => {
      s.write(u(out));
      await s.reader.read(4);
      s.write(Buffer.concat([U([Buffer.from("x")]), E("ERROR:  failed"), Z()]));
    });
    await assert.rejects(conn.query("unload"), /failed; the driver could not remove the incomplete unload file .*EPERM/);
  });

  it("a server error inside the unload data fails the statement after the 'Z' and keeps the session", async () => {
    const out = path.join(dir, "t.dat");
    const conn = await open({}, async (_sql, s) => {
      s.write(u(out));
      await s.reader.read(4);
      const m = Buffer.from("bad row"), o = Buffer.from("t.dat");
      const len = (b: Buffer): Buffer => { const h = Buffer.alloc(2); h.writeUInt16BE(b.length); return h; };
      s.write(Buffer.concat([head("U"), Buffer.alloc(4), i32(1, 1), Buffer.from("x"), i32(2), len(m), m, len(o), o, C("INSERT 0 0"), Z()]));
    });
    await assert.rejects(conn.query("unload"), /external table unload failed: bad row \(t\.dat\)/);
    assert.equal(fs.existsSync(out), false, "the incomplete file is removed");
    await usable(conn);
  });
});

// ---- localDataDir -----------------------------------------------------------------

describe("localDataDir", () => {
  it("a relative name goes below localDataDir", async () => {
    const conn = await open({ localDataDir: dir }, unloadAnswer("sub.dat", [Buffer.from("A")]));
    await conn.query("unload");
    assert.equal(fs.readFileSync(path.join(dir, "sub.dat"), "utf8"), "A");
  });

  const outsideName = path.join(os.tmpdir(), `sw970-outside-${process.pid}.dat`);
  for (const [what, name] of [["an absolute path outside", outsideName], ["a '..' escape", `../sw970-escape-${process.pid}.dat`]] as const) {
    it(`refuses ${what}: nothing is written, the statement fails, the session stays`, async () => {
      const where = path.resolve(dir, name);
      try {
        const conn = await open({ localDataDir: dir }, unloadAnswer(name, [Buffer.from("A")]));
        await assert.rejects(conn.query("unload"), /outside localDataDir/);
        assert.equal(fs.existsSync(where), false);
        await usable(conn);
      } finally {
        fs.rmSync(where, { force: true });
      }
    });
  }

  it("refuses a directory symlink that points out", async () => {
    const outside = fs.mkdtempSync(path.join(os.tmpdir(), "sw970-out-"));
    try {
      fs.symlinkSync(outside, path.join(dir, "out"));
      const conn = await open({ localDataDir: dir }, unloadAnswer("out/t.dat", [Buffer.from("A")]));
      await assert.rejects(conn.query("unload"), /outside localDataDir/);
      assert.deepEqual(fs.readdirSync(outside), []);
    } finally {
      fs.rmSync(outside, { recursive: true, force: true });
    }
  });

  it("a load refuses a file with a second hard link (it can point out)", async () => {
    const data = path.join(dir, "in.dat");
    fs.writeFileSync(data, "1|a\n");
    fs.linkSync(data, path.join(dir, "second"));
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    const conn = await open({ localDataDir: dir }, async (_sql, s) => {
      s.write(l(data));
      s.write(i32(0, 4096));
      got = await readLoad(s);
      s.write(Buffer.concat([x(), E("ERROR:  Transaction rolled back by client"), Z()]));
    });
    await assert.rejects(conn.query("load"), /2 hard links/);
    assert.equal(got?.end, "error");
    assert.equal(got?.data.length, 0, "no byte of the file went out");
  });

  it("a load refuses a symlink inside the root that points out", async () => {
    const secret = path.join(os.tmpdir(), `sw970-secret-${process.pid}`);
    fs.writeFileSync(secret, "secret");
    try {
      fs.symlinkSync(secret, path.join(dir, "in.dat"));
      let got: Awaited<ReturnType<typeof readLoad>> | undefined;
      const conn = await open({ localDataDir: dir }, async (_sql, s) => {
        s.write(l("in.dat"));
        s.write(i32(0, 4096));
        got = await readLoad(s);
        s.write(Buffer.concat([x(), E("ERROR:  Transaction rolled back by client"), Z()]));
      });
      await assert.rejects(conn.query("load"), /outside localDataDir/);
      assert.equal(got?.data.length, 0);
    } finally {
      fs.rmSync(secret, { force: true });
    }
  });

  it("localDataDir must be a directory that exists, checked before any I/O", async () => {
    await assert.rejects(connect({ host: "h", database: "d", user: "u", localDataDir: path.join(dir, "none") }), /cannot be read/);
    await assert.rejects(connect({ host: "h", database: "d", user: "u", unloadOverwrite: "yes" as unknown as boolean }), /unloadOverwrite must be true or false/);
  });
});

// ---- load ---------------------------------------------------------------------

describe("load", () => {
  it("sends the file in blocks of the server size, then DONE", async () => {
    const data = path.join(dir, "in.dat");
    const body = Buffer.from("1|alpha\n2|beta\n3|gamma\n");
    fs.writeFileSync(data, body);
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    const conn = await open({}, async (_sql, s) => {
      s.write(l(data));
      s.write(i32(0, 5)); // format, block size 5
      got = await readLoad(s);
      // A good load: no 'x' (the server sends 'x' only when the load stops early).
      s.write(Buffer.concat([e(dir, "T", 1, [Buffer.from("log line\n")]), C("INSERT 0 3"), Z()]));
    });
    const r = await conn.query("load");
    assert.equal(r.rowCount, 3);
    assert.equal(got?.version, 1);
    assert.equal(got?.end, "done");
    assert.deepEqual(got?.data, body);
    assert.equal(fs.readFileSync(path.join(dir, "T.nzlog"), "utf8"), "log line\n");
  });

  it("a file that cannot be read gets the ERROR frame, never DONE (DONE would commit 0 rows)", async () => {
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    const conn = await open({}, async (_sql, s) => {
      s.write(l(path.join(dir, "missing.dat")));
      s.write(i32(0, 4096));
      got = await readLoad(s);
      s.write(Buffer.concat([x(), E("ERROR:  Transaction rolled back by client"), Z()]));
    });
    await conn.begin();
    await assert.rejects(conn.query("load"), /external table load failed: load: cannot read .*missing\.dat.*ENOENT.*; server: ERROR: {2}Transaction rolled back/);
    assert.equal(got?.end, "error");
    assert.equal(conn.transactionFailed, true);
    await conn.rollback();
    await usable(conn);
  });

  it("refuses a block size of 0 (it never ends) with the ERROR frame", async () => {
    const data = path.join(dir, "in.dat");
    fs.writeFileSync(data, "x");
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    const conn = await open({}, async (_sql, s) => {
      s.write(l(data));
      s.write(i32(0, 0));
      got = await readLoad(s);
      s.write(Buffer.concat([x(), E("ERROR:  Transaction rolled back by client"), Z()]));
    });
    await assert.rejects(conn.query("load"), /block size 0 is outside/);
    assert.equal(got?.end, "error");
  });

  it("a cancel before the data stops the load with the ERROR frame and reads the answer to its end", async () => {
    const data = path.join(dir, "in.dat");
    fs.writeFileSync(data, "1|a\n");
    const ac = new AbortController();
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    const conn = await open({}, async (_sql, s) => {
      ac.abort();
      await until(() => (f as FakeNps).cancels.length === 1);
      s.write(l(data));
      s.write(i32(0, 4096));
      got = await readLoad(s);
      s.write(Buffer.concat([x(), E("ERROR:  Query was cancelled."), Z()]));
    });
    await assert.rejects(conn.query("load", undefined, { signal: ac.signal }), (err: SmartWireError) => err.sqlstate === "57014");
    assert.equal(got?.end, "error");
    assert.equal(got?.data.length, 0);
    await usable(conn);
  });

  it("the guard: a server that waits after the ERROR frame gets two cancels, then the close", async () => {
    timing.drain = 0.4;
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    const conn = await open({}, async (_sql, s) => {
      s.write(l(path.join(dir, "missing.dat")));
      s.write(i32(0, 4096));
      got = await readLoad(s); // and then: silence
    });
    await assert.rejects(conn.query("load"), /did not end the failed load within 0\.4 s after 2 cancel\(s\), so the connection is closed/);
    assert.equal(got?.end, "error");
    assert.equal((f as FakeNps).cancels.length, 2);
    assert.equal(conn.isClosed, true);
  });

  it("the guard sends no cancel when the answer ends in time", async () => {
    timing.drain = 0.4;
    const conn = await open({}, async (_sql, s) => {
      s.write(l(path.join(dir, "missing.dat")));
      s.write(i32(0, 4096));
      await readLoad(s);
      s.write(Buffer.concat([x(), E("ERROR:  Transaction rolled back by client"), Z()]));
    });
    await assert.rejects(conn.query("load"), /cannot read/);
    await new Promise((r) => setTimeout(r, 600));
    assert.equal((f as FakeNps).cancels.length, 0);
    await usable(conn);
  });

  it("a parser abort of the server ('x' with no error of the client) never reads as success", async () => {
    const data = path.join(dir, "in.dat");
    fs.writeFileSync(data, "bad row\n");
    const conn = await open({}, async (_sql, s) => {
      s.write(l(data));
      s.write(i32(0, 4096));
      await readLoad(s);
      s.write(Buffer.concat([x(), C("INSERT 0 0"), Z()]));
    });
    await assert.rejects(conn.query("load"), /cancelled by the server \(parser abort\)/);
    await usable(conn);
  });
});

// ---- log files ------------------------------------------------------------------

describe("log files", () => {
  it("a log that exists is never replaced: the new log goes to NAME.2, with a notice", async () => {
    fs.writeFileSync(path.join(dir, "T.nzbad"), "old");
    const conn = await open({}, async (_sql, s) => {
      s.write(Buffer.concat([e(dir, "T", 2, [Buffer.from("bad")]), C("INSERT 0 1"), Z()]));
    });
    const r = await conn.query("load");
    assert.equal(fs.readFileSync(path.join(dir, "T.nzbad"), "utf8"), "old");
    assert.equal(fs.readFileSync(path.join(dir, "T.nzbad.2"), "utf8"), "bad");
    assert.match(r.notices.join(), /T\.nzbad.* exists; the driver wrote the new log to .*T\.nzbad\.2/);
  });

  it("with localDataDir, a log outside goes to the same name inside; the statement succeeds", async () => {
    const conn = await open({ localDataDir: dir }, async (_sql, s) => {
      s.write(Buffer.concat([e("/tmp", `sw970log${process.pid}`, 1, [Buffer.from("log")]), C("INSERT 0 1"), Z()]));
    });
    const r = await conn.query("load");
    assert.equal(r.rowCount, 1, "a log-file problem never fails the load (its rows are committed)");
    assert.equal(fs.readFileSync(path.join(dir, `sw970log${process.pid}.nzlog`), "utf8"), "log");
    assert.equal(fs.existsSync(`/tmp/sw970log${process.pid}.nzlog`), false);
    assert.match(r.notices.join(), /outside localDataDir; the driver wrote it to/);
  });

  it("a log that cannot be written is dropped with a warning; the statement succeeds", async () => {
    const conn = await open({}, async (_sql, s) => {
      s.write(Buffer.concat([e(path.join(dir, "no-such-dir"), "T", 1, [Buffer.from("log")]), C("INSERT 0 1"), Z()]));
    });
    const r = await conn.query("load");
    assert.equal(r.rowCount, 1);
    assert.match(r.notices.join(), /T\.nzlog" was not written: .*ENOENT/);
    assert.ok(warnings.some((w) => /was not written/.test(w)));
  });
});

// ---- FIFOs (review of PR #1058) -------------------------------------------------

describe("FIFOs", { skip: process.platform === "win32" }, () => {
  const kids: ChildProcess[] = [];
  afterEach(() => {
    for (const k of kids) k.kill("SIGKILL");
    kids.length = 0;
  });
  function fifo(name: string): string {
    const p = path.join(dir, name);
    execFileSync("mkfifo", [p]);
    return p;
  }
  function sh(script: string, p: string): void {
    kids.push(spawn("sh", ["-c", script, "sh", p], { stdio: "ignore" }));
  }

  it("a load from a FIFO with short writes sends every row (only a 0-byte read ends the file)", async () => {
    const p = fifo("in.fifo");
    sh("exec > \"$1\"; printf '1|a\\n'; sleep 0.3; printf '2|b\\n'", p);
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    const conn = await open({}, async (_sql, s) => {
      s.write(l(p));
      s.write(i32(0, 65536));
      got = await readLoad(s);
      s.write(Buffer.concat([C("INSERT 0 2"), Z()]));
    });
    await conn.query("load");
    assert.equal(got?.end, "done");
    assert.equal(got?.data.toString(), "1|a\n2|b\n");
  });

  it("a silent FIFO writer never stops the event loop, and the query timeout ends the load", async () => {
    const p = fifo("in.fifo");
    sh("exec > \"$1\"; printf '1|a\\n'; sleep 30", p);
    let ticks = 0;
    const timer = setInterval(() => { ticks++; }, 50);
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    try {
      const conn = await open({}, async (_sql, s) => {
        s.write(l(p));
        s.write(i32(0, 65536));
        got = await readLoad(s);
        s.write(Buffer.concat([x(), E("ERROR:  Query was cancelled."), Z()]));
      });
      const t0 = Date.now();
      await assert.rejects(conn.query("load", undefined, { timeout: 500 }), (err: SmartWireError) => err.sqlstate === "57014");
      const waited = Date.now() - t0;
      assert.ok(waited < 3000, `the timeout fired (after ${waited} ms)`);
      assert.ok(ticks >= 6, `a 50 ms interval kept running during the stalled load (${ticks} ticks)`);
      assert.equal(got?.end, "error", "the load ended with the ERROR frame");
      assert.equal((f as FakeNps).cancels.length, 1, "the timeout sent the cancel request");
      await usable(conn);
    } finally {
      clearInterval(timer);
    }
  });

  it("stalled FIFO loads never hold a thread of the pool: file I/O still works after five of them", async () => {
    // The pool has 4 threads. A blocking read of a silent FIFO would hold one
    // for each load, and the fifth would stop every fs call and DNS lookup.
    let n = 0;
    const conn = await open({}, async (_sql, s) => {
      const p = fifo(`in${n++}.fifo`);
      sh("exec > \"$1\"; sleep 30", p);
      s.write(l(p));
      s.write(i32(0, 65536));
      await readLoad(s);
      s.write(Buffer.concat([x(), E("ERROR:  Query was cancelled."), Z()]));
    });
    for (let k = 0; k < 5; k++) {
      await assert.rejects(conn.query("load", undefined, { timeout: 500 }), (err: SmartWireError) => err.sqlstate === "57014");
    }
    const probe = path.join(dir, "probe.txt");
    fs.writeFileSync(probe, "ok");
    const read = await Promise.race([
      fs.promises.readFile(probe, "utf8"),
      new Promise<string>((r) => setTimeout(() => r("the thread pool is blocked"), 2000)),
    ]);
    assert.equal(read, "ok");
    await usable(conn);
  });

  it("a FIFO swapped between the check and the blocking open is refused", async () => {
    const p = fifo("in.fifo");
    extHooks.beforeFifoOpen = (t) => {
      fs.unlinkSync(t);
      execFileSync("mkfifo", [t]);
      sh("exec > \"$1\"; printf 'other\\n'", t);
    };
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    const conn = await open({}, async (_sql, s) => {
      s.write(l(p));
      s.write(i32(0, 65536));
      got = await readLoad(s);
      s.write(Buffer.concat([x(), E("ERROR:  Transaction rolled back by client"), Z()]));
    });
    await assert.rejects(conn.query("load"), /changed between the check and the open/);
    assert.equal(got?.end, "error");
    assert.equal(got?.data.length, 0);
  });

  it("a FIFO with no writer at all: the open waits off the event loop, and a cancel ends it", async () => {
    const p = fifo("in.fifo");
    const ac = new AbortController();
    let got: Awaited<ReturnType<typeof readLoad>> | undefined;
    const conn = await open({}, async (_sql, s) => {
      s.write(l(p));
      s.write(i32(0, 65536));
      setTimeout(() => ac.abort(), 300);
      got = await readLoad(s);
      s.write(Buffer.concat([x(), E("ERROR:  Query was cancelled."), Z()]));
    });
    await assert.rejects(conn.query("load", undefined, { signal: ac.signal }), (err: SmartWireError) => err.sqlstate === "57014");
    assert.equal(got?.end, "error");
    assert.equal(got?.data.length, 0);
  });

  it("an unload into a FIFO whose reader does not read ends at the query timeout", async () => {
    const p = fifo("out.fifo");
    sh("exec 3< \"$1\"; sleep 30", p);
    await until(() => true);
    await new Promise((r) => setTimeout(r, 200)); // the reader has opened the FIFO
    const conn = await open({}, async (_sql, s) => {
      s.write(u(p));
      await s.reader.read(4);
      s.write(U([Buffer.alloc(512 * 1024, 0x41)]));
      await until(() => (f as FakeNps).cancels.length === 1, 5000);
      s.write(Buffer.concat([E("ERROR:  Query was cancelled."), Z()]));
    });
    const t0 = Date.now();
    await assert.rejects(conn.query("unload", undefined, { timeout: 500 }), (err: SmartWireError) => err.sqlstate === "57014");
    assert.ok(Date.now() - t0 < 3000, "the unload ended at the timeout, not at the reader");
    await usable(conn);
  });
});

describe("review items", () => {
  it("unloadOverwrite never truncates a file with a second hard link", async () => {
    const out = path.join(dir, "t.dat");
    fs.writeFileSync(out, "keep");
    fs.linkSync(out, path.join(dir, "other"));
    const conn = await open({ unloadOverwrite: true }, unloadAnswer(out, [Buffer.from("new")]));
    await assert.rejects(conn.query("unload"), /2 hard links; the driver does not replace it/);
    assert.equal(fs.readFileSync(path.join(dir, "other"), "utf8"), "keep");
  });

  it("a directory swapped after the path check: the refused new file outside localDataDir is removed", async () => {
    const outside = fs.mkdtempSync(path.join(os.tmpdir(), "sw970-swap-"));
    try {
      const sub = path.join(dir, "sub");
      fs.mkdirSync(sub);
      extHooks.beforeOpen = (t) => {
        if (t.startsWith(sub + path.sep)) {
          fs.rmdirSync(sub);
          fs.symlinkSync(outside, sub);
        }
      };
      const conn = await open({ localDataDir: dir }, unloadAnswer("sub/t.dat", [Buffer.from("A")]));
      await assert.rejects(conn.query("unload"), /outside localDataDir/);
      assert.deepEqual(fs.readdirSync(outside), [], "no file is left outside localDataDir");
    } finally {
      fs.rmSync(outside, { recursive: true, force: true });
    }
  });

  it("localDataDir replaced after connect(): the same path is another directory, and the driver refuses it", async () => {
    const root = path.join(dir, "root");
    const moved = path.join(dir, "root.moved");
    fs.mkdirSync(root);
    extHooks.beforeOpen = () => {
      // The path string still passes; only the identity of the directory shows the swap.
      if (!fs.existsSync(moved)) {
        fs.renameSync(root, moved);
        fs.mkdirSync(root);
      }
    };
    const conn = await open({ localDataDir: root }, unloadAnswer("t.dat", [Buffer.from("A")]));
    await assert.rejects(conn.query("unload"), /no directory above it is the localDataDir of connect\(\)/);
    assert.deepEqual(fs.readdirSync(root), [], "nothing stays in the replaced directory");
    assert.deepEqual(fs.readdirSync(moved), []);
    await usable(conn);
  });

  it("the containment compare is exact: a directory that differs only in case is outside, on every platform", async () => {
    // Linux file systems are case-sensitive: "Data" and "data" are two
    // directories. Claim macOS: the check must still refuse the other one.
    const root = path.join(dir, "Data");
    const other = path.join(dir, "data");
    fs.mkdirSync(root);
    fs.mkdirSync(other);
    const real = Object.getOwnPropertyDescriptor(process, "platform") as PropertyDescriptor;
    Object.defineProperty(process, "platform", { value: "darwin" });
    try {
      const conn = await open({ localDataDir: root }, unloadAnswer(path.join(other, "t.dat"), [Buffer.from("A")]));
      await assert.rejects(conn.query("unload"), /outside localDataDir/);
    } finally {
      Object.defineProperty(process, "platform", real);
    }
    assert.deepEqual(fs.readdirSync(other), [], "no file is written in the other directory");
    assert.equal(inside("/data/root", "/data/rootx"), false, "a sibling with the same prefix is outside");
    assert.equal(inside("/data/root", "/data/root/x"), true);
  });
});

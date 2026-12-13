// The client file side of an external table with REMOTESOURCE 'odbc'
// (Issue #970). The server names a local file, and the driver reads it (a
// load) or writes it (an unload, and the .nzlog, .nzbad and .nzstats files
// of a load). The server names the file, so the driver treats the name as
// untrusted. The rules are those of smartwire-python-async:
//
// - An unload creates its file with O_EXCL and O_NOFOLLOW. It never
//   replaces a file that is there, also one that appears during the
//   statement, unless the caller sets unloadOverwrite. unloadTimestamp
//   writes to NAME.YYYYMMDD-HHMMSS (then .2, .3, ...) instead.
// - A log file never replaces a file: the driver writes to NAME.2, NAME.3,
//   and so on. A log file that cannot be written never fails the
//   statement (the load is done); a warning and a notice name it.
// - localDataDir confines every file to one directory: the canonical path
//   must be below it, a symlink at the last component is refused, the
//   opened file must be below it, and a regular file must have one link.
// - A failed statement removes each unload file that it created, but only
//   when the name still points at that same file.
//
// Node.js has no openat(), so the directory components are checked by the
// canonical path before the open and by the path of the opened descriptor
// after it (/proc/self/fd on Linux). On other systems the driver resolves
// the name again after the open and compares device and inode.

import * as fs from "node:fs";
import * as path from "node:path";
import { SmartWireError } from "./errors";
import type { Logger } from "./types";

/** #123: the cap of a file name and a log directory from the server. */
export const MAX_EXT_NAME = 65536;
/** #71: the load block size that the server may ask for: 1 byte to 16 MiB. */
export const MAX_EXT_BLOCK = 16 << 20;
const LOG_NAME_TRIES = 1000;

const C = fs.constants;
const O_NOFOLLOW = C.O_NOFOLLOW ?? 0;
const O_NONBLOCK = C.O_NONBLOCK ?? 0;

/** The external-table options of a connection. */
export interface ExtOptions {
  localDataDir: string | undefined;
  unloadOverwrite: boolean;
  unloadTimestamp: boolean;
  /** The identity of localDataDir at connect(): its device and inode. */
  rootId?: { dev: bigint; ino: bigint };
}

/** Test hooks: a test replaces these to make a step fail. */
export const extHooks = {
  unlink: (name: string): void => fs.unlinkSync(name),
  now: (): Date => new Date(),
  /** Runs before the open of a file below localDataDir (a test swaps a directory here). */
  beforeOpen: (_target: string): void => undefined,
  /** Runs before the blocking open of a load FIFO (a test swaps the FIFO here). */
  beforeFifoOpen: (_target: string): void => undefined,
  /**
   * The O_NOFOLLOW flag and the kernel path of a descriptor. Windows and
   * macOS have no /proc path, and Windows has no O_NOFOLLOW; a test sets
   * both to their non-Linux values to run that branch on Linux.
   */
  noFollow: (): number => O_NOFOLLOW,
  fdPath: (fd: number): string | undefined => fdRealPath(fd),
};

/**
 * A place that the data of the server goes to: a file descriptor, or
 * nothing (the data is read and dropped). A write error never stops the
 * protocol: the sink records it and drops the rest.
 */
export class Sink {
  error: string | undefined;

  constructor(public fd: number | undefined, readonly name: string, private readonly fifo = false) {}

  /**
   * Write all of `data`. `stopped` tells when the statement is cancelled,
   * timed out or its connection closed: a FIFO whose reader does not read
   * then gets no more data, so the driver can read the answer to its end.
   */
  async write(data: Buffer, stopped: () => string | undefined = () => undefined): Promise<void> {
    if (this.fd === undefined || data.length === 0) return;
    let off = 0;
    try {
      while (off < data.length) {
        let n: number;
        try {
          n = fs.writeSync(this.fd, data, off, data.length - off);
        } catch (e) {
          // A FIFO is open with O_NONBLOCK (no reader fails at once, never
          // a hang). A full pipe gives EAGAIN: wait and write again, but
          // only while the statement still runs.
          if (this.fifo && (e as NodeJS.ErrnoException).code === "EAGAIN") {
            const why = stopped();
            if (why !== undefined) throw new Error(`the FIFO reader does not read, and ${why}`, { cause: e });
            await new Promise((r) => setTimeout(r, 5));
            continue;
          }
          throw e;
        }
        off += n;
      }
    } catch (e) {
      this.error = `cannot write ${this.name}: ${(e as Error).message}`;
      this.close();
    }
  }

  close(): void {
    if (this.fd === undefined) return;
    const fd = this.fd;
    this.fd = undefined;
    try {
      fs.closeSync(fd);
    } catch (e) {
      this.error ??= `cannot close ${this.name}: ${(e as Error).message}`;
    }
  }
}

/** The checked file of a load. */
export interface LoadFile {
  /**
   * Open with O_NONBLOCK. A read of a FIFO gives 0 bytes before a writer
   * opens it, so the caller waits for the writer first (a blocking open).
   */
  fd: number;
  target: string;
  fifo: boolean;
  dev: bigint;
  ino: bigint;
  /** The flags of the blocking open of a FIFO. */
  reopenFlags: number;
}

/** An unload file that this statement created, by its identity. */
interface Created {
  name: string;
  dev: bigint;
  ino: bigint;
}

/**
 * True when p is root or below it. Both paths must be canonical: from
 * realpath.native, which gives the case on the disk on Windows and macOS.
 * The compare is exact. A case-insensitive compare is wrong: a volume can
 * be case-sensitive (APFS, an NTFS directory), and then two different
 * directories compare equal and a path outside passes the check.
 */
export function inside(root: string, p: string): boolean {
  return p === root || p.startsWith(root.endsWith(path.sep) ? root : root + path.sep);
}

/** The canonical path, with the case that the disk stores. */
const realpath = (p: string): string => fs.realpathSync.native(p);

function errno(e: unknown): string | undefined {
  return (e as NodeJS.ErrnoException).code;
}

/** The kernel path of an open descriptor (Linux), or undefined. */
function fdRealPath(fd: number): string | undefined {
  if (process.platform !== "linux") return undefined;
  try {
    return fs.readlinkSync(`/proc/self/fd/${fd}`);
  } catch {
    return undefined;
  }
}

function stamp(d: Date): string {
  const p = (n: number): string => String(n).padStart(2, "0");
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
}

/** #656: open NAME, then NAME.2, NAME.3, ... while the name exists. */
function openUnique<T>(name: string, open: (n: string) => T): [T, string] {
  let last: unknown;
  for (let i = 1; i <= LOG_NAME_TRIES; i++) {
    const n = i === 1 ? name : `${name}.${i}`;
    try {
      return [open(n), n];
    } catch (e) {
      if (errno(e) !== "EEXIST") throw e;
      last = e;
    }
  }
  throw last;
}

/**
 * The guard of one load statement of the bulk load (contract section 7):
 * the server may read only `file` and may write its log files only directly
 * into `dir`; an unload is refused. `served` is true after the driver sent
 * the whole file (DONE). `refused` is the first refusal of the guard.
 */
export interface LoadExpect {
  file: string;
  dir: string;
  served: boolean;
  refused: string | undefined;
}

/**
 * A path as it goes into SQL text and as the guard compares it: without the
 * Windows verbatim prefix \\?\ (realpath.native can give it). The server
 * would read that prefix as a part of the file name.
 */
export function sqlPath(p: string): string {
  if (p.startsWith("\\\\?\\UNC\\")) return "\\\\" + p.slice(8);
  if (p.startsWith("\\\\?\\")) return p.slice(4);
  return p;
}

/**
 * The absolute, normalised form of a path, with no \\?\ prefix.
 * WINDOWS CONTAINMENT (review of #1126): the prefix goes BEFORE the resolve
 * and again after it. path.win32.resolve reads "\\?\C:" as a server and
 * share, so a ".." in "\\?\C:\data\..\..\x" climbs over the drive and
 * no inside-root check can see that. `mod` is for tests (path.win32).
 */
export function normalPath(p: string, mod: typeof path = path): string {
  return sqlPath(mod.resolve(sqlPath(p)));
}

/** The canonical form of a path for the load guard; a path that does not exist keeps its absolute form. */
export function guardPath(p: string): string {
  const abs = normalPath(p);
  try {
    return sqlPath(realpath(abs));
  } catch {
    return abs;
  }
}

/** A refusal of the containment check: the open returned no file. */
class Refused extends Error {}

/**
 * The file state of ONE statement of an external table: the first
 * refusal, a local load error, and the unload files that it created.
 */
export class ExtStatement {
  /** The first refusal: the statement fails with it after the 'Z'. */
  refused: string | undefined;
  /** A local load error: the driver sent the ERROR frame to the server. */
  loadError: string | undefined;
  private created: Created[] = [];

  constructor(
    private readonly o: ExtOptions,
    private readonly log: Logger,
    private readonly notice: (text: string) => void,
    private readonly expect?: LoadExpect,
  ) {}

  refuse(message: string): void {
    this.refused ??= message;
  }

  /** A refusal of the load guard: the statement fails after the 'Z', and the load sees it. */
  private guardRefuse(message: string): void {
    this.refuse(message);
    if (this.expect !== undefined) this.expect.refused ??= message;
  }

  /** The driver sent the whole file of the load (DONE). */
  markServed(): void {
    if (this.expect !== undefined) this.expect.served = true;
  }

  private root(): string | undefined {
    if (this.o.localDataDir === undefined) return undefined;
    return sqlPath(realpath(normalPath(this.o.localDataDir)));
  }

  /**
   * True when a directory above the canonical path `real` IS localDataDir:
   * the same device and inode as at connect(). A path string can pass the
   * compare and still be elsewhere: when the directory was replaced after
   * connect(), or on a file system that folds names. The identity cannot.
   */
  private belowRoot(root: string, real: string): boolean {
    const id = this.o.rootId ?? fs.statSync(root, { bigint: true });
    let d = path.dirname(real);
    for (;;) {
      const st = fs.statSync(d, { bigint: true });
      if (st.dev === id.dev && st.ino === id.ino) return true;
      const up = path.dirname(d);
      if (up === d) return false;
      d = up;
    }
  }

  /**
   * The canonical path of a file that the server names, or undefined when
   * localDataDir refuses it. Without localDataDir the name is used as it is.
   * The file often does not exist yet, so the PARENT is resolved and the
   * last component added back. A relative name is below localDataDir.
   */
  checkedPath(asked: string): string | undefined {
    if (this.o.localDataDir === undefined) return asked;
    // A server-sent path is checked only in its normalised form (no \\?\ prefix).
    const candidate = sqlPath(asked);
    let root: string;
    try {
      root = this.root() as string;
    } catch (e) {
      this.refuse(`external-table containment: localDataDir ${JSON.stringify(this.o.localDataDir)} cannot be resolved: ${(e as Error).message}`);
      return undefined;
    }
    const base = path.basename(candidate);
    if (!base || base === "." || base === ".." || /[\\/]$/.test(candidate)) {
      this.refuse(`external-table path refused: the server asked for ${JSON.stringify(candidate)}, whose last component is not a file name`);
      return undefined;
    }
    const full = normalPath(path.isAbsolute(candidate) ? candidate : path.join(root, candidate));
    let resolved: string;
    try {
      resolved = path.join(sqlPath(realpath(path.dirname(full))), base);
    } catch (e) {
      this.refuse(`external-table path refused: the server asked for ${JSON.stringify(candidate)}, whose directory cannot be resolved: ${(e as Error).message}`);
      return undefined;
    }
    if (!inside(root, resolved)) {
      this.refuse(`external-table path refused: the server asked for ${JSON.stringify(candidate)}, which resolves to ` +
        `${JSON.stringify(resolved)}, outside localDataDir ${JSON.stringify(root)}`);
      return undefined;
    }
    return resolved;
  }

  /**
   * Open a file below localDataDir (#51, #98). O_NOFOLLOW refuses a symlink
   * at the last component. After the open, the descriptor must be below the
   * root, a regular file must have one link (a hard link can point out), and
   * only a regular file or a FIFO passes. Throws Refused after it records
   * the reason; an ordinary open error (EEXIST, ENOENT, EACCES) propagates.
   */
  private openContained(target: string, flags: number, fifo = false): number {
    const root = this.root() as string;
    const noFollow = extHooks.noFollow();
    let before: fs.BigIntStats | undefined;
    if (noFollow === 0) {
      // Windows: no O_NOFOLLOW. Check the name first, compare after the open.
      try {
        before = fs.lstatSync(target, { bigint: true });
      } catch (e) {
        if (errno(e) !== "ENOENT") throw e;
      }
      if (before?.isSymbolicLink()) {
        this.refuse(`external-table path refused: ${JSON.stringify(target)} is a symlink; localDataDir refuses a symlink at the last component`);
        throw new Refused();
      }
    }
    let fd: number;
    try {
      extHooks.beforeOpen(target);
      fd = fs.openSync(target, flags | noFollow, 0o666);
    } catch (e) {
      if (errno(e) === "ELOOP" || errno(e) === "EMLINK") {
        this.refuse(`external-table path refused: ${JSON.stringify(target)} is a symlink; localDataDir refuses a symlink at the last component`);
        throw new Refused();
      }
      throw e;
    }
    let why: string | undefined;
    let st: fs.BigIntStats | undefined;
    let real: string | undefined;
    try {
      st = fs.fstatSync(fd, { bigint: true });
      real = extHooks.fdPath(fd);
      if (real === undefined) {
        // No kernel path: resolve the name again; it must be the same file.
        real = sqlPath(realpath(target));
        const now = fs.statSync(real, { bigint: true });
        if (now.dev !== st.dev || now.ino !== st.ino) why = "the file changed between the check and the open";
      }
      if (why === undefined && !inside(root, real)) why = `the opened file is ${JSON.stringify(real)}, outside localDataDir`;
      else if (why === undefined && !this.belowRoot(root, real)) {
        why = `the opened file is ${JSON.stringify(real)}, and no directory above it is the localDataDir of connect() ` +
          "(the directory was replaced)";
      } else if (why === undefined && before !== undefined && (before.dev !== st.dev || before.ino !== st.ino)) {
        why = "the file changed between the check and the open";
      } else if (why === undefined && st.isFIFO()) {
        // A FIFO passes.
      } else if (why === undefined && fifo) why = "it is no longer a FIFO";
      else if (why === undefined && !st.isFile()) why = "it is neither a regular file nor a FIFO";
      else if (why === undefined && st.nlink !== 1n) why = `it has ${st.nlink} hard links (a hard link can point outside localDataDir)`;
    } catch (e) {
      fs.closeSync(fd);
      throw e;
    }
    if (why !== undefined) {
      fs.closeSync(fd);
      if ((flags & C.O_EXCL) !== 0 && st !== undefined) this.removeOwnNew(real ?? target, st);
      this.refuse(`external-table path refused: the server asked for ${JSON.stringify(target)}: ${why}`);
      throw new Refused();
    }
    return fd;
  }

  /**
   * After a refused O_EXCL open (a directory swapped after the path check)
   * the new empty file can lie outside localDataDir. Remove it, but only
   * when the name still points at the file that this open created.
   */
  private removeOwnNew(name: string, st: fs.BigIntStats): void {
    try {
      const now = fs.lstatSync(name, { bigint: true });
      if (now.isFile() && now.dev === st.dev && now.ino === st.ino && now.size === 0n) extHooks.unlink(name);
    } catch (e) {
      if (errno(e) !== "ENOENT") this.log.warn(`smartwire: cannot remove the refused new file ${name}: ${(e as Error).message}`);
    }
  }

  /** Open a new file: O_EXCL, never through a link. */
  private openNew(target: string): number {
    const flags = C.O_WRONLY | C.O_CREAT | C.O_EXCL | C.O_APPEND;
    if (this.o.localDataDir !== undefined) return this.openContained(target, flags);
    return fs.openSync(target, flags | O_NOFOLLOW, 0o666);
  }

  /** A FIFO target: open with no create and no truncate; O_NONBLOCK, so no reader fails at once. */
  private openFifo(target: string): number {
    const flags = C.O_WRONLY | O_NONBLOCK;
    let fd: number;
    try {
      fd = this.o.localDataDir !== undefined ? this.openContained(target, flags, true) : fs.openSync(target, flags | O_NOFOLLOW);
    } catch (e) {
      if (errno(e) === "ENXIO") throw new Error(`the FIFO ${target} has no reader; start the reader before the unload`, { cause: e });
      throw e;
    }
    if (!fs.fstatSync(fd).isFIFO()) {
      fs.closeSync(fd);
      throw new Error(`${target} is no longer a FIFO`);
    }
    return fd;
  }

  /** unloadOverwrite: replace a regular file or write a FIFO; never through a link, never a device. */
  private openOverwrite(target: string): number {
    const flags = C.O_WRONLY | C.O_CREAT | C.O_APPEND | O_NONBLOCK;
    const fd = this.o.localDataDir !== undefined ? this.openContained(target, flags) : fs.openSync(target, flags | O_NOFOLLOW, 0o666);
    try {
      const st = fs.fstatSync(fd);
      // A second hard link can be a file elsewhere that a truncate would empty.
      if (st.isFile() && st.nlink !== 1) {
        throw new Error(`${target} has ${st.nlink} hard links; the driver does not replace it`);
      }
      if (st.isFile()) fs.ftruncateSync(fd, 0);
      else if (!st.isFIFO()) throw new Error(`${target} is neither a regular file nor a FIFO; the driver does not write to it`);
    } catch (e) {
      fs.closeSync(fd);
      throw e;
    }
    return fd;
  }

  /**
   * The sink of an unload. A refused or failed open gives a sink that drops
   * the data (the server is mid-protocol and waits for the ack); the
   * statement then fails after the 'Z'.
   */
  openUnload(asked: string): Sink {
    if (this.expect !== undefined) {
      // Contract section 7: the load statement of the helper writes no
      // client file. The data goes to no file (an in-memory sink).
      this.guardRefuse(`unload refused: the server asked to write ${JSON.stringify(asked)} during a load from the ` +
        "driver's own temporary file; that statement writes no client file");
      return new Sink(undefined, asked);
    }
    const target = this.checkedPath(asked);
    if (target === undefined) return new Sink(undefined, asked);
    let isFifo: boolean;
    try {
      isFifo = fs.statSync(target).isFIFO();
    } catch {
      isFifo = false;
    }
    let name = target;
    let fd: number;
    try {
      if (isFifo) {
        return new Sink(this.openFifo(target), target, true);
      }
      if (this.o.unloadOverwrite) {
        // A file that the caller asked to replace is not one that this
        // statement created: a failure does not remove it.
        return new Sink(this.openOverwrite(target), target, false);
      }
      try {
        fd = this.openNew(target);
      } catch (e) {
        if (errno(e) !== "EEXIST" || !this.o.unloadTimestamp) throw e;
        [fd, name] = openUnique(`${target}.${stamp(extHooks.now())}`, (n) => this.openNew(n));
        const note = `unload: the file ${JSON.stringify(target)} exists; the driver wrote the data to ${JSON.stringify(name)} (unloadTimestamp)`;
        this.log.warn(`smartwire: ${note}`);
        this.notice(note);
      }
    } catch (e) {
      if (e instanceof Refused) return new Sink(undefined, target);
      if (errno(e) === "EEXIST") {
        this.refuse(`unload: the file ${JSON.stringify(target)} exists; the driver does not replace it. Remove the file, ` +
          "or connect with unloadOverwrite: true to replace it");
      } else {
        this.refuse(`unload: cannot open the file ${JSON.stringify(target)}: ${(e as Error).message}`);
      }
      return new Sink(undefined, target);
    }
    // #862: remember the identity of the created file, so that a failure
    // of the statement removes it, and only it.
    try {
      const st = fs.fstatSync(fd, { bigint: true });
      if (st.isFile()) this.created.push({ name, dev: st.dev, ino: st.ino });
    } catch (e) {
      this.log.warn(`smartwire: unload: cannot read the identity of ${name}: ${(e as Error).message}`);
    }
    return new Sink(fd, name);
  }

  /**
   * #513, #656: the sink of a log, bad-row or statistics file. The server
   * sends it after the load has ended (in autocommit the rows are
   * committed), so a problem here never fails the statement: a retry would
   * load the rows twice. A name that exists gets NAME.2, NAME.3, ...; a
   * file outside localDataDir goes to the same name inside it; a file that
   * cannot be written is dropped. A warning and a notice name each case.
   */
  openLog(asked: string): Sink {
    if (this.expect !== undefined) {
      const base = path.basename(asked);
      if (!base || base === "." || base === ".." || /[\\/]$/.test(asked) || guardPath(path.dirname(asked)) !== this.expect.dir) {
        // Contract section 7 (review of PR #1110, N1): during a load of the
        // helper, the server writes its log files only into the private
        // work directory (the LOGDIR of the statement). Another path fails
        // the load, so that its transaction rolls back; nothing is written.
        this.guardRefuse(`external table: the server asked to write the log file ${JSON.stringify(asked)} outside the ` +
          `work directory ${JSON.stringify(this.expect.dir)} of the load; the driver refuses it`);
        return new Sink(undefined, asked);
      }
    }
    const tell = (note: string): void => {
      this.log.warn(`smartwire: ${note}`);
      this.notice(note);
    };
    const before = this.refused;
    let note: string | undefined;
    let why: string | undefined;
    try {
      let target = this.checkedPath(asked);
      if (target === undefined && this.o.localDataDir !== undefined) {
        why = this.refused;
        this.refused = before;
        try {
          target = this.checkedPath(path.join(this.root() as string, path.basename(asked)));
        } catch {
          target = undefined;
        }
        if (target !== undefined) {
          note = `the server asked for the external-table log file ${JSON.stringify(asked)}, outside localDataDir; the driver wrote it to ${JSON.stringify(target)}`;
        }
      }
      if (target !== undefined) {
        try {
          const [fd, name] = openUnique(target, (n) => this.openNew(n));
          if (name !== target) {
            note = (note !== undefined ? note + "; " : "") +
              `the external-table log file ${JSON.stringify(target)} exists; the driver wrote the new log to ${JSON.stringify(name)}`;
          }
          if (note !== undefined) tell(note);
          return new Sink(fd, name);
        } catch (e) {
          why = e instanceof Refused ? this.refused : `${target}: ${(e as Error).message}`;
        }
      }
    } finally {
      // A log-file refusal never fails the statement.
      this.refused = before;
    }
    tell(`the external-table log file ${JSON.stringify(asked)} was not written: ${why ?? "localDataDir refuses it"}`);
    return new Sink(undefined, asked);
  }

  /**
   * The file of a load. The open uses O_NONBLOCK, so a FIFO with no writer
   * never blocks the event loop; the caller opens a FIFO again, blocking, in
   * the thread pool. Returns undefined after a refusal. An ordinary open
   * error throws.
   */
  openLoad(asked: string, block: number): LoadFile | undefined {
    if (this.expect !== undefined && guardPath(asked) !== this.expect.file) {
      // Contract section 7: the load helper wrote exactly one file for this
      // statement. The server must not read another client file through
      // the helper, also when localDataDir is not set.
      this.guardRefuse(`external-table path refused: the load helper sent the file ${JSON.stringify(this.expect.file)}, ` +
        `and the server asked for ${JSON.stringify(asked)}`);
      return undefined;
    }
    const target = this.checkedPath(asked);
    if (target === undefined) return undefined;
    if (!(block >= 1 && block <= MAX_EXT_BLOCK)) {
      // #71: a block size of 0 or less never gives a short read.
      this.refuse(`external-table load refused: the server block size ${block} is outside 1..${MAX_EXT_BLOCK}`);
      return undefined;
    }
    const flags = C.O_RDONLY | O_NONBLOCK;
    let fd: number;
    if (this.o.localDataDir === undefined) {
      fd = fs.openSync(target, flags);
    } else {
      // A load reads a file that exists: resolve the whole path too, so a
      // link inside the root that points out is refused.
      try {
        const real = sqlPath(realpath(target));
        if (!inside(this.root() as string, real)) {
          this.refuse(`external-table path refused: the server asked for ${JSON.stringify(target)}, a symlink that resolves to ` +
            `${JSON.stringify(real)}, outside localDataDir`);
          return undefined;
        }
      } catch (e) {
        if (errno(e) !== "ENOENT") throw e;
      }
      try {
        fd = this.openContained(target, flags);
      } catch (e) {
        if (e instanceof Refused) return undefined;
        throw e;
      }
    }
    try {
      const st = fs.fstatSync(fd, { bigint: true });
      return {
        fd, target, fifo: st.isFIFO(), dev: st.dev, ino: st.ino,
        reopenFlags: C.O_RDONLY | (this.o.localDataDir !== undefined ? O_NOFOLLOW : 0),
      };
    } catch (e) {
      fs.closeSync(fd);
      throw e;
    }
  }

  /** #862: the statement of this unload ended well: keep its files. */
  forget(): void {
    this.created = [];
  }

  /**
   * #862: the statement failed: remove each unload file that it created,
   * when the name still points at that file (lstat: no link follow). A
   * swapped name stays. Returns the removal problems (the caller adds them
   * to the error); each one is also logged.
   */
  removeCreated(): string[] {
    const problems: string[] = [];
    for (const c of this.created) {
      try {
        const now = fs.lstatSync(c.name, { bigint: true });
        if (!now.isFile() || now.dev !== c.dev || now.ino !== c.ino) {
          this.log.warn(`smartwire: unload failed: the name ${c.name} now points at another file; the driver does not remove it`);
          continue;
        }
        extHooks.unlink(c.name);
        this.log.warn(`smartwire: unload failed: the driver removed the incomplete file ${c.name}`);
      } catch (e) {
        if (errno(e) === "ENOENT") continue;
        const note = `the driver could not remove the incomplete unload file ${c.name}: ${(e as Error).message}`;
        this.log.warn(`smartwire: ${note}`);
        problems.push(note);
      }
    }
    this.created = [];
    return problems;
  }
}

/** Check the external-table options of connect(), before any network I/O. */
export function checkExtOptions(o: { localDataDir?: unknown; unloadOverwrite?: unknown; unloadTimestamp?: unknown }): ExtOptions {
  let dir: string | undefined;
  let rootId: ExtOptions["rootId"];
  if (o.localDataDir !== undefined) {
    if (typeof o.localDataDir !== "string" || o.localDataDir === "") {
      throw new SmartWireError("localDataDir must be a non-empty directory path; no connection was opened");
    }
    // The root of every containment check is the normalised path, with no
    // Windows \\?\ prefix (WINDOWS CONTAINMENT, review of #1126).
    dir = normalPath(o.localDataDir);
    let st: fs.Stats;
    try {
      st = fs.statSync(dir);
    } catch (e) {
      throw new SmartWireError(`localDataDir ${JSON.stringify(dir)} cannot be read: ${(e as Error).message}; no connection was opened`, { cause: e });
    }
    if (!st.isDirectory()) throw new SmartWireError(`localDataDir ${JSON.stringify(dir)} is not a directory; no connection was opened`);
    const id = fs.statSync(dir, { bigint: true });
    rootId = { dev: id.dev, ino: id.ino };
  }
  for (const k of ["unloadOverwrite", "unloadTimestamp"] as const) {
    if (o[k] !== undefined && typeof o[k] !== "boolean") throw new SmartWireError(`${k} must be true or false; no connection was opened`);
  }
  return {
    localDataDir: dir,
    unloadOverwrite: (o.unloadOverwrite as boolean | undefined) ?? false,
    unloadTimestamp: (o.unloadTimestamp as boolean | undefined) ?? false,
    rootId,
  };
}

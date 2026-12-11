// Live run of Issue #970 against real NPS appliances: Kerberos login and
// external-table load and unload. Not part of the offline suite. The hosts
// and the logins come from the environment, so no lab name is in the
// repository:
//
//   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_DB=... \
//   SMARTWIRE_TEST_USER=... SMARTWIRE_TEST_PASSWORD=... \
//   SMARTWIRE_TEST_KRB_USER=... KRB5CCNAME=FILE:... \
//   npx tsc -p tsconfig.json && node build/test/live970.js
//
// Kerberos needs the optional npm package "kerberos" where Node.js finds it
// (NODE_PATH works). Each host name must be the name of its principal
// netezza/<host>. The run creates I970_* tables in the test database and
// drops them at the end. It runs no cancel and no timeout (NPS 7.2).

import { execFileSync, spawn } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { connect, type Connection, type ConnectOptions } from "../src/index";

let passed = 0;
let failed = 0;
function check(ok: boolean, what: string, detail = ""): void {
  if (ok) passed++;
  else failed++;
  console.log(`  ${ok ? "PASS" : "FAIL"} ${what}${detail ? " -> " + detail : ""}`);
}
const warnings: string[] = [];
const log = {
  warn: (m: string): void => {
    warnings.push(m);
    console.log(`  warn ${new Date().toISOString()}: ${m}`);
  },
};

async function rejects(f: () => Promise<unknown>, re: RegExp, what: string): Promise<string> {
  try {
    await f();
    check(false, what, "no error");
    return "";
  } catch (e) {
    const m = (e as Error).message;
    check(re.test(m), what, m.slice(0, 160));
    return m;
  }
}

async function drop(c: Connection, sql: string): Promise<void> {
  try {
    await c.execute(sql);
  } catch (e) {
    if (!/does not exist/i.test((e as Error).message)) throw e;
  }
}

async function kerberos(base: ConnectOptions, krbUser: string): Promise<void> {
  console.log(" Kerberos");
  const k = await connect({ ...base, user: krbUser, password: undefined, kerberos: true, logger: log });
  const who = String(Object.values((await k.query("SELECT CURRENT_USER")).rows[0])[0]);
  check(/^ADAM/i.test(who), "kerberos: true logs in with the ticket (sendauth, mutual authentication)", `CURRENT_USER=${who}`);
  const first = (k as unknown as { notices: string[] }).notices;
  check(Array.isArray(first), "the session bootstrap ran after the Kerberos login");
  await k.close();
  await rejects(() => connect({ ...base, user: krbUser, password: undefined, logger: log }),
    /asks for Kerberos login.*kerberos: true/, "without kerberos: true a Kerberos user is refused with the hint");
  await rejects(() => connect({ ...base, kerberos: true, logger: log }),
    /offered authentication code \d+.*not Kerberos.*sent no password/, "kerberos: true for a password user: refused, no password sent");
}

async function exttab(base: ConnectOptions, label: string): Promise<void> {
  console.log(" External tables");
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "i970-"));
  const c = await connect({ ...base, logger: log });
  try {
    await drop(c, "DROP TABLE I970_SRC");
    await drop(c, "DROP TABLE I970_DST");
    await c.execute("CREATE TABLE I970_SRC (ID INTEGER, NAME VARCHAR(20)) DISTRIBUTE ON RANDOM");
    await c.execute("CREATE TABLE I970_DST (ID INTEGER, NAME VARCHAR(20)) DISTRIBUTE ON RANDOM");
    await c.execute("INSERT INTO I970_SRC VALUES (1, 'alpha'); INSERT INTO I970_SRC VALUES (2, 'beta'); " +
      "INSERT INTO I970_SRC VALUES (3, 'gamma')");

    // 1. Unload.
    const out = path.join(dir, "unload.dat");
    const unload = (file: string, select = "SELECT * FROM I970_SRC ORDER BY ID"): string =>
      `CREATE EXTERNAL TABLE '${file}' USING (REMOTESOURCE 'odbc' DELIMITER '|') AS ${select}`;
    await c.execute(unload(out));
    const text = fs.readFileSync(out, "utf8");
    check(text === "1|alpha\n2|beta\n3|gamma\n", "unload writes the rows to a new local file", JSON.stringify(text));

    // 2. The same unload again: the file stays, the session stays.
    await rejects(() => c.execute(unload(out)), /exists; the driver does not replace it/, "a second unload never replaces the file");
    check(fs.readFileSync(out, "utf8") === text, "the file keeps its rows");
    check((await c.query("SELECT 1 AS one")).rows.length === 1, "the session is usable after the refusal");

    // 3. unloadTimestamp writes to NAME.YYYYMMDD-HHMMSS.
    const ts = await connect({ ...base, unloadTimestamp: true, logger: log });
    const r = await ts.query(unload(out));
    const stamped = fs.readdirSync(dir).filter((n) => /^unload\.dat\.\d{8}-\d{6}$/.test(n));
    check(stamped.length === 1 && fs.readFileSync(path.join(dir, stamped[0]), "utf8") === text,
      "unloadTimestamp writes to a stamped name", `${stamped.join(",")} ${r.notices.join(" ").slice(0, 80)}`);
    await ts.close();

    // 4. A failed unload removes its partial file (#862): row 2 divides by zero.
    const bad = path.join(dir, "failed.dat");
    await rejects(() => c.execute(unload(bad, "SELECT ID, 10 / (ID - 2) AS Q FROM I970_SRC ORDER BY ID")),
      /divi/i, "an unload that fails on the server raises the server error");
    check(!fs.existsSync(bad), "the failed unload left no file");
    check((await c.query("SELECT 1 AS one")).rows.length === 1, "the session is usable after the failed unload");

    // 5. Load, with the log file in a local directory.
    const loaded = await c.execute(`INSERT INTO I970_DST SELECT * FROM EXTERNAL '${out}' (ID INTEGER, NAME VARCHAR(20)) ` +
      `USING (REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '${dir}')`);
    const n = Number(Object.values((await c.query("SELECT COUNT(*) FROM I970_DST")).rows[0])[0]);
    check(loaded === 3 && n === 3, "load reads the local file into the table", `rowCount=${loaded} count=${n}`);
    const logs = fs.readdirSync(dir).filter((f) => f.endsWith(".nzlog"));
    check(logs.length >= 1, "the load wrote its .nzlog file locally", logs.join(","));

    // 6. Bad rows go to the .nzbad file.
    const withBad = path.join(dir, "bad.dat");
    fs.writeFileSync(withBad, "4|delta\nnot-a-number|x\n5|epsilon\n");
    const loaded2 = await c.execute(`INSERT INTO I970_DST SELECT * FROM EXTERNAL '${withBad}' (ID INTEGER, NAME VARCHAR(20)) ` +
      `USING (REMOTESOURCE 'odbc' DELIMITER '|' MAXERRORS 5 LOGDIR '${dir}')`);
    const bads = fs.readdirSync(dir).filter((f) => /\.nzbad(\.\d+)?$/.test(f));
    const badText = bads.map((b) => fs.readFileSync(path.join(dir, b), "utf8")).join("");
    check(loaded2 === 2 && /not-a-number/.test(badText), "a bad row goes to the local .nzbad file", `rowCount=${loaded2} ${bads.join(",")}`);

    // 7. A load of a file that does not exist: the ERROR frame, the session stays.
    await rejects(() => c.execute(`INSERT INTO I970_DST SELECT * FROM EXTERNAL '${path.join(dir, "missing.dat")}' ` +
      `(ID INTEGER, NAME VARCHAR(20)) USING (REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '${dir}')`), /cannot read .*missing\.dat/,
    "a load of a missing file fails with the local reason");
    check((await c.query("SELECT 1 AS one")).rows.length === 1, "the session is usable after the failed load");
    const n2 = Number(Object.values((await c.query("SELECT COUNT(*) FROM I970_DST")).rows[0])[0]);
    check(n2 === 5, "the failed load added no row", `count=${n2}`);

    // 8. localDataDir confines the files.
    const root = path.join(dir, "root");
    fs.mkdirSync(root);
    const conf = await connect({ ...base, localDataDir: root, logger: log });
    await conf.execute(unload("inside.dat"));
    check(fs.existsSync(path.join(root, "inside.dat")), "with localDataDir a relative name goes below it");
    await rejects(() => conf.execute(unload(path.join(dir, "outside.dat"))), /outside localDataDir/, "localDataDir refuses a file outside");
    check(!fs.existsSync(path.join(dir, "outside.dat")), "nothing was written outside");
    await rejects(() => conf.execute(`INSERT INTO I970_DST SELECT * FROM EXTERNAL '${out}' (ID INTEGER, NAME VARCHAR(20)) ` +
      "USING (REMOTESOURCE 'odbc' DELIMITER '|')"), /outside localDataDir/, "localDataDir refuses a load from outside");
    const n3 = Number(Object.values((await conf.query("SELECT COUNT(*) FROM I970_DST")).rows[0])[0]);
    check(n3 === 5, "the refused load added no row", `count=${n3}`);
    await conf.close();

    // 9. In a transaction: a failed load marks it failed; ROLLBACK ends it.
    await c.begin();
    await c.execute(`INSERT INTO I970_DST SELECT * FROM EXTERNAL '${out}' (ID INTEGER, NAME VARCHAR(20)) ` +
      `USING (REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '${dir}')`);
    await rejects(() => c.execute(`INSERT INTO I970_DST SELECT * FROM EXTERNAL '${path.join(dir, "missing.dat")}' ` +
      `(ID INTEGER, NAME VARCHAR(20)) USING (REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '${dir}')`), /cannot read/, "a failed load inside a transaction fails");
    check(c.transactionFailed, "the transaction is marked failed");
    await c.rollback();
    const n4 = Number(Object.values((await c.query("SELECT COUNT(*) FROM I970_DST")).rows[0])[0]);
    check(n4 === 5, "the roll-back removed the rows of the transaction", `count=${n4}`);

    // 10. FIFOs (POSIX): a writer with a pause between rows, and a reader.
    if (process.platform !== "win32") {
      const fin = path.join(dir, "in.fifo");
      execFileSync("mkfifo", [fin]);
      const w = spawn("sh", ["-c", "exec > \"$1\"; printf '6|zeta\\n'; sleep 0.5; printf '7|eta\\n'", "sh", fin], { stdio: "ignore" });
      const before = Number(Object.values((await c.query("SELECT COUNT(*) FROM I970_DST")).rows[0])[0]);
      const nf = await c.execute(`INSERT INTO I970_DST SELECT * FROM EXTERNAL '${fin}' (ID INTEGER, NAME VARCHAR(20)) ` +
        `USING (REMOTESOURCE 'odbc' DELIMITER '|' LOGDIR '${dir}')`);
      const after = Number(Object.values((await c.query("SELECT COUNT(*) FROM I970_DST")).rows[0])[0]);
      check(nf === 2 && after === before + 2, "a load from a FIFO with a pause between rows loads every row", `rowCount=${nf}`);
      w.kill();
      const fout = path.join(dir, "out.fifo");
      execFileSync("mkfifo", [fout]);
      const copy = path.join(dir, "fifo-copy.dat");
      const rd = spawn("sh", ["-c", "cat \"$1\" > \"$2\"", "sh", fout, copy], { stdio: "ignore" });
      // Register the exit listener first: the reader can exit before execute() returns.
      const readerDone = new Promise<void>((r) => rd.once("exit", () => r()));
      await new Promise((r) => setTimeout(r, 300)); // the reader opens the FIFO
      await c.execute(unload(fout));
      await readerDone;
      check(fs.readFileSync(copy, "utf8") === text, "an unload into a FIFO reaches its reader");
    }
  } finally {
    await drop(c, "DROP TABLE I970_SRC");
    await drop(c, "DROP TABLE I970_DST");
    await c.close();
    fs.rmSync(dir, { recursive: true, force: true });
    console.log(` ${label}: tables dropped, local files removed`);
  }
}

async function main(): Promise<void> {
  const hosts = (process.env.SMARTWIRE_TEST_HOSTS ?? "").split(",").filter(Boolean);
  const database = process.env.SMARTWIRE_TEST_DB ?? "";
  const user = process.env.SMARTWIRE_TEST_USER ?? "";
  const password = process.env.SMARTWIRE_TEST_PASSWORD;
  const krbUser = process.env.SMARTWIRE_TEST_KRB_USER;
  if (!hosts.length || !database || !user) throw new Error("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB and SMARTWIRE_TEST_USER");
  for (const [i, host] of hosts.entries()) {
    const label = `host ${i + 1}`;
    const base: ConnectOptions = { host, database, user, password };
    const c = await connect({ ...base, logger: log });
    const ver = String(Object.values((await c.query("SELECT system_software_version FROM _v_system_info")).rows[0])[0]);
    await c.close();
    console.log(`${label}: ${ver} (start ${new Date().toISOString()})`);
    if (krbUser) await kerberos(base, krbUser);
    else console.log("  SKIP Kerberos: SMARTWIRE_TEST_KRB_USER is not set");
    await exttab(base, label);
  }
  console.log(`\n${passed} passed, ${failed} failed, ${warnings.length} warnings`);
  process.exitCode = failed ? 1 : 0;
}

void main().catch((e) => {
  console.error("live run aborted:", e);
  process.exitCode = 2;
});

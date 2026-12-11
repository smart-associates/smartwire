// Live run against real NPS appliances (Issue #969). Not part of the offline
// suite: it needs lab systems. The hosts and the login come from the
// environment, so no lab name is in the repository:
//
//   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_DB=... \
//   SMARTWIRE_TEST_USER=... SMARTWIRE_TEST_PASSWORD=... npm run live
//
// Optional: SMARTWIRE_TEST_ROOT_CERTS="a.pem,b.pem" (one PEM per host, in
// the same order) adds a pinned-certificate TLS login.
//
// It creates I969_* objects in the test database and drops them at the end.
// The NPS 7.2 load stays small: the cancel and timeout use a host-side
// NZPLSQL loop, and the large streamed result runs only on NPS 11.

import { connect, Pool, SmartWireError, type Connection, type ConnectOptions, type Value } from "../src/index";

let passed = 0;
let failed = 0;
function check(ok: boolean, what: string, detail = ""): void {
  if (ok) passed++;
  else failed++;
  console.log(`  ${ok ? "PASS" : "FAIL"} ${what}${detail ? " -> " + detail : ""}`);
}
const show = (v: unknown): string => JSON.stringify(v, (_k, x) => (typeof x === "bigint" ? `${x}n` : Buffer.isBuffer(x) ? `hex:${x.toString("hex")}` : x));
// Every driver warning goes to the log with its time: a closed socket or a
// late cancel must be visible in the live proof, never hidden.
const quiet = { warn: (m: string): void => console.log(`  warn ${new Date().toISOString()}: ${m}`) };

async function drop(c: Connection, sql: string): Promise<void> {
  try {
    await c.execute(sql);
  } catch (e) {
    if (!/does not exist/i.test((e as Error).message)) throw e;
  }
}

const SPIN = `CREATE OR REPLACE PROCEDURE I969_SPIN(INTEGER) RETURNS INTEGER LANGUAGE NZPLSQL AS
BEGIN_PROC
DECLARE
  n ALIAS FOR $1;
  i INTEGER;
BEGIN
  i := 0;
  WHILE i < n LOOP
    i := i + 1;
  END LOOP;
  RETURN i;
END;
END_PROC`;

async function runHost(base: ConnectOptions, label: string, rootCert: string | undefined): Promise<void> {
  // 1. Connect: cleartext password, TLS with no check, the default check, a pinned certificate.
  const c = await connect({ ...base, logger: quiet });
  const ver = String((await c.query<Record<string, string>>("SELECT system_software_version AS v FROM _v_system_info")).rows[0].V);
  const major = Number(/Release (\d+)/.exec(ver)?.[1]);
  console.log(`${label}: ${ver} (start ${new Date().toISOString()})`);
  check(c.inTransaction === false, "connect with a password (cleartext)");
  const t = await connect({ ...base, securityLevel: 3, sslVerify: "none", logger: quiet });
  const tr = await t.query("SELECT 1 AS one");
  const tsock = (t as unknown as { sock: { getProtocol?: () => string; getCipher?: () => { name: string } } }).sock;
  check(tr.rows[0] !== undefined && tsock.getProtocol?.() !== undefined, "connect with TLS (securityLevel 3)",
    `${tsock.getProtocol?.()} ${tsock.getCipher?.().name}`);
  await t.close();
  try {
    const d = await connect({ ...base, securityLevel: 3, logger: quiet });
    await d.close();
    check(false, "the default certificate check refuses an unknown appliance certificate", "it connected");
  } catch (e) {
    check(/certificate check failed/.test((e as Error).message), "the default certificate check refuses an unknown appliance certificate",
      (e as Error).message.slice(0, 80));
  }
  if (rootCert !== undefined) {
    const p = await connect({ ...base, sslRootCert: rootCert, logger: quiet });
    check((await p.query("SELECT 1")).rows.length === 1, "connect with TLS and a pinned certificate (sslRootCert)");
    await p.close();
  }

  // 2. Every type, through a table (DBOS rows) and with no FROM (text rows).
  await drop(c, "DROP TABLE I969_TYPES");
  // NPS 11 has JSON, JSONB and JSONPATH. The driver announces a current
  // client version at connect (#1024), so no compatibility setting is needed.
  const json = major >= 11 ? ", J JSON" : "";
  await c.execute(`CREATE TABLE I969_TYPES (I1 BYTEINT, I2 SMALLINT, I4 INTEGER, I8 BIGINT, F4 REAL, F8 DOUBLE PRECISION,
    N38 NUMERIC(38,10), N5 NUMERIC(5,2), B BOOLEAN, D DATE, T TIME, TS TIMESTAMP, IV INTERVAL, TTZ TIME WITH TIME ZONE,
    C CHAR(4), V VARCHAR(20), NC NCHAR(5), NV NVARCHAR(20), VB VARBINARY(10)${json}) DISTRIBUTE ON RANDOM`);
  const vals: unknown[] = [-128, -32768, 2147483647, -9223372036854775808n, 16777216, 0.1,
    "-1234567890123456789012345678.9012345678", "123.45", true, "0044-03-15", "12:34:56.789", "1999-12-31 23:59:59.999999",
    "1 year 2 mons 3 days 04:05:06", "01:02:03+01:30", "ab", "x'y\\z", "żó", "日本 😀", Buffer.from([0, 0xff])];
  if (major >= 11) vals.push('{"a":1}');
  const casts = ["", "", "", "", "", "", "", "", "", "::DATE", "::TIME", "::TIMESTAMP", "::INTERVAL", "::TIMETZ", "", "", "", "", "", "::JSON"];
  const ph = vals.map((_, i) => "?" + casts[i]).join(", ");
  await c.execute(`INSERT INTO I969_TYPES VALUES (${ph})`, vals);
  await c.execute("INSERT INTO I969_TYPES (I1) VALUES (NULL)");
  const want: unknown[] = [-128, -32768, 2147483647, -9223372036854775808n, 16777216, 0.1,
    "-1234567890123456789012345678.9012345678", "123.45", true, "0044-03-15", "12:34:56.789", "1999-12-31 23:59:59.999999",
    "1 year 2 mons 3 days 04:05:06", "01:02:03+01:30", "ab  ", "x'y\\z", "żó   ", "日本 😀", Buffer.from([0, 0xff])];
  if (major >= 11) want.push('{"a":1}');
  const r = await c.query("SELECT * FROM I969_TYPES ORDER BY I1 NULLS LAST", undefined, { rowMode: "array" });
  const got = r.rows[0] as unknown as unknown[];
  const bad = want.map((w, i) => (show(w) === show(got[i]) ? "" : `${r.columns[i].name}: got ${show(got[i])} want ${show(w)}`)).filter(Boolean);
  check(bad.length === 0, `every type through a table row (${want.length} columns)`, bad.join("; "));
  check((r.rows[1] as unknown as unknown[]).every((v) => v === null), "every NULL reads as null");
  check(r.columns[6].precision === 38 && r.columns[6].scale === 10 && r.columns[16].length === 5, "column sizes (NUMERIC(38,10), NCHAR(5))",
    show(r.columns.slice(6, 7)));
  const tr2 = await c.query(`SELECT 1::BYTEINT AS a, 2::SMALLINT AS b, 9223372036854775807::BIGINT AS c, 1.5::REAL AS d,
    12345678901234567890.123456789::NUMERIC(38,9) AS e, true AS f, '2026-12-11'::DATE AS g, X'00FF'::VARBINARY(2) AS h, 'é€' AS i`,
  undefined, { rowMode: "array" });
  check(show(tr2.rows[0]) === show([1, 2, 9223372036854775807n, 1.5, "12345678901234567890.123456789", true, "2026-12-11",
    Buffer.from([0, 0xff]), "é€"]), "every type through a text row (no FROM)", show(tr2.rows[0]));
  if (major >= 11) {
    // Each JSON type takes 64000 bytes of the 65535-byte row limit, so
    // JSONB and JSONPATH each get a one-column table (DBOS rows).
    for (const [type, value, out] of [["JSONB", '{"b": [1, "ż€"]}', '{"b": [1, "ż€"]}'], ["JSONPATH", "$.a", '$."a"']]) {
      await drop(c, "DROP TABLE I969_JSON");
      await c.execute(`CREATE TABLE I969_JSON (X ${type}) DISTRIBUTE ON RANDOM`);
      await c.execute(`INSERT INTO I969_JSON VALUES (?::${type})`, [value]);
      const xr = await c.query("SELECT X FROM I969_JSON", undefined, { rowMode: "array" });
      await c.execute("DROP TABLE I969_JSON");
      check(show(xr.rows[0]) === show([out]), `${type} through a table row, with no compatibility setting`, show(xr.rows[0]));
    }
    const jr = await c.query(`SELECT '{"a":1}'::JSON AS j, '{"a":1}'::JSONB AS jb, '$.a'::JSONPATH AS jp`, undefined, { rowMode: "array" });
    check(show(jr.rows[0]) === show(['{"a":1}', '{"a": 1}', '$."a"']),
      "JSON, JSONB and JSONPATH through a text row, with no compatibility setting", show(jr.rows[0]));
  }

  // 3. Parameters with quotes, backslashes and non-ASCII text.
  const nasty = "O'Brien \\' ; -- /* ż € 日本 😀 */ ?";
  const pr = await c.query("SELECT ?::NVARCHAR(100) AS s, ? AS n, ? AS q", [nasty, -1, "'"], { rowMode: "array" });
  check(show(pr.rows[0]) === show([nasty, -1, "'"]), "parameters with quotes, backslashes and non-ASCII text round-trip", show(pr.rows[0]));
  await assertRejects(() => c.query("SELECT ?", ["a\0b"]), /NUL/, "a NUL in a parameter is refused before the send");

  // 4. A transaction: rollback, commit, and the failed-transaction rule.
  await c.begin();
  await c.execute("INSERT INTO I969_TYPES (I1) VALUES (7)");
  await c.rollback();
  const n1 = Number((await c.query<Record<string, bigint>>("SELECT COUNT(*) AS n FROM I969_TYPES WHERE I1 = 7")).rows[0].N);
  await c.transaction(async (x) => { await x.execute("INSERT INTO I969_TYPES (I1) VALUES (7)"); });
  const n2 = Number((await c.query<Record<string, bigint>>("SELECT COUNT(*) AS n FROM I969_TYPES WHERE I1 = 7")).rows[0].N);
  check(n1 === 0 && n2 === 1, "a transaction: rollback leaves nothing, commit keeps the row", `${n1} then ${n2}`);
  await c.begin();
  await c.execute("INSERT INTO I969_NO_SUCH_TABLE VALUES (1)").catch(() => undefined);
  await assertRejects(() => c.execute("INSERT INTO I969_TYPES (I1) VALUES (8)"), /aborted/, "a failed transaction refuses the next statement (25P02)");
  await assertRejects(() => c.commit(), /rolled back, not committed/, "commit() of a failed transaction throws 40000");
  const n3 = Number((await c.query<Record<string, bigint>>("SELECT COUNT(*) AS n FROM I969_TYPES WHERE I1 = 8")).rows[0].N);
  check(n3 === 0 && !c.inTransaction, "nothing of the failed transaction was committed");

  // 5. Cancel and timeout, on a host-side NZPLSQL loop.
  await c.execute(SPIN);
  let t0 = Date.now();
  const q = c.query("CALL I969_SPIN(100000000)");
  q.catch(() => undefined);
  await new Promise((res) => setTimeout(res, 500));
  await c.cancel();
  const ce = await q.then(() => undefined, (e: SmartWireError) => e);
  check(ce?.sqlstate === "57014" && !c.isClosed, "cancel() stops a running statement; the connection stays open",
    `${Date.now() - t0} ms, ${ce?.message.slice(0, 60)}, cause: ${(ce?.cause as Error)?.message}`);
  check((await c.query("SELECT 42 AS x")).rows[0]?.X === 42, "the connection is in step after the cancel");
  t0 = Date.now();
  const te = await c.query("CALL I969_SPIN(100000000)", undefined, { timeout: 700 }).then(() => undefined, (e: SmartWireError) => e);
  check(te?.sqlstate === "57014" && /query timeout/.test(te.message) && !c.isClosed, "a query timeout cancels and drains",
    `${Date.now() - t0} ms, ${te?.message.slice(0, 70)}`);
  check((await c.query("SELECT 43 AS x")).rows[0]?.X === 43, "the connection is in step after the timeout");

  // 6. Streams: an early break outside and inside a transaction.
  await drop(c, "DROP TABLE I969_NUMS");
  await c.execute("CREATE TABLE I969_NUMS (A INTEGER) DISTRIBUTE ON RANDOM");
  await c.execute("INSERT INTO I969_NUMS VALUES (1)");
  for (let i = 0; i < 13; i++) await c.execute("INSERT INTO I969_NUMS SELECT A + (SELECT MAX(A) FROM I969_NUMS) FROM I969_NUMS");
  let seen = 0;
  for await (const _ of c.stream("SELECT A FROM I969_NUMS ORDER BY A", undefined, { fetchSize: 500 })) seen++;
  check(seen === 8192, "a streamed result gives every row", String(seen));
  // An early break sends NO cancel request on any host (#816, #969: a
  // cancel that reaches a SELECT while NPS 7.2 sends its rows restarts
  // 7.2). The driver reads the rest to the 'Z'. The same small table on
  // both hosts; never a cross join on NPS 7.2.
  const cancelsBefore = c.cancelsSent;
  const sock = (c as unknown as { sock: { bytesRead: number } }).sock;
  seen = 0;
  let tBreak = 0;
  let bytesAtBreak = 0;
  for await (const _ of c.stream("SELECT A FROM I969_NUMS", undefined, { fetchSize: 1000 })) {
    if (++seen === 2500) {
      tBreak = Date.now();
      bytesAtBreak = sock.bytesRead;
      break;
    }
  }
  const cancels = c.cancelsSent - cancelsBefore;
  check(seen === 2500 && !c.isClosed && cancels === 0, "an early break sends no cancel and drains to the end",
    `8192 rows, drain ${Date.now() - tBreak} ms, ${sock.bytesRead - bytesAtBreak} bytes after the break, cancels ${cancels}`);
  if (major >= 11) {
    // NPS 11 only: a 1M-row answer (about 20 MB) is larger than every
    // buffer, so the drain must read the socket with no pause to the end.
    seen = 0;
    const t1 = Date.now();
    for await (const _ of c.stream("SELECT x.A AS A1, y.A AS A2 FROM I969_NUMS x CROSS JOIN I969_NUMS y WHERE y.A <= 128",
      undefined, { fetchSize: 1000 })) if (++seen === 10) break;
    check(!c.isClosed && c.cancelsSent === cancelsBefore, "an early break of a 1M-row answer drains it with no cancel",
      `${Date.now() - t1} ms`);
  }
  check((await c.query("SELECT 44 AS x")).rows[0]?.X === 44, "the connection is in step after the break");
  await c.begin();
  seen = 0;
  for await (const _ of c.stream("SELECT A FROM I969_NUMS", undefined, { fetchSize: 100 })) if (++seen === 10) break;
  check(c.inTransaction && !c.transactionFailed && c.cancelsSent === cancelsBefore,
    "an early break inside a transaction sends no cancel and keeps the transaction");
  await c.rollback();

  // 7. The encoding values.
  await drop(c, "DROP TABLE I969_ENC");
  await c.execute("CREATE TABLE I969_ENC (ID INTEGER, V VARCHAR(40), N NVARCHAR(40)) DISTRIBUTE ON RANDOM");
  const l9 = "€uro Š ž œ Ÿ";
  await c.execute("INSERT INTO I969_ENC VALUES (1, ?, ?)", [l9, l9]);
  await c.execute("INSERT INTO I969_ENC VALUES (2, 'caf' || chr(195) || chr(169) || ' ' || chr(197) || chr(188) || ' ' || " +
    "chr(226) || chr(130) || chr(172), 'café ż €')");
  const e9 = await c.query("SELECT V, N FROM I969_ENC WHERE ID = 1", undefined, { rowMode: "array" });
  check(show(e9.rows[0]) === show([l9, l9]), "latin9 (default) reads '€uro Š ž œ Ÿ' from VARCHAR and NVARCHAR", show(e9.rows[0]));
  const u = await connect({ ...base, charVarcharEncoding: "utf8", logger: quiet });
  const e8 = await u.query("SELECT V, N FROM I969_ENC WHERE ID = 2", undefined, { rowMode: "array" });
  check(show(e8.rows[0]) === show(["café ż €", "café ż €"]), "utf8 reads the UTF-8 bytes of a VARCHAR as 'café ż €'", show(e8.rows[0]));
  const ue = await u.query("SELECT V FROM I969_ENC WHERE ID = 1").then(() => undefined, (e: SmartWireError) => e);
  check(ue?.sqlstate === "22021" && !u.isClosed, "utf8 refuses LATIN9 bytes with an error, and the connection stays usable",
    ue?.message.slice(0, 60));
  check((await u.query("SELECT 45 AS x")).rows[0]?.X === 45, "the utf8 connection is in step after the decode error");
  await u.close();
  const l1 = await connect({ ...base, charVarcharEncoding: "latin1", logger: quiet });
  const e1 = await l1.query<Value[]>("SELECT V FROM I969_ENC WHERE ID = 1", undefined, { rowMode: "array" });
  check(e1.rows[0]?.[0] === "¤uro ¦ ¸ ½ ¾", "latin1 reads the same bytes as ISO 8859-1", show(e1.rows[0]));
  await l1.close();

  // 8. The pool.
  const pool = new Pool({ ...base, logger: quiet, max: 3 });
  const res = await Promise.all(Array.from({ length: 9 }, (_, i) => pool.query("SELECT ? AS i", [i])));
  check(res.map((x) => x.rows[0].I).join(",") === "0,1,2,3,4,5,6,7,8" && pool.size <= 3, "the pool runs 9 queries on at most 3 connections",
    `size ${pool.size}`);
  await pool.end();

  // 9. Session settings.
  const s = await connect({ ...base, logger: quiet, session: { client_application_name: "I969 node 'live'", time_zone: "Europe/Warsaw" } });
  const n = await s.query("SHOW CLIENT_APPLICATION_NAME");
  check(n.notices.join(" ").includes("I969 node 'live'"), "a session setting is applied (SHOW gives it back)", n.notices.join(" ").slice(0, 80));
  await s.close();

  for (const o of ["DROP TABLE I969_TYPES", "DROP TABLE I969_NUMS", "DROP TABLE I969_ENC", "DROP PROCEDURE I969_SPIN(INTEGER)"]) await drop(c, o);
  const left = await c.query("SELECT objname FROM _v_object_data WHERE objname LIKE 'I969%'");
  check(left.rows.length === 0, "every I969 object is dropped", show(left.rows));
  await c.close();
}

async function assertRejects(f: () => Promise<unknown>, re: RegExp, what: string): Promise<void> {
  try {
    await f();
    check(false, what, "no error");
  } catch (e) {
    check(re.test((e as Error).message), what, (e as Error).message.slice(0, 70));
  }
}

async function main(): Promise<void> {
  const hosts = (process.env.SMARTWIRE_TEST_HOSTS ?? "").split(",").filter(Boolean);
  // The test database has no default: its name is a lab detail and stays
  // out of the repository.
  const database = process.env.SMARTWIRE_TEST_DB;
  if (!hosts.length || !database || !process.env.SMARTWIRE_TEST_USER || process.env.SMARTWIRE_TEST_PASSWORD === undefined) {
    console.log("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD");
    process.exit(2);
  }
  const certs = (process.env.SMARTWIRE_TEST_ROOT_CERTS ?? "").split(",");
  for (const [i, host] of hosts.entries()) {
    const label = `host ${i + 1}`;
    try {
      // The client name marks the sessions of this run in the server logs.
      await runHost({ host, database, user: process.env.SMARTWIRE_TEST_USER, session: { client_application_name: "I969 node live" },
        password: process.env.SMARTWIRE_TEST_PASSWORD }, label, certs[i] || undefined);
    } catch (e) {
      check(false, `${label}: the run stopped at ${new Date().toISOString()}`, (e as Error).stack ?? String(e));
    }
  }
  console.log(`\n${passed} passed, ${failed} failed`);
  process.exit(failed ? 1 : 0);
}

void main();

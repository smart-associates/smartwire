---
name: smartwire-jdbc
description: Smart Associates open-source pure-Java JDBC driver for IBM® Netezza® (NPS) — no ODBC, no manual nzjdbc.jar. Use when building/continuing the JDBC driver or connecting a JVM tool (DBeaver, Trino, Spark, Spring Boot) to Netezza. Driver #1 of the native-drivers program; implements the wire protocol in ../smartwire-drivers-program/PROTOCOL.md, announcing as ODBC (the universal client type).
---
# SmartWire JDBC Driver (Smart Associates) — `biz.smart-associates:smartwire-jdbc`

Driver #1 of the native-drivers program. Pure-Java Type 4 JDBC driver, no
JNI, no OS-level ODBC: drop the jar on the classpath and
`DriverManager.getConnection("jdbc:smartwire://host:5480/db")`. The strategic
unlock — DBeaver, Trino, Spark, Flink, Spring Boot, any JVM/Scala tool —
because today they force a manual `nzjdbc.jar` download from IBM.

## Design decisions (locked)
- **Announce ODBC (client type 2) — the universal client type (#107).** Type 3 gets Kerberos GSS
  without an AP-REP; ODBC gets sendauth with a verified AP-REP. The driver rewrites
  `REMOTESOURCE 'jdbc'`/`'dotnet'` to `'odbc'` (`remoteSourceRewrite=false` turns it off). One code path for
  NPS 7 and NPS 11: external tables, the ANALYZE
  prepare, and decoding all work with no version detection. See the program
  `PROTOCOL.md`.
- **Reference:** independent implementation. Produces identical wire bytes
  to the verified nzgo (`../smartwire-go/driver-src/`) and nzpy
  (`../smartwire-python/`) forks, verified against them; no source was
  copied from either. ("Ported
  byte-for-byte" previously appeared here and was misread as code reuse.)
- **URL:** `jdbc:smartwire://host[:port]/database[?user=&password=&securityLevel=0]`.
- **Group/artifact:** `biz.smart-associates:smartwire-jdbc` (Maven Central target).

## Build increments (honest status)
- **Increment 0 — DONE & tested (this commit):**
  - `SmartWireDriver` registers with `DriverManager`, accepts `jdbc:smartwire:`
    URLs, parses host/port/db/user/password/securityLevel (self-tested).
  - `proto/Wire.java` — all verified wire constants incl. the client-type
    enum and the universal ODBC client type.
  - `proto/Latin9.java` — LATIN9 (ISO 8859-15) CHAR/VARCHAR decoder,
    unit-tested (`€uro Š ž œ Ÿ` round-trips; run its `main`).
  - `connect()` parses the URL then throws a clear "next increment"
    `SQLFeatureNotSupportedException` — no pretending.
- **Increment 1a — DONE & tested live:** `proto/NpsConnection` — socket +
  version negotiation + secure-session + HSV2 handshake (announce JDBC
  type 3) + auth (MD5 on NPS 7.2 / SHA256 on NPS 11.2) → ReadyForQuery.
  Verified live on the NPS 7.2 lab appliance (CP_VERSION 3, MD5) AND the NPS 11.2 lab appliance (CP_VERSION 5,
  SHA256) via `src/test/java/LiveConnectTest.java`. Exact bytes in
  `HANDSHAKE.md`.
- **Increment 1b — DONE & tested live:** query channel. Row-channel messages
  are framed `[control byte][4-byte marker][int32 length][body]` (Z has
  len=0) — verified by raw wire capture. `NpsConnection.query()` decodes
  `T`(row descriptor: name+OID per column) and `D`(null-bitmap + length-
  prefixed values) into a `Result`. IMPORTANT correction discovered in
  increment 3: only FRONTEND-COMPUTED rows (literals, version()) use the
  PG-style 'D' format — real table scans stream dbos 'X'/'Y' tuples (see
  increment 3). Charset: the bootstrap `set nz_encoding to 'utf8'` makes
  all 'D'-format text return UTF-8 (verified by capture); dbos tuples keep
  the STORED encoding regardless (CHAR/VARCHAR=LATIN9, N-types=UTF-8). Full JDBC front-end wired:
  `SmartWireConnection`/`SmartWireStatement`/`SmartWireResultSet`/`SmartWireResultSet-
  MetaData` (+ generated `UnsupportedResultSet` base of honest throws), and
  `SmartWireDriver.connect()` returns a live connection. E2E via
  `DriverManager.getConnection()` on NPS 7.2 (CP_VERSION 3, MD5) AND NPS 11.2
  (CP_VERSION 5, SHA256): `getInt`/`getString`/`getObject`→`BigDecimal`/
  `wasNull()` + metadata all correct; `café €` (varchar) and `数据 €`
  (nvarchar) round-trip. Test: `src/test/java/JdbcE2E.java`.
- **Increment 2 — DONE & tested live:** `PreparedStatement` with
  injection-safe client-side interpolation (quotes doubled, backslash left
  literal — the complete defence on NPS; hostile input `o'brien; DROP TABLE
  x--` round-trips as inert data on both gens).
- **Increment 3 — DONE & tested live (all four parts):**
  - **dbos tuples ('X'/'Y')**: real table scans do NOT use the PG 'D'
    format — they stream little-endian DBOS engine tuples (null bitmap at
    rec offset 2 LSB-first by PHYSICAL field, fixed fields by byte offset,
    varying fields walked via even-padded uint16 length prefixes). Full
    type matrix E2E'd both gens: int1/2/4/8, float4/8, numeric ≤4 words
    (LE words MSW-first two's complement → BigDecimal), bool, date/time/
    timestamp/interval/timetz, char/varchar (LATIN9 — STORED encoding,
    session nz_encoding does not apply to dbos), nchar/nvarchar (UTF-8).
    #1063: json/jsonb/jsonpath decode as UTF-8, else LATIN9 (no fixed wire
    encoding on NPS 11.2); property `json_encoding` (auto, utf8, latin9).
    #956: the property `char_varchar_encoding` (latin9 default, latin1, utf8;
    smartwire-python spellings) sets the decode of dbos CHAR/VARCHAR bytes;
    utf8 refuses bytes that are not UTF-8 with 22021. 'D' rows stay UTF-8.
  - **External tables** (`REMOTESOURCE 'jdbc'`) both directions incl. log
    files; NUL-in-path gotcha fixed. Unload+reload round-trip with
    international data, both gens.
  - **TLS** (securityLevel 2/3): 'S' → HSV2_SSL_CONNECT → in-place socket
    upgrade. MUST use X509ExtendedTrustManager (plain X509TrustManager gets
    wrapped with JDK algorithm-constraint checks that reject NPS 7's weak
    self-signed certs). Levels 2+3 live on both gens.
  - **DatabaseMetaData**: getCatalogs/getSchemas/getTables/getColumns
    (FORMAT_TYPE → java.sql.Types with size/scale/nullability)/
    getPrimaryKeys (contype='p', CONSEQ order)/getTypeInfo, from
    _v_database/_v_schema/_v_table/_v_view/_v_relation_column/
    _v_relation_keydata — DBeaver can browse the tree. Also real
    executeUpdate counts from command tags ("INSERT 0 5"/"UPDATE 3").
  - **SmartWireCatalog** (`conn.unwrap(SmartWireCatalog.class)`, also on a
    pooled handle): the queries and the DDL rules come from the shipped
    copy of `catalog-queries.json` (data, byte-equal in every driver).
    `getDdl(kind, schema, name)` for table, view, procedure, synonym,
    sequence and external_table. `exportDdl(schema, database, objects)`
    gives a whole schema in the `ddl.export` order of the file (six kinds;
    no functions, aggregates, libraries or materialized views); a missing
    schema is 42704, a refused object stops the export and is named.
    Lists as in-memory `ResultSet`s with lower-case column names:
    `getTableSizes`, `getSessions`, `getRunningQueries`, `getQueryHistory`,
    `getUsers`, `getGroups`, `getGroupMembers`, `getFunctions`,
    `getAggregates`, `getObjects`, `getPlainViews`, `getExternalTable`, and the generic
    `catalogQuery(key, params)`. Example:
    `cat.getTableSizes(null, "ADMIN", null, false)`. Offline test:
    `CatalogExtTest`; reader: `CatalogQueries.java`.
    Names (CATALOG-AND-LOAD.md 5.1): every named method folds a plain name
    and a plain LIKE pattern with the `identifier_folds` rows of the file,
    by the server's identifier_case (read once per connection with the
    query `identifier_case`; unknown is an error). A double-quoted name keeps
    its case (`""` is one quote). Example: `cat.exportDdl("admin", null,
    null)` exports ADMIN. The fold works per character (`straße` gives
    `STRAßE`). `catalogQuery` and `DatabaseMetaData` do not fold.
    `getIdentifierCase()` and `foldName(name)` are public. #944: a raw
    catalog field with a `;` outside a literal, unterminated text, a final
    `--` comment, or `END_PROC` in a procedure body is refused (0A000); the
    lexer nests block comments. A NULL in a `{f:literal}` or `{f:ident}`
    placeholder is an error. Offline test: `CatalogB1Test`; live:
    `CatalogB1E2E`.
  - **Section 6 small API**: `SmartWireSession.transaction(work)` (COMMIT
    at the end, ROLLBACK when the work throws, 40000 after a failed
    statement; nesting, an open transaction and commit/rollback/
    setAutoCommit/COMMIT text inside are 25000; a pooled work gets the
    handle), `SmartWireDataSource.setOnConnect(hook)` (a failure or an open
    transaction closes the connection) and
    `SmartWireStatus.getStatusMessage()` (the last command tag). callproc is
    `CallableStatement`, rownumber is `ResultSet.getRow()`. No pool stats:
    the driver has no pool. Offline test: `SmallApiB1Test`.
  - **Bulk load (CATALOG-AND-LOAD.md section 7)**: `SmartWireLoad`
    (`conn.unwrap(SmartWireLoad.class)`) has `loadRows(table, rows, options)`
    and `loadCsv(table, path, csvOptions)`. One external-table INSERT reads a
    private temporary file (directory 0700, file 0600, always deleted). The
    count comes from the INSERT tag; MAXERRORS is `maxErrors + 1`. The
    rules come from `bulk-load.json` in the jar (a byte-equal copy of
    `smartwire-drivers/bulk-load.json`). `WireConnection.FileLoad` serves
    only that file once, refuses an unload and a log outside the work
    directory. After a timeout the driver drains to 'Z' before the delete.
    Example: `load.loadRows("orders", rows, new SmartWireLoad.Options()
    .columns("id", "name"))`. Offline tests: `BulkLoadB2Test` (with the
    fake server `LoadNps`) and `CrLineEndB2Test`. Live test:
    `BulkLoadB2E2E` (both appliances).
  - **Error-drain fix**: on server 'E' consume to ReadyForQuery before
    throwing — otherwise every later statement on the connection reads the
    previous statement's responses (one-off desync found live).
- **Increment 4 — GATED:** signed publish to Maven Central. Everything is
  ready except the act of publishing — do NOT publish until the user
  explicitly says so (nothing outside our GitHub).
- **DBeaver self-registration (issue #9) — DONE & tested:** `Cli.java`
  (Main-Class, zero new dependencies) adds `--install-dbeaver` /
  `--uninstall-dbeaver` / `--version` / `--help` to the same jar.
  `DbeaverPaths`/`DriversXmlEditor`/`DbeaverProcessCheck` do the per-OS
  config discovery, idempotent DOM upsert (never touches DBeaver's bundled
  `id="netezza"` entry), and the running-DBeaver refusal (self-match false
  positive caught and fixed: our own `--dbeaver-config`/`--install-dbeaver`
  flags contain the substring "dbeaver"). Equivalent no-Java setup scripts
  ship in `setup/` (`setup-dbeaver.sh` for macOS/Linux via python3 with a
  perl fallback, `setup-dbeaver.ps1` for Windows PowerShell 5.1+) — all
  three verified to produce identical driver attributes via
  `setup/tests/compare-implementations.sh`. Tests:
  `src/test/java/biz/smartassociates/smartwire/jdbc/DbeaverInstallerTest.java`.

## Build / test
```bash
javac -encoding UTF-8 -d target/classes $(find src -name '*.java')
java -cp target/classes biz.smartassociates.smartwire.jdbc.proto.Latin9   # unit self-test
```
(Maven `pom.xml` is present for the eventual Central publish; plain javac
suffices for now — zero runtime deps.)

## Acceptance bar (from the program)
Connect + query + params on NPS 7.2 AND NPS 11; multilingual round-trip
(incl. LATIN9 CHAR/VARCHAR); external tables both gens; injection-safe
params; container-safe connect. Lab: the NPS 7.2 lab appliance <appliance-1>, the NPS 11.2 lab appliance
nzhost2.smart.lab; the lab admin login (local config only).

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

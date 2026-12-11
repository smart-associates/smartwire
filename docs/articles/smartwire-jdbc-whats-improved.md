# SmartWire JDBC: one jar, working transactions, and results that do not eat your heap

IBM ships its Netezza JDBC driver as a closed binary behind a support login, so we cannot say how it is built, and we make no claims about it. We wrote SmartWire JDBC from the published wire protocol, with no IBM code and no decompiled binary. This post covers what it does and what we measured, on NPS 7.2 and NPS 11.2.

## One jar, no setup per tool

SmartWire JDBC is a pure Java driver: no ODBC, no native library and no dependencies. It registers itself through standard JDBC service discovery, so DBeaver, DataGrip, Spark, Flink, Trino and Spring Boot find it without a `Class.forName` call or a driver class typed into a dialog. The same jar logs in to NPS 7.2, which uses MD5, and to NPS 11.2, which uses SHA-256, with no flag. For DBeaver, `java -jar smartwirejdbc.jar --install-dbeaver` writes the driver entry for the current user, including the *Allow Empty Password* setting that you need for Kerberos. It refuses to run while DBeaver is open, because DBeaver would overwrite the change on exit.

## Windows single sign-on, also under Credential Guard

On a domain-joined Windows machine with Credential Guard, Java's own Kerberos support fails, because the session key stays inside a protected enclave. Our driver falls back to a small helper that calls the Windows SSPI. Windows builds the token inside the enclave, and only the opaque token reaches Java. DBeaver connects with an empty password field, with no MIT Kerberos and no `kinit`. The installers also write a missing `krb5.ini` from the machine's own domain membership.

## Transactions that mean what they say

With `setAutoCommit(false)`, the driver sends `BEGIN` before your first statement and `COMMIT` or `ROLLBACK` when you ask. Netezza has a trap here: after an error inside a transaction, it ignores later statements and answers `COMMIT` with the word "COMMIT" while it rolls back. The driver marks the transaction failed at the first error. Later statements throw SQLSTATE 25P02, and `commit()` rolls back and throws 40000, so lost work never reads as committed. If the connection breaks during `COMMIT`, nobody can know the outcome, and the driver says so with SQLSTATE 08007 and does not guess.

## Large results in a small heap

A result set reads rows from the socket in batches of the fetch size, 1000 rows by default. In our offline test, the driver reads 1,000,000 rows with the JVM limited to 64 MB (`-Xmx64m`), and no `OutOfMemoryError` occurs. On NPS 11.2, a read of 1,000,000 INT8 rows peaked at 24 MB of heap at `-Xmx64m` and gave the correct sum. Our own earlier build, which held the whole result, ran out of memory at that limit. `setMaxRows(n)` also limits the result on the server: in DBeaver, which asks for 200 rows per editor query, a table of about a billion rows returned 200 rows in 166 ms with 5 MB of heap.

## Fast batch inserts, on request

Set `batchExternalTable=true` and a batch of `INSERT ... VALUES (?, ...)` loads through one external table. For 10,000 rows in one transaction, it took 0.22 s on NPS 11.2 where the plain loop took 83.5 s, and 0.24 s on NPS 7.2 where the loop took 274.9 s. One bad row loads nothing and throws `BatchUpdateException` with the server's reason. The property is off by default.

## Cancel and timeouts that keep NPS 7.2 up

A client that closes its socket during a query makes NPS 7.2 restart. `cancel()` and `setQueryTimeout` therefore send the real Netezza cancel request and read the answer to the end. The driver closes the socket only if that fails. In our live tests on both generations, NPS 7.2 stayed online.

## Security you can check

TLS runs at `securityLevel` 2 and 3, including the old self-signed appliance certificates. A "no TLS" answer is fatal when you configured verification. On NPS 7.2, which has no forward secrecy, the driver logs one warning per connection, and `requireForwardSecrecy=true` refuses the session. If a current JDK has disabled the RSA suites that NPS 7.x needs, the error names that cause and the documented fix. `localDataDir` confines the files that a server can name in an external-table load. Prepared statements bind values safely, and an unknown connection property is an error and not a silent cleartext session.

## What we tested

The tests are in [`smartwire-drivers/smartwire-jdbc/src/test`](../../smartwire-drivers/smartwire-jdbc/src/test): more than a hundred offline test classes, which run against a fake server with no appliance, and more than fifty live classes (`*E2E`), which we run on NPS 7.2 and NPS 11.2. The classes are plain Java with a `main` method, because the shipped jar has no dependencies and we did not want a test framework that an offline build must download. `./run-tests.sh` runs the offline set, and `./run-tests.sh --live` adds the live set when you point it at an appliance.

**Security.** TLS: the TLS 1.2 minimum, a "no TLS" answer when you asked for TLS, and the warning and refusal for a session without forward secrecy (`TlsFloor179Test`, `TlsStripTest`, `ForwardSecrecy134Test`). Certificate checks ran live against both generations after we replaced the expired factory certificates, with the cases that must be refused as well as the ones that must connect ([`jdbc-tls-verify-rotated-certs.log`](../../packaging/proof/transcripts/jdbc-tls-verify-rotated-certs.log)). Kerberos: the driver insists on the server's proof of identity (`KerberosMutualAuthTest`), and the live logins, including the Credential Guard host, are in [`jdbc-kerberos.log`](../../packaging/proof/transcripts/jdbc-kerberos.log) and [`windows-sspi-sso.log`](../../packaging/proof/transcripts/windows-sspi-sso.log). Bound values: `SmartWirePreparedStatementLiteralTest` and `NestedComment185Test`. Files that the server names: `..`, an absolute path, a symbolic link and a sibling directory with the same prefix are all refused under `localDataDir` (`ExtTabPathTest`, `ExtTabLinkTest`, `ExtTabParentSwap122Test`). Malformed answers from the server end in SQLSTATE 08006 and a closed connection, never in wrong rows (`Hostile740Test`, `ServerLengthBoundsTest`).

**Stability and the NPS 7.2 restart.** `CancelDrainE2E` proves on both appliances that a query timeout and `Statement.cancel()` send the cancel request, read the answer to its end and keep the connection open. Its slow statement is a small procedure loop with no table data, on purpose: we do not put heavy load on an NPS 7.2 that a mistake could restart. `Oom473E2E` runs on NPS 11.2 only and fills a 64 MB heap with a result of 2,097,152 rows of 100-character text. The driver cancels, reads the rest of the answer, and the next query works on the same connection. Transactions have offline and live tests (`Transactions140Test`, `TransactionsE2E`), and so does a commit whose answer was lost (`Commit249Test`).

**Memory.** `Stream816Test` runs in a JVM started with `-Xmx64m` and reads 1,000,000 rows. The build fails if that test fails. The live figure of 24 MB above comes from the recorded proof in issue #816.

**Data types.** Our differential test sends one set of edge values through the JDBC, Python and Go drivers and compares each value with the SQL literal that created it: the integer types, NUMERIC up to 38 digits, REAL, DOUBLE PRECISION, BOOLEAN, CHAR, VARCHAR, NCHAR, NVARCHAR, DATE, TIME, TIME WITH TIME ZONE, TIMESTAMP, INTERVAL and VARBINARY. JDBC tests add what the API layers on top: the `java.time` classes, the `Calendar` overloads and BC values (`Temporal359E2E`), timestamps in a daylight-saving gap and ST_GEOMETRY as `byte[]` (`Read792E2E`), extreme floating-point values (`Float268E2E`, `Float507E2E`), binary data (`Binary331E2E`, `Binary354E2E`), and the stream, `Clob` and `Blob` methods (`Lob403E2E`).

**Encodings and locales.** The N setters write NVARCHAR values that read back equal (`NString479E2E`). A value that becomes SQL text never uses the digits of the JVM's default locale: under an Arabic or Thai locale the old code wrote digits that NPS refused (`Locale474Test`, `Locale474E2E`).

**Load and unload.** External-table load and unload run live (`ExtTabE2E`). An unload does not replace an existing file unless you ask for it (`Unload656E2E`), and a load log that the server places outside `localDataDir` is not written and does not fail a load that the server has already committed (`LogOutside350Test`). The batch fast path is `Batch184E2E`, and it also produced the timings above.

**Catalog and metadata.** These are the `DatabaseMetaData` calls that DBeaver and other JDBC tools use to draw the object tree, and each one has a live test: `getSchemas`, `getTables`, `getColumns` and `getTypeInfo`, also for a database other than the connected one (`MetaE2E`, `MetaCatalogE2E`, `Meta505E2E`); primary and foreign keys (`Meta347E2E`, `Meta228E2E`); `getTablePrivileges` (`Privs423E2E`); and `getProcedures` with `CallableStatement` (`CallableE2E`). `Escape400E2E` runs every `{fn ...}` escape function that the driver lists in its metadata, so a function the driver advertises is one that NPS can run.

The overview for all drivers is in [What we tested](../what-we-tested.md).

## What it does not do yet

Scrollable cursors and updatable result sets are missing, and each missing method throws an exception that names it. You never get a silent wrong answer in their place.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

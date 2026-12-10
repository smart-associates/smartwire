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

Set `batchExternalTable=true` and a batch of `INSERT ... VALUES (?, ...)` loads through one external table. For 10,000 rows in one transaction, it took 0.22 s on NPS 11.2 where the plain loop took 83.5 s, and 0.24 s on NPS 7.2 where the loop took 274.9 s. One bad row loads nothing and throws `BatchUpdateException` with the server's reason. The property is off by default in this release.

## Cancel and timeouts that keep NPS 7.2 up

A client that closes its socket during a query makes NPS 7.2 restart. `cancel()` and `setQueryTimeout` therefore send the real Netezza cancel request and read the answer to the end. The driver closes the socket only if that fails. In our live tests on both generations, NPS 7.2 stayed online.

## Security you can check

TLS runs at `securityLevel` 2 and 3, including the old self-signed appliance certificates. A "no TLS" answer is fatal when you configured verification. On NPS 7.2, which has no forward secrecy, the driver logs one warning per connection, and `requireForwardSecrecy=true` refuses the session. If a current JDK has disabled the RSA suites that NPS 7.x needs, the error names that cause and the documented fix. `localDataDir` confines the files that a server can name in an external-table load. Prepared statements bind values safely, and an unknown connection property is an error and not a silent cleartext session.

## What it does not do yet

Scrollable cursors and updatable result sets are missing, and each missing method throws an exception that names it. You never get a silent wrong answer in their place.

---

*IBM® and Netezza® are trademarks or registered trademarks of International Business Machines Corporation. Smart Associates is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*

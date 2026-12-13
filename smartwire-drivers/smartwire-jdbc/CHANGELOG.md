# smartwire-jdbc changelog

## 0.2.15 (December 2026)

- **Added: the batch fast path is automatic.** A `PreparedStatement` batch of
  a plain `INSERT ... VALUES (?, ...)` with 1000 rows or more loads through one
  external table. New properties: `batchLoad` (default `true`) and
  `batchLoadThreshold` (default 1000). `batchExternalTable=true` stays as the
  old name for a threshold of 1. Every value the fast path cannot store exactly
  still runs the row-by-row loop. Measured, 5000 rows in one transaction on
  NPS 11.2: 62 s loop, 1.4 s fast path.

- **Fixed: bulk load rules 8, 11, 14, 16, 18 and 19 of CATALOG-AND-LOAD.md
  7.5.** An exception message of a load holds no part of a field value (no
  year, no character, no server reason). The reader of `bulk-load.json`
  refuses an unknown `type_rules` stat or template name and an unknown
  `using_options` placeholder, on active rows only. The drain after an error
  frame reads an `e` log file, an `x` parser abort and a late `l` file request
  by their own layouts to `Z` (the late request gets the error frame). A load
  that the driver fails after the INSERT ran, in the caller's open
  transaction, marks the transaction failed: COMMIT throws and ROLLBACK works.
- **Added: bulk load, `SmartWireLoad.loadRows` and `loadCsv`
  (CATALOG-AND-LOAD.md section 7).** `conn.unwrap(SmartWireLoad.class)`
  loads rows or a CSV file through one external-table INSERT from a private
  temporary file. The count comes from the command tag. `maxErrors` sets the
  number of bad rows that the load may leave out, and a load never drops a
  row in silence. The rules come from `bulk-load.json` in the jar. Example:
  `load.loadCsv("orders", Path.of("/data/orders.csv"))`. See the README
  section "Bulk load".
- **Fixed: a CR did not end a `--` comment in the SQL scanners
  (CATALOG-AND-LOAD.md 5.1 rule 9).** NPS ends a `--` comment at the first
  CR or LF. The driver scanners stopped only at LF. So a `?` or a `'` after
  `--c\r` was read wrong: the placeholder count, the JDBC escapes, the
  transaction keywords, the DATESTYLE check, the row limit and the
  REMOTESOURCE rewrite. Now every scanner stops at CR or LF.
- **Changed: a log file of the server that the driver cannot write is
  discarded with a WARNING, also when the write fails after the open.**
  Before, a failed write stopped the read of the answer.

- **Changed: catalog names follow SQL (CATALOG-AND-LOAD.md 5.1).** Each named
  method of `SmartWireCatalog` (the lists, `getExternalTable`, `getDdl`,
  `getDdlStatements` and `exportDdl`) folds a plain name and a plain LIKE
  pattern to the identifier case of the server. Example:
  `cat.exportDdl("admin", null, null)` exports ADMIN, and
  `cat.exportDdl("\"admin\"", null, null)` is 42704. A name in double
  quotes keeps its case. Before, a lower-case name found nothing. New:
  `getIdentifierCase()` and `foldName(name)`. `catalogQuery` and
  `DatabaseMetaData` do not fold.
- **Fixed: unsafe catalog text in DDL (#944).** A column default, a view
  definition or a procedure body with a `;` outside a literal, text that
  does not end, a final `--` comment, or `END_PROC` in a body is refused
  with 0A000. A NULL in a field that the DDL needs as a name or a literal is
  an error. Before, a NULL gave the name `"null"`.
- **Added: `SmartWireSession.transaction(work)`, `SmartWireDataSource.setOnConnect`
  and `SmartWireStatus.getStatusMessage()` (CATALOG-AND-LOAD.md section 6).**
  See the README section "Transactions, onConnect and the command tag".
- **Faster: SELECT * over many column types is 2.0 times faster.** On a real
  appliance (1,500,160 rows of int, bigint, numeric, double, varchar,
  nvarchar, date, timestamp and boolean) the read took 6.0 s, not 12.2 s, and
  used 5.3 s of CPU, not 15.3 s. The cost was per-value work: `String.format`
  for each date, time and timestamp, a regex and two new calendars for each
  `getDate` and `getTimestamp`, and a `BigInteger` for each NUMERIC. A
  narrow `SELECT id` was already at 3.1 s (the appliance rate) and does not
  change. No returned value, type or error changed.
- **Added: catalog lists, external-table DDL and the DDL export
  (CATALOG-AND-LOAD.md sections 3 to 5).** `SmartWireCatalog` (from
  `conn.unwrap(SmartWireCatalog.class)`) has new methods. Each list is an
  in-memory `ResultSet` with the lower-case column names of
  `catalog-queries.json`:
  `getTableSizes`, `getSessions`, `getRunningQueries`, `getQueryHistory`,
  `getUsers`, `getGroups`, `getGroupMembers`, `getFunctions`,
  `getAggregates`, `getObjects`, `getPlainViews` and `getExternalTable`,
  plus the generic
  `catalogQuery(key, params)`. Example:
  `cat.getQueryHistory("ETL%", null)`.
- `getDdl("external_table", schema, name)` gives `CREATE EXTERNAL TABLE`
  with every option of the catalog. A fixed-length or compressed external
  table is 0A000.
- `exportDdl(schema, database, objects)` gives the DDL of a whole schema in
  the order of the file: sequences, tables, external tables, views,
  procedures, synonyms. Functions, aggregates, libraries and materialized
  views are not exported. A schema that does not exist is 42704. An
  object that a rule refuses stops the export, and the error names it.
  Example: `cat.exportDdl("ADMIN", null, List.of("table", "view"))`.
- **Fixed: the close of a pooled handle gave HYT00 or no error at random
  when `abort()` came during a failed cleanup.** Both sent the one
  `connectionErrorOccurred` event, and `close()` threw only when its own
  event went out first. Now `close()` always throws the error of its own
  failed cleanup. It does not throw only when the connection was broken
  before the close started. The event stays once only.

## 0.2.14 (December 2026)

- No change of the driver code. The jar no longer holds a copy of `pom.xml` and `pom.properties` (`META-INF/maven`), so a change of a build plug-in version does not change the jar.
- Build: maven-source-plugin 3.4.0, maven-javadoc-plugin 3.12.0, maven-gpg-plugin 3.2.8 (release profile only).

## 0.2.13 (December 2026)

- **Fixed: a cancel request could reach the server after the end of the
  statement (#1064).** In a transaction NPS then aborts the transaction, and
  NPS 11.2 sends a late error. The driver read that error as the answer of
  the next statement, so each later statement read the answer of the
  statement before it. The query timeout and `cancel()` now hold the cancel
  request while the driver reads bytes that are already here; the end of
  the answer voids it. The driver sends a held cancel after a read that
  finds no byte for 5 ms, after 8 MiB or 1 s of reads, or after 30 s. When
  a cancel still crosses the end of the answer, the driver reads the late
  error (it waits at most 0.5 s), fails the call with 57014, marks the
  transaction failed and keeps the connection. `commit()` then throws
  40000. A timeout between the BEGIN of the driver and the statement sends
  no cancel request, and the statement is not sent.
- **Fixed: `close()` could close the socket under a metadata query
  (#1076).** Metadata calls, `commit()`, `rollback()`, `getSchema()` and
  the other connection-level queries are now runs, as a statement is.
  `close()` and `abort()` from another thread, the close of a pooled
  connection and the close of a pooled handle send a cancel request and
  read the answer before they go on. NPS 7.2 restarts when a client closes
  its socket under a running query.
- **Changed: JSON, JSONB and JSONPATH values decode as UTF-8, else LATIN9
  (#1063).** NPS 11.2 sends these values in LATIN9 when every character
  exists in LATIN9, and in UTF-8 otherwise. Before, a LATIN9 value with an
  accent failed with 22021. The new connection property `json_encoding`
  (`auto`, `utf8`, `latin9`) forces one decode. With `auto`, a LATIN9 value
  whose bytes are also valid UTF-8 reads as the UTF-8 text.
- **Added: DDL reconstruction (#956).**
  `connection.unwrap(SmartWireCatalog.class)` gives `getDdl`,
  `getDdlStatements` and `getDdlKinds` for a table, view, procedure, synonym
  and sequence. The queries and the DDL rules come from the shipped copy of
  `catalog-queries.json`, the file that every SmartWire driver uses.
- **Changed: the contact address** in the blog pages of the driver folder
  is `smartwire-support@smart.associates` (#936).

## 0.2.12 (December 2026)

- **Changed: the Maven name and description.** They now name the two
  supported server product lines, as the README does.
- **Fixed: a login with an unknown user gave SQLSTATE 08001 (#1038).** NPS
  asks for Kerberos when it does not know the user. When the caller did not
  ask for Kerberos, the driver now gives SQLSTATE 28000 (invalid
  authorization). A wrong password still gives 28P01.
- **Fixed: JSON, JSONB and JSONPATH columns had the type name OTHER
  (#1044).** `ResultSetMetaData` now gives the names `JSON`, `JSONB` and
  `JSONPATH`, the JDBC type `LONGNVARCHAR` and the class
  `java.lang.String`. `getColumns` gives the same JDBC type. `getTypeInfo`
  lists each JSON type only on an NPS release that has it (11.x); the list
  of NPS 7.2 does not change.
- **Added: `SmartWireDataSource` and `SmartWireConnectionPoolDataSource`
  (#989).** They implement `javax.sql.DataSource` and
  `javax.sql.ConnectionPoolDataSource`, with the JDBC bean properties
  (`serverName`, `portNumber`, `databaseName`, `user`, `password`), a `url`
  form and `setProperty` for every connection property. The close of a
  pooled logical handle closes its statements (an open result set is read
  to its end), rolls back an open transaction and sets auto-commit on.
  The close waits for a statement that runs on another thread, and it
  never sends COMMIT. It restores read-only, catalog, schema and
  `ApplicationName` when the handle changed them through the `Connection`
  API. The driver reads the catalog and the schema from the server before
  the first change, and it restores them together. It restores read-only
  last, because NPS refuses `SET CATALOG` and `SET SCHEMA` in a read-only
  session. When a statement runs on another thread, the close cancels it
  and waits for its end. When the statement does not end in time, the
  close throws HYT00 and the physical connection is broken. After a failed
  cleanup, `close()` throws the error, and `getConnection()` refuses new
  handles with 08003. A listener gets one `connectionErrorOccurred` event
  for each physical connection. A statement or metadata object of a closed
  handle refuses every call with 08003 (reviews of PR #1031).
- **Fixed: NPS 11.2 refused JSON, JSONB and JSONPATH columns (#1024).** The
  driver now sends `SET CLIENT_VERSION = 'Release 12.0.5.0'` as the first
  session statement. NPS 11.2 then sends these types as text. NPS 7.2
  accepts the statement.
- **Changed: `java -jar smartwirejdbc.jar` prints a useful help.** It says
  how to use the jar as a JDBC driver (Maven coordinates, driver class,
  URL, the most-used properties), then the DBeaver commands. `--version`
  prints the driver, JDBC and Java versions. A double-click on the jar
  shows the help in a dialog. An unknown argument exits with code 2.
- **Added: batches on `CallableStatement` (#989).** `{call ...}` batches run
  each call in order; each element counts as `SUCCESS_NO_INFO`. A failed
  call, a REFTABLE result and the `{? = call ...}` form give
  `BatchUpdateException` or SQLSTATE 0A000.
- **Fixed: invalid UTF-8 in NCHAR, NVARCHAR, JSON and text rows is an error
  (#996).** Before, the driver put U+FFFD in place of the bytes with no
  error. Now the statement fails with SQLSTATE 22021, and the message names
  the column and the type. The driver reads the answer to its end first, so
  the connection stays open, and the transaction rule of #956 applies.
- **Added: the connection property `char_varchar_encoding` (#956).** The
  values are `latin9` (the default and the behaviour before), `latin1` and
  `utf8`, with the spellings of `smartwire-python`. The property sets how
  the driver decodes the stored bytes of a CHAR or VARCHAR value of a table
  row. On the UTF-8 session the server sends these bytes as they are stored
  (LATIN9), and it sends a row with no table as UTF-8 (measured on NPS 7.2
  and 11.2). With `utf8`, bytes that are not valid UTF-8 fail the read with
  SQLSTATE 22021, and the connection stays open. An unknown value fails the
  connect with HY024 before a socket opens. Error 22021 does not mark the
  transaction failed: the next statement and `commit()` work. An early close
  of a result set drops the rest of the rows without a decode. A CHAR that the server sends
  without its trailing spaces is now padded in bytes to the declared width
  before the decode, so a UTF-8 value gets the correct number of spaces.

## 0.2.11 (December 2026)

No change in the JDBC driver. The version string follows the release. The
rpm owns its directories, and the deb runs ldconfig through a trigger (#908).

## 0.2.10 (December 2026)

No change in the JDBC driver. The version string follows the release. The
installers put the setup scripts in `/usr/local/share/smartwire-jdbc/setup/`
on every format (#903).

## 0.2.9 (December 2026)

These changes came after the 0.2.8 release (PR #236). The driver version
string is 0.2.9.

- **Changed: an unload no longer replaces an existing local file (#656).**
  The server names the unload file, so a replace let a server destroy a
  client file. An unload to an existing file now fails with an error that
  names the file and the property, and the file stays unchanged. Set the
  connection property `unloadOverwrite=true` to replace the file.
  Or set `unloadTimestamp=true` to write the rows to a new file
  `NAME.YYYYMMDD-HHMMSS`. `unloadOverwrite` wins when both are set.
  The server-named load log and bad files (.nzlog, .nzbad) now open
  exclusively and never follow a link. An existing file stays unchanged: the
  driver writes the log to the first free name (`NAME.2`, `NAME.3`, up to
  `NAME.1000`), a warning names that file, and the load does not fail.
- **Fixed: a large result no longer needs memory for all its rows (#816).**
  A result set reads its rows in batches of the fetch size (default 1000)
  as `next()` advances. 1,000,000 rows run in `-Xmx64m`. An early close reads
  the rest and never closes the socket mid-answer. A second statement while a
  set is open reads the rest of that set into memory first. An error after
  some rows comes from `next()` with its SQLSTATE (#817).
- **Fixed: NOT NULL columns read as nullable (#765).** The catalog sends
  ATTNOTNULL as BOOLEAN, and since #674 the driver gives a BOOLEAN text cell
  as `true`/`false`. `ResultSetMetaData.isNullable` and `getColumns`
  `NULLABLE`/`IS_NULLABLE` compared with `t` only. They now read both forms.
- **Fixed: SQL `SET DATESTYLE` to a style the driver cannot read is refused
  (#478).** `SET DATESTYLE TO 'EUROPEAN'` and `RESET DATESTYLE` throw SQLSTATE
  0A000, and nothing goes to the server. `SET DATESTYLE TO ISO` runs. Before,
  every later `getDate` and `getTimestamp` of the connection failed.
- **Added: JDBC escape syntax (#400, #510, #689).** The driver translates
  `{fn ...}`, `{d}`, `{t}`, `{ts}`, `{oj}`, `{escape}`, `{limit}` and `{call}`.
  Bound values of `{fn LOCATE(?, ?)}` keep their order (#510). Each escape
  function that `DatabaseMetaData` lists now runs (#689).
- **Fixed: connect errors (#686, #509, #597, #463, #464).** A failed connect
  keeps the login reason and has an SQLSTATE (#686). A malformed URL error no
  longer echoes the password (#509). The URL parser reads IPv6 hosts, `%xx`
  escapes, the port and a missing database (#597). A certificate check
  without `securityLevel` asks for TLS (#463).
  `DriverManager.setLoginTimeout` bounds the connect and the login (#464).
- **Fixed: timeouts, cancels and memory (#465, #473).** A timeout and a cancel
  on NPS 11.2 give the right SQLSTATE (#465). An `OutOfMemoryError` in the
  middle of a result cancels and drains the query before any close (#473).
- **Fixed: wrong rows read as success (#740).** Three malformed server
  answers now throw instead of giving wrong rows.
- **Fixed: values (#474, #479, #507, #544, #633, #674, #685, #688).** Locale
  digits no longer enter SQL text or decoded values (#474), and case changes
  use `Locale.ROOT` (#633). The N setters (#479) and the ResultSet
  `getNString`, `getNCharacterStream`, `getNClob` and `createNClob` (#688)
  work. A computed FLOAT4 NaN or infinity reads correctly (#507). Literal and
  NULL result columns have a real type, not OTHER (#544). A query with no
  FROM gives VARBINARY bytes and BOOLEAN text as a table query does (#674).
  `setObject` of `LocalTime`, `OffsetTime` and the WITH_TIMEZONE targets
  works (#685).
- **Fixed: metadata (#228, #229, #404, #423, #504, #505, #506, #545).**
  Types, sizes, foreign keys and versions (#228); result types of BYTEINT,
  TIMESTAMP, INTERVAL and TIMETZ (#229); `getIndexInfo`, empty answers and
  `PreparedStatement.getMetaData` (#404); `getTablePrivileges` reads the NPS
  grants (#423); REMARKS and COLUMN_DEF (#504); TYPE_NAME without the size
  and the `getTypeInfo` rows (#505); the ResultSetMetaData source table,
  writability, nullability and type names (#506); the NULL sort flags and
  column types of the metadata result sets (#545).
- **Fixed: JDBC API contract (#349, #359, #401, #402, #403, #598, #599).**
  Pool and tool contract (#349); `java.time`, `Calendar` and BC dates (#359);
  the JDBC 4.2 Large methods (#401); `isLast`, close, fetch size (#402);
  stream and LOB methods (#403); `setHoldability` no longer ignores
  HOLD_CURSORS_OVER_COMMIT in silence (#598); the update count above
  2147483647 rows; the `jdk.net` warning and `getParentLogger` (#599).
- **Fixed: transactions and loads (#249, #282, #350, #351).** The commit
  outcome after a lost connection (#249); the COMMIT ignored notice (#282);
  a committed load with a log file outside `localDataDir` (#350); non-ASCII
  load paths and a socket close on an unload write error (#351).
- **Fixed: binary and float values (#268, #320, #331, #354, #405).** Extreme
  float binds (#268); VARBINARY read and write without loss (#331, #320);
  ST_GEOMETRY bytes and `getBinaryStream` (#354); `setTimestamp` rounds to
  microseconds half to even, as the server does (#405).
- **Changed: executeUpdate of a multi-statement text returns the total count
  (#635).** It returned the count of the first statement only. All smartwire
  drivers now follow the same rule. `execute()` and `getMoreResults()` stay
  per statement.
- **Fixed: a remote unload appended to an existing file (#466).** A second
  unload to the same file doubled the rows. An unload now replaces the file,
  as the Python driver does. The driver empties the file only after the
  localDataDir checks of the opened file pass. With `localDataDir`, a relative
  file name now resolves against `localDataDir`. Without it, a relative name
  resolves against the working directory, as before. The load log still
  appends.
- **Fixed: the driver wrote to stdout and stderr (#352).** A connect printed
  the `negotiated CP_VERSION` and `auth=...` lines to stdout. The unverified-TLS
  warning, the Kerberos no-AP-REP warning and the auth trace went to stderr.
  An application that owns its console, or a tool that parses stdout, got
  noise from the driver. All of this output now goes to `java.util.logging`
  (the connect lines and the Kerberos principal at FINE). The `Cli` tool keeps
  its console output.
- **Added: Maven Central metadata and a release profile (#352).** The pom has
  the licence, the developer and SCM data and the module name. A release
  profile builds the sources jar and the javadoc jar and signs the artefacts
  with GPG.
- **Fixed: three PreparedStatement setters changed the value or its type (#358).**
  `setTime` now sends the milliseconds (before: `10:11:12.345` was stored as
  `10:11:12`). `setDouble` now always sends `CAST('<text>' AS DOUBLE
  PRECISION)`, so `SELECT ? / 3` is DOUBLE PRECISION, not NUMERIC 0.333333.
  `setObject(i, x, targetSqlType)` and `setObject(i, x, type, scale)` now
  convert x to the target type; a value that does not convert fails with
  SQLSTATE 22018 (22007 for a date or time), and an unsupported type with
  `SQLFeatureNotSupportedException`. `setObject` with a `LocalDate`,
  `LocalTime` or `LocalDateTime` binds a DATE, TIME or TIMESTAMP.
- **Added: common JDBC tool keys (#381).** `loginTimeout` (alias
  `connectTimeout`) limits the connect and the login only. `socketTimeout`
  is an alias of `session.query_timeout`: the driver cancels the statement
  and drains the answer. It is never a socket read timeout, because a
  socket close mid-query restarts NPS 7.2 (#188). `ApplicationName` is an
  alias of `session.client_application_name`. `ssl` and `sslMode` stay
  refused, with a hint to `securityLevel` and `sslVerify`. A value-check
  error never shows the value.
- **Fixed: wrong INTERVAL, BC date and NCHAR values from table rows (#357).**
  A negative interval kept its sign only in the day part, and lost it
  completely with no day part. A BC date or timestamp read as year 0 or a
  negative year, and `getDate` returned the AD date for 1 BC. NCHAR(n)
  padded to n/4 characters. Now `getString` gives the server text
  (`-04:05:06`, `0044-03-15 BC`, `abc` + 7 blanks for NCHAR(10)), and
  `getDate`, `getTimestamp` and `getObject` throw SQLSTATE 22007 for a BC
  value. The interval text now has no zero parts (`1 day`, not
  `1 days 00:00:00`), as the server prints it.
- **Changed: metadata matches names with case (#347).** `getTables`,
  `getColumns`, `getSchemas`, `getProcedures`, `getPrimaryKeys` and the key
  calls compare the name as NPS stores it. Before, a quoted lower-case table
  and its upper-case namesake gave the columns and keys of both. A caller
  that passed `t` for the table `T` must now pass `T`, as JDBC requires.
- **Changed: an unknown connection property key is now refused (#348).**
  Keys match without case, so `sslverify=full` and `securitylevel=3` now
  work. Before, the driver ignored them and logged in without TLS. A key
  that the driver does not know fails the connect with SQLSTATE HY024
  before any network I/O. Remove or correct such keys in existing URLs.
  A key given twice with different values (for example in the URL and in
  the Properties) now fails too; a security key fails even with an equal
  value. Before, the Properties value replaced the URL value.
  `getPropertyInfo` now lists every property for DBeaver.
- **Fixed: result columns reported precision 0 (#281).**
  `ResultSetMetaData.getPrecision`, `getScale` and `getColumnDisplaySize`
  now give the declared NUMERIC(p,s) and the character and binary lengths
  of a query result, so DBeaver shows the right column sizes. The driver
  measures the server's typmod header once per session (16 on NPS 11.2, 12
  on NPS 7.2) in the session setup round trip. The README now states that
  NPS accepts no SQL text of a REAL denormal.
- **New: TCP keepalive on by default (#257).** The driver finds a dead
  connection in about 2 minutes (60 s idle, 4 probes 15 s apart). The
  properties `tcpKeepAlive`, `tcpKeepAliveIdle`, `tcpKeepAliveInterval` and
  `tcpKeepAliveCount` change it. See the README, section "TCP keepalive".
- **Fixed: a failed local-file load closed the session (#292).** The driver
  answered a missing, refused or unreadable load file with an error frame
  that was longer than NPS reads. NPS read the rest as a new command and
  ended the session. The driver now sends the fixed 12-byte frame, reads the
  server answer to its end and keeps the session. The error gives the local
  reason and the server text. When the server does not end the load, the
  driver sends a cancel at 5 s, a second cancel at 10 s, and then closes.

## 0.2.8 (December 2026)

- **New, opt-in: batch fast path (#184).** The connection property
  `batchExternalTable=true` (default `false`) sends a `PreparedStatement`
  batch of `INSERT INTO t [(cols)] VALUES (?, ..., ?)` as one external-table
  load from memory. One bad row loads nothing and gives a
  `BatchUpdateException` with the `.nzlog` reason. A shape, a column type or
  a value that the driver cannot prove runs the #138 loop. See the README,
  section "Batch fast path". With the property off, nothing changes.
- **Fixed: an external-table load with a bad row closed the session (#184).**
  At the parser-abort frame the driver closed the socket while NPS was still
  in the query; a close at that point can restart NPS 7.2. The driver now
  reads on to the end of the answer, reports the server error
  ("count of bad input rows reached maxerrors limit") and keeps the session.

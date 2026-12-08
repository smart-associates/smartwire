# smartwire-jdbc changelog

## 0.2.8 (December 2026)

- **Fixed: three PreparedStatement setters changed the value or its type (#358).**
  `setTime` now sends the milliseconds (before: `10:11:12.345` was stored as
  `10:11:12`). `setDouble` now always sends `CAST('<text>' AS DOUBLE
  PRECISION)`, so `SELECT ? / 3` is DOUBLE PRECISION, not NUMERIC 0.333333.
  `setObject(i, x, targetSqlType)` and `setObject(i, x, type, scale)` now
  convert x to the target type; a value that does not convert fails with
  SQLSTATE 22018 (22007 for a date or time), and an unsupported type with
  `SQLFeatureNotSupportedException`. `setObject` with a `LocalDate`,
  `LocalTime` or `LocalDateTime` binds a DATE, TIME or TIMESTAMP.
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

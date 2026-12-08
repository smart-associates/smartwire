# smartwire-jdbc changelog

## 0.2.8 (December 2026)

- **Fixed: wrong INTERVAL, BC date and NCHAR values from table rows (#357).**
  A negative interval kept its sign only in the day part, and lost it
  completely with no day part. A BC date or timestamp read as year 0 or a
  negative year, and `getDate` returned the AD date for 1 BC. NCHAR(n)
  padded to n/4 characters. Now `getString` gives the server text
  (`-04:05:06`, `0044-03-15 BC`, `abc` + 7 blanks for NCHAR(10)), and
  `getDate`, `getTimestamp` and `getObject` throw SQLSTATE 22007 for a BC
  value. The interval text now has no zero parts (`1 day`, not
  `1 days 00:00:00`), as the server prints it.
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

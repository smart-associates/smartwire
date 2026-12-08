# smartwire-jdbc changelog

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

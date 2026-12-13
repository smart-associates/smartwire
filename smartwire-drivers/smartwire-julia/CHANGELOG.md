# Changelog of the Julia driver

## 0.2.15 (December 2026)

- New: `SmartWire.load_rows(conn, table, rows)` and
  `SmartWire.load_csv(conn, table, path)` load data with one external-table
  INSERT (CATALOG-AND-LOAD.md section 7). The rules are data in
  `src/bulk-load.json`. The result `LoadResult` gives `sent`, `inserted`,
  `rejected`, `created` and `bad_rows`. A failed load raises a
  `SmartWireError` with the new fields `bad_rows` and `rows_sent`.
- A load in your open transaction that fails after its INSERT went to the
  server marks the transaction failed: COMMIT throws and only ROLLBACK runs.
- The external-table file guard: during a load the server may read only the
  load's own file and write its log only into the load's work directory.
- A failed write of a server log file is a WARNING and the driver goes on
  reading the server's answer (before: the error stopped the read).
- A plain name with spaces around it folds without the spaces, in the catalog
  and in the load (`" orders "` is ORDERS).
- The SET DATESTYLE guard reads a double-quoted name by its content:
  `SET "datestyle" TO 'SQL'` is refused, also with comments between the words.
- Names: every named catalog function reads a name as SQL does. A plain name
  and a plain LIKE pattern fold to the `identifier_case` of the server
  (`Catalog.export_ddl(conn, "admin")` exports ADMIN). A name in double quotes
  keeps its case. `Catalog.fold_name` is the one fold function. `Catalog.fetch`
  does not fold.
- The DDL renderer refuses unsafe catalog text (#944): a `;` outside a
  literal, text that does not end, a `--` comment at the end of a field and
  `END_PROC` in a procedure body. A NULL in a literal or name placeholder is an
  error.
- Every statement scanner counts nested `/* */` comments and ends a `--`
  comment at `\r` or `\n`, as NPS does. `placeholder_positions` no longer
  refuses a nested comment.
- New: `connect(...; on_connect=f)` and `SmartWire.status_message(conn)`.
- Changed: `SmartWire.transaction` refuses a nested block and COMMIT or
  ROLLBACK text inside the block. A failed ROLLBACK after an error is a
  warning and the error of the block goes on (before: a `CompositeException`).

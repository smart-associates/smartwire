# Changelog of the Julia driver

## Unreleased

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

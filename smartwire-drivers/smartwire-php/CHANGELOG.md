# Changelog: SmartWire PHP driver

## Unreleased

- Add the catalog lists `tableSizes()`, `sessions()`, `runningQueries()`,
  `queryHistory()`, `users()`, `groups()`, `groupMembers()`, `functions()`,
  `aggregates()`, `objects()` and `plainViews()`.
- Add `externalTable()` and the DDL kind `external_table` for `ddl()` and
  `ddlStatements()`.
- Add `exportDdl($schema, $database = null, $objects = null)`: the DDL of one
  schema in the order of the `ddl.export` section of `catalog-queries.json`.
  Six kinds: sequence, table, external_table, view, procedure, synonym. A
  missing schema, an empty `$objects` list and a refused object are errors.
- No C function changed. The version does not change here.

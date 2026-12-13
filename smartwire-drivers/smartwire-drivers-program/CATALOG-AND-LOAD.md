# Catalog extension, DDL export and bulk load: the contract for every driver

Status: approved by the owner on 2026-12-12. This file is the contract. A port
follows it. A change of the contract is a change of this file first.

## 1. Goal

Every SmartWire driver gets the same new capabilities, in the idiom of its
language:

1. More catalog lists: table sizes, sessions, running queries, query history,
   users, groups, group members, functions, aggregates, and a search across
   object types.
2. DDL reconstruction of an external table.
3. DDL export of a whole schema in one call.
4. A bulk-load helper: load rows from memory, or a CSV file, into a table,
   through an external table, on NPS 7.2 and NPS 11.2.
5. The small API items of section 6, where the language has the concept.

The rule of `CLAUDE.md` applies: full parity per language, no feature matrix.

## 2. Order of work

1. **Shared PR** (`module:shared`): the new rows of `catalog-queries.json`
   (sections 3 to 5), every byte-equal copy, the gate reader
   `packaging/catalog_queries.py`, its tests, the live proof
   `testing/catalog_queries/`, and the Python reference reader functions.
2. **Python PR** (`module:python`): the bulk-load helper (section 7) with the
   shared data file `smartwire-drivers/bulk-load.json`, and the API items of
   section 6. Python is the reference for every port.
3. **One port PR per driver**, after 1 and 2 are on `main`: python-async, go,
   rust, c, dotnet, jdbc, node, ruby, perl, php, julia, elixir, r.
4. **Docs**: each PR updates its own README, SKILL.md and CHANGELOG. The
   coordinator updates the articles and the root README.

No GitHub issues. Commit messages and PR bodies name this file and the section.

## 3. New catalog queries (rows of `catalog-queries.json`)

Each row has every field of the existing rows: `key`, `rule_order`,
`is_active`, `status`, `min_nps`, `max_nps`, `view`, `xdb_view`,
`empty_means`, `sql`, `params`, `columns`, `used_by`, `source`, `first_seen`,
`last_confirmed`, `reason_excluded`, `notes`. Every view below exists on NPS
7.2.1.11 and 11.2.1.10 (live check 2026-12-12). The columns are the same,
with one exception: 11.2 adds `cloud_connstring` to `_v_external`.

| key | view | result columns (lower case) | params | empty_means |
|---|---|---|---|---|
| `table_sizes` | `_v_table_storage_stat` | schema, tablename, objtype, owner, reldistmethod, allocated_bytes, used_bytes, skew, objid | database (identifier), schema_pattern, table_pattern (like), min_objid (int, 200000) | empty |
| `sessions` | `_v_session` | id, pid, username, dbname, type, conntime, status, command, priority, ipaddr, client_os_username | user_pattern, database_pattern (like) | empty |
| `running_queries` | `_v_qrystat` | qs_sessionid, qs_planid, qs_clientid, qs_cliipaddr, qs_sql, qs_state, qs_tsubmit, qs_tstart, qs_priority, qs_estcost, qs_snippets, qs_cursnipt, qs_resrows, qs_resbytes | none | empty |
| `query_history` | `_v_qryhist` | qh_sessionid, qh_planid, qh_database, qh_user, qh_sql, qh_tsubmit, qh_tstart, qh_tend, qh_priority, qh_estcost, qh_snippets, qh_resrows, qh_resbytes, qh_client_application_name | user_pattern, database_pattern (like) | empty |
| `users` | `_v_user` | username, owner, createdate, validuntil, rowlimit, acct_locked, sessiontimeout, querytimeout, def_priority, max_priority, useresourcegrpname, useauth, objid | user_pattern (like) | empty |
| `groups` | `_v_group` | groupname, owner, createdate, rowlimit, sessiontimeout, querytimeout, def_priority, max_priority, grorsgpercent, rsgmaxpercent, collecthistory, concurrentsess, objid | group_pattern (like) | empty |
| `group_members` | `_v_groupusers` | groupname, username | group_pattern, user_pattern (like) | empty |
| `functions` | `_v_function` | database, schema, function, owner, createdate, description, returns, arguments, functionsignature, deterministic, fenced, externalname, objid | database (identifier), schema_pattern, function_pattern (like), min_objid (int, 200000) | empty |
| `aggregates` | `_v_aggregate` | database, schema, aggregate, owner, createdate, description, returns, arguments, aggregatesignature, objid | database (identifier), schema_pattern, aggregate_pattern (like), min_objid (int, 200000) | empty |
| `objects` | `_v_objects` | schema, objname, objtype, objclass, owner, createdate, description, objid | database (identifier), schema_pattern, object_pattern, objtype_pattern (like), min_objid (int, 200000) | empty |
| `plain_views` | `_v_view` | database, schema, viewname, objtype, owner, description, objid (OBJTYPE `'VIEW'` only) | database (identifier), schema_pattern, view_pattern (like), min_objid (int, 200000) | empty |
| `external_table` | `_v_external` joined with `{FROM:_v_extobject}` on `relid = objid` | schema, tablename, dataobject (= `extobjname`), and every option column of `_v_external` that section 4 renders | database (identifier), schema, relation (value, required) | not_found |

Rules for these rows:

- `_v_qryhist` and `_v_qrystat` hold only recent and running queries; the
  system bounds their size. Order `query_history` by `qh_tsubmit DESC`.
- A user without the ADMIN privilege sees only some rows of `_v_session`,
  `_v_user` and `_v_qryhist`. That is a valid answer, not an error. Write it in
  `notes`, with the live result for the lab password user (no ADMIN).
- `external_table` normalises in SQL any option that the DDL must not repeat
  as text, for example `CASE WHEN recorddelim = chr(10) THEN NULL ELSE
  recorddelim END`. Check each normalisation live.
- An `objtype` filter on `tables` already lists external tables
  (`'EXTERNAL TABLE'`). Do not add a second list query for them.
- `plain_views` lists only OBJTYPE `'VIEW'`. `_v_view` also holds `'SYSTEM
  VIEW'` and `'MANAGEMENT VIEW'` rows, and any other OBJTYPE must not reach
  the view DDL rule, which renders CREATE VIEW. The DDL export lists views
  with it.
- NPS 11.0, 11.1, 11.2 and 11.3 are one version (owner rule). A `min_nps` or
  `max_nps` is `"7.2"` or `"11"`, never an 11 minor release, so every 11.x
  server gets the row of 11.2. A bound compares on as many numbers as it
  has: `max_nps` `"7.2"` holds 7.2.1.11.

## 4. DDL object `external_table`

A new row in `ddl.objects` with `object: external_table`. Sources: the
`external_table` query (the object row) and the `columns` query.

- Statement: `CREATE EXTERNAL TABLE {schema:ident}.{tablename:ident} ( columns ) USING ( DATAOBJECT ({dataobject:literal}) <options> )`.
- Each option is one `parts` entry or one clause with `if_set` (or `if` for a
  BOOLEAN column), so an option that is NULL is left out. Text values use
  `:literal`. Numbers and keywords (`TRUE`, `FALSE`, `YMD`) use the raw form
  only where the column is a number or a fixed keyword.
- Guards: `format` in `['TEXT']` and `compress` in `['FALSE']`. Reason: "a
  fixed-length or compressed external table needs LAYOUT or the internal
  format; the file does not reconstruct it". The shared PR adds two more:
  `other_options` in `['NONE']` (an option that the rule does not render,
  such as a cloud connection string, LAYOUT or RECORDLENGTH) and
  `dataobject_quote` in `['NO']` (NPS stores a DATAOBJECT path with a single
  quote one character short).
- A table comment, if any, renders as for a table.
- The `view` rule has a guard too: the `view` query returns `objtype`, and
  the guard `objtype` in `['VIEW']` refuses any other row. Reason: "a
  materialized view, system view or management view is not rendered as CREATE
  VIEW". An ADMIN user sees these rows in `_v_view` (live proof on NPS 11:
  `MATERIALIZED VIEW`, `SYSTEM VIEW` and `MANAGEMENT VIEW`). A missing
  `objtype` is refused as well. The DDL export is safe already, because
  `plain_views` lists only `VIEW`.
- The live proof renders the DDL of two test external tables with many
  options, drops them, runs the DDL, and compares the `_v_external` rows and
  the columns before and after. The test objects are named `ICX_*`.

If the existing clause features cannot express an option, stop and report.
Do not add a renderer feature without a coordinator decision: every port must
then implement it.

## 5. DDL export (`ddl.export` in `catalog-queries.json`)

A section of the file, so the order of an export is data. The shared PR
(#1111) fixed this shape:

```json
"export": {
  "_about": "...",
  "schema_check": {"list_query": "schemas",
                   "list_args": {"database": "database", "schema_pattern": "schema"},
                   "list_values": {"min_schemaid": 0},
                   "match_field": "schema"},
  "order": [
    {"rule_order": 10, "object": "sequence",       "list_query": "sequences",
     "list_args": {"database": "database", "schema_pattern": "schema"}, "list_values": {},
     "ddl_params": {"database": "database", "schema": "schema", "sequence": "seqname"}, "sort_field": null},
    {"rule_order": 20, "object": "table",          "list_query": "tables",
     "list_args": {"database": "database", "schema_pattern": "schema"}, "list_values": {"objtype_pattern": "TABLE"},
     "ddl_params": {"database": "database", "schema": "schema", "relation": "tablename"}, "sort_field": "objid"},
    {"rule_order": 30, "object": "external_table", "list_query": "tables",
     "list_args": {"database": "database", "schema_pattern": "schema"}, "list_values": {"objtype_pattern": "EXTERNAL TABLE"},
     "ddl_params": {"database": "database", "schema": "schema", "relation": "tablename"}, "sort_field": null},
    {"rule_order": 40, "object": "view",           "list_query": "plain_views",
     "list_args": {"database": "database", "schema_pattern": "schema"}, "list_values": {},
     "ddl_params": {"database": "database", "schema": "schema", "view": "viewname"}, "sort_field": "objid"},
    {"rule_order": 50, "object": "procedure",      "list_query": "procedures",
     "list_args": {"database": "database", "schema_pattern": "schema"}, "list_values": {},
     "ddl_params": {"database": "database", "schema": "schema", "procedure": "procedure", "arguments": "arguments"}, "sort_field": null},
    {"rule_order": 60, "object": "synonym",        "list_query": "synonyms",
     "list_args": {"database": "database", "schema_pattern": "schema"}, "list_values": {},
     "ddl_params": {"database": "database", "schema": "schema", "synonym": "synonym_name"}, "sort_field": null}
  ]
}
```

Each `order` row also has `is_active`, `status`, `min_nps`, `max_nps`,
`source`, `first_seen`, `last_confirmed`, `reason_excluded` and `notes`, as
the query rows do. The file is the authority; the block above shows the
fields.

- `list_args` {list param: `"schema"` or `"database"`} gives an export
  argument to a param of the list query. A schema that goes to a `like`
  param is escaped with `parameter_contract.like_escape`, so it matches the
  name exactly. An argument that is None is not given.
- `list_values` {list param: value} gives a fixed text or integer.
- `ddl_params` {DDL param: list column} gives the parameters of the DDL rule
  `object` for each listed row.
- `sort_field` null keeps the order of the list query. A column name sorts
  the listed rows by that column, ascending; rows with the same value keep
  the list order (a stable sort). `objid` keeps the creation order, so a view
  that reads another view comes after it.

Rules for every reader:

1. An empty or missing schema name is an error.
2. `objects` None means every kind. Otherwise it is a list of kinds. The
   reader folds each kind to lower case. A plain string, a value that is not
   text, and an empty list are errors (an empty filter is a caller error,
   not an empty schema). A kind with no active row is an error.
3. The reader runs `schema_check` first: the list query with its
   `list_args` and `list_values`. It needs a row whose `match_field` equals
   the schema exactly. No such row raises the not-found error of the
   language (`ObjectNotFoundError` in Python), never an empty list. The
   reader has folded a plain name first (section 5.1), so `admin` finds ADMIN
   and the quoted name `"admin"` does not.
4. Then it takes the active `order` rows in `rule_order` whose version range
   holds the server version, lists each kind and renders each listed object.
5. A DDL rule that refuses a listed object (a guard), or a listed object
   that is gone, is an error that names the object. The export never skips a
   listed object and never returns a partial list.
6. The export holds six kinds: sequence, table, external_table, view,
   procedure and synonym. It does not export functions, aggregates,
   libraries, materialized views or other kinds, and a schema that holds
   them is not an error. An existing schema with no object of the six kinds
   gives an empty list.

API, in each language's idiom: `export_ddl(conn, schema, database=None,
objects=None)` returns the statements in order. `schema` and `database` are
names as section 5.1 says. The reference is
`export_ddl` in `packaging/catalog_queries.py`; the Python driver has the
same algorithm.

## 5.1 Names (catalog and load: one rule)

Every named catalog function reads a name the way an SQL statement reads it.
This holds for a name of a schema, a table or relation, a view, a procedure,
a synonym, a sequence and a database, for the `schema` and `database` of
`export_ddl`, and for a LIKE pattern. The bulk load follows the same rule
(section 7.2). The rows of the section `identifier_folds` of
`catalog-queries.json` hold the rule as data:

1. The driver runs the query `identifier_case` once for each connection and
   keeps the value (`UPPERCASE` on both lab appliances).
2. A plain name folds with the `fold` of the first active row for that value
   (`upper` or `lower`). So `export_ddl(conn, "admin")` exports ADMIN on an
   UPPERCASE system. The fold works on each character on its own and keeps
   a character that has no single-character form: NPS stores `icx_straße`
   as `ICX_STRAßE`, so a fold of the whole text (`ICX_STRASSE`) is wrong.
3. A name in double quotes keeps its exact case: the quotes go away and `""`
   is one quote. `'"O'Brien"'` is the name O'Brien. `'"MixedCase"'` finds
   MixedCase. A quoted name needs no `identifier_case`.
4. A name that starts with a double quote must end with one, and every quote
   inside must be doubled. Else it is an error.
5. A LIKE pattern follows the same rule: a plain pattern folds and a quoted
   pattern keeps its case. The escape character stays as it is.
6. A value that is not a name stays as it is: a number, an object type
   (`objtype_pattern`), the `arguments` of a procedure and a kind of the
   `objects` filter. The lists `name_params` and `pattern_params` of the
   section say which parameters fold.
7. An `identifier_case` with no active row is an error, never a guess. A
   schema that does not exist is still an error (`export_ddl(conn,
   '"admin"')` finds no schema on an UPPERCASE system).
8. The generic call (`query` in the Python driver) does not fold: it takes a
   name as NPS stores it. A tool that lists objects and then asks for the
   DDL of each one passes a name as NPS stores it, so it must put the name
   in double quotes.
9. Every SQL scanner of a driver (the `;` check of a DDL fragment, the
   placeholder scanner, the first-keyword scan) ends a `--` comment at the
   first CR or LF; proven live on NPS 7.2 and NPS 11.2 (`SELECT 1 AS a --x`
   CR `, 2 AS b` gives two columns). A scanner that waits for LF alone reads
   code as comment.
10. Blanks around a plain name are not part of it (section 7.5 rule 12):
    `fold_name` removes them before the fold.

The reference is `fold_name`, `fold_params` and the `identifier_case`
argument of `export_ddl` in `packaging/catalog_queries.py`. The Python driver
has `fold_name`, `identifier_case` and the folding of each named function.
The other ports follow later; each needs a test that a plain lower-case name
finds the upper-case object, that a quoted name keeps its case, that a
LOWERCASE server folds to lower case and that an unknown case is an error.

## 6. Small API items (Python sync reference; ports where the concept exists)

- `conn.transaction()`: a context manager. It commits on success, rolls back
  on an exception and raises again. A nested call raises an error.
- `cursor.callproc(name, params)`: runs `CALL name(?, ...)` with bound values.
  The name is checked as a possibly schema-qualified identifier.
- `cursor.rownumber`: the 0-based index of the next row, or None.
- `cursor.statusmessage`: the last command tag, for example `INSERT 0 5`.
- `connect(..., on_connect=callable)`: runs after the login and before
  `connect` returns. If it raises, the connection closes and the error goes to
  the caller.
- `pool.stats()`: size, idle, in use, waits and timeouts, as one dict.

## 7. Bulk load

### 7.1 API

- `load_rows(conn, table, rows, columns=None, schema=None, create="if_missing", max_errors=0)`
- `load_csv(conn, table, path, header=True, delimiter=",", quote='"', columns=None, schema=None, create="if_missing", max_errors=0)`

Both return a result with `inserted` and `rejected`. `inserted` comes from the
command tag of the INSERT, never from the number of rows sent. With
`max_errors=0` (the default), one bad row fails the whole load. A load never
drops a row in silence.

### 7.2 Behaviour

1. Resolve the target table through the catalog `columns` query. If it does
   not exist and `create` allows it, build `CREATE TABLE` from `columns`, or
   from the type rules of `bulk-load.json` when `columns` is None.
2. Write the rows to a private temporary file: a new directory with mode 0700,
   the file with mode 0600. Encode each CHAR and VARCHAR column as LATIN9 and
   each NCHAR and NVARCHAR column as UTF-8. A value that LATIN9 cannot hold is
   an error that names the row and the column. Never replace a character.
3. Run ONE statement: `INSERT INTO <table> SELECT * FROM EXTERNAL '<file>'
   (<columns>) USING (<options of bulk-load.json>)`, with the driver's own
   REMOTESOURCE handling, so the load works on NPS 7.2 and NPS 11.2.
4. Delete the file and the directory in every case.
5. The load runs in the caller's transaction. With autocommit off, the helper
   never commits. If the helper created the table and the load fails, the
   table must not stay.
6. Log the row count sent and the count inserted.

Owner name rule for the load helper (the table, the schema and each column):

1. A plain name folds to the `identifier_case` of the server. This applies to
   a table name, a schema name, a column name, a key of a column mapping and a
   CSV header. The section `identifier_folds` of `catalog-queries.json` gives
   the fold (see section 5.1). The load must use that section and no rows of
   its own in `bulk-load.json`.
2. A name in double quotes keeps its case. Inside the quotes, `""` is one
   double quote.
3. The SQL quotes the resolved name.
4. Two names that resolve to the same name are an error. The helper never
   drops one of them and never picks one of them.
5. The load uses the catalog fold (`fold_name`) as its ONLY parser of a
   name, and refuses three inputs that the catalog accepts, BEFORE it calls
   the fold, as a programming error (`ProgrammingError` in Python) and
   before any statement: an empty quoted name (`""`), a plain name with a
   double quote inside (`a"b`, `abc"`), and a quoted name that is not
   complete (a lone quote). A port copies this one rule and has no quote
   parser of its own. An `identifier_case` that no row knows is the error
   of the catalog (`CatalogError`), before any CREATE, INSERT or BEGIN.
6. The fourth load refusal, in every name position (the table, the
   schema, a column name, a key of a column mapping and a CSV header
   name): a plain name that holds `.` (for example `sales.orders` or
   `price.usd`) is a programming error, before any statement and before
   the temporary file. A plain SQL name cannot hold a dot: SQL reads
   `sales.orders` as a schema and a table, but the load quotes it as one
   name. The caller passes the schema in `schema`, or writes the name in
   double quotes. A quoted `"a.b"` is one name and stays allowed; in a
   CSV header the field is `"price.usd"` (`"""price.usd"""` in the file).

NPS block comments nest. This is proven live. Every statement scanner (the
`;` check of a DDL fragment, the check of a view definition and the check of a
procedure body) must count the nesting depth of `/* ... */`. A scanner that
ends a comment at the first `*/` reads a second statement as text.

### 7.3 `smartwire-drivers/bulk-load.json`

A shared data file with a copy gate, like `catalog-queries.json`:

- `using_options`: the USING options of the load, as rows with `rule_order`,
  `is_active`, `min_nps`, `max_nps`, `option`, `value`, `notes`.
- `value_kinds`: how a driver maps a native value to a kind: `integer`,
  `float`, `decimal`, `boolean`, `date`, `timestamp`, `time`, `text`,
  `bytes`. Each language maps its own types to these kinds in code. That is
  the only list in code.
- `type_rules`: kind to SQL type, with `rule_order`, `is_active`,
  `min_nps`, `max_nps`, a template such as `NUMERIC({precision},{scale})` or
  `NVARCHAR({max_chars})`, and limits.
- `text_rules`: the rules that read a CSV text value as a kind (patterns with
  `rule_order`; first match wins; the last rule is `text`). The helper scans
  every row of the file before it decides, not a sample.
- `escape_rules`: how a text value is written: which characters are escaped
  and how NULL is written. The live proof must show that NULL, the empty
  string, a backslash, the delimiter, CR, LF, and the literal text of the NULL
  marker all load back exactly.

### 7.4 Live proof (each driver)

On NPS 7.2 and NPS 11.2: load 3 rows that cover every kind into a new table
and into an existing table with VARCHAR and NVARCHAR columns; load a CSV file
with a header; prove one bad row fails the load with `max_errors=0` and is
counted with `max_errors=1`; prove the rollback case. Names: `ICX_*`. Drop
every object at the end.

### 7.5 Rules for every driver (reviews of the ports)

The reviews of the ports found these rules. The Python sync driver is the
reference for each rule. Each driver needs an offline test that makes the
rule fire, and a mutation proof (the test fails when the rule is removed).

1. **Error code.** After a failed INSERT, the driver reads the bad rows from
   the `.nzlog` file of the load. The bad-rows error ("max_errors reached";
   `BadRowsError` in Python) comes ONLY when the number of logged bad rows is
   greater than `max_errors`. Any other server error keeps its own class and
   SQLSTATE, and the driver attaches the logged bad rows to it where the
   language allows (`exc.bad_rows` in Python). Test: one logged bad row,
   `max_errors=5` and the server error 57014 give 57014 to the caller.
2. **Parser abort.** When the bad rows reach MAXERRORS, the server sends
   `x` (parser abort), then `e`, `E` and `Z`. The driver must read on to `Z`,
   raise the server error from `E`, and keep the connection usable. A driver
   that stops or closes the socket at `x` can restart NPS 7.2. Test: a fake
   server sends `x`, `e`, `E`, `Z`.
3. **Cancel cleanup.** After a cancel or a timeout during a load, the driver
   reads on to `Z`. The work directory must stay until that read ends; the
   driver removes it after the read. A server log file that the driver
   cannot open or write (the directory is gone, a permission, a full disk)
   goes to a null sink with a WARNING. A log problem never stops the read
   before `Z` and is never the error of the load (#513). Test: a cancel
   during the INSERT, then a log frame and the error; the connection stays
   open and no work directory stays.
4. **Transaction guard.** A guard that refuses COMMIT, ROLLBACK, END or
   ABORT text inside `transaction()` applies ONLY to the statements of the
   caller. The driver's own COMMIT and ROLLBACK (the end of the block, the
   API `commit()` and `rollback()`, the rollback after a cancel or a
   timeout) must never pass through it. Test: a cancel or a timeout inside
   the block sends ROLLBACK, and the connection stays usable.
5. **Windows paths.** A path that goes into SQL (the EXTERNAL file and the
   LOGDIR) must not have the verbatim prefix `\\?\` or `\\?\UNC\`. The
   driver builds every file path with the path join of the platform. A
   refused server write goes to the null sink of the platform (`NUL` on
   Windows, or a sink in memory), never to a hard-coded `/dev/null`.
6. **Windows containment.** Before an inside-root check of `local_data_dir`,
   the driver removes a `\\?\` prefix BEFORE it resolves the path and again
   AFTER it (strip, resolve, strip). Without the first strip, a `..` in a
   `\\?\` path can stay in the resolved path (Python 3.9 and 3.10 do not
   normalise a `\\?\` path), and `\\?\D:\data\..\..\x` passes the check of
   the root `D:\data`. The driver compares a server path only in its
   normalised form, on both sides of the compare.
7. **Quoted SET name.** NPS accepts `SET "DATESTYLE" TO 'SQL'` and
   `SET "datestyle" TO 'SQL'` (proven live on NPS 7.2 and 11.2). The SET
   DATESTYLE guard must read a double-quoted parameter name by its content,
   with no case difference and with `""` as one quote, as well as the plain
   word. This applies after `SET SESSION` or `SET LOCAL` and after a comment.
8. **Log and exception privacy.** A WARNING or INFO log line and an
   exception message carry no part of the server's reject reason. A
   letters-only prefix of the reason still leaks a letters-only field value,
   such as a name or a code, so no prefix of the reason is allowed. Use only
   fixed driver text, the row number, the CSV line, the column number, the
   driver's own column type, the count of bad rows and the SQLSTATE. The full
   reason goes only to `bad_rows` and to a DEBUG line. A value that the driver
   refuses is named by its row, its column and the code point and position of
   the character. No part of a value appears in an exception message: the text
   "the year 12345 is outside" is a leak. Test: feed the reason
   `Bad numeric value Smith in column 3`. Assert that `Smith` is absent from
   the WARNING line and from the exception text, and that the full reason is
   in `bad_rows`.

9. **`local_data_dir` logs off Linux.** With `local_data_dir` set, the
   driver must also write the `.nzlog` of a load where it has no secure
   directory walk (Windows, and macOS where the walk is not available). It
   creates the log relative to the work directory that the load created
   (create new, no link follow), or it keeps the log in memory. Test: force
   the branch with no walk; one bad row with `max_errors=0` gives the
   bad-rows error that names that row.
10. **Sparse CSV line map.** To name the CSV line of a bad row, the driver
    keeps only the records whose line is not the last kept line plus the
    record distance (the first record, a record after a skipped empty line
    or after a quoted line break). One entry per record (8 bytes a row) is
    too much for a load of 200 million rows. As an alternative, the driver
    can read the CSV file again for the few bad rows after the load.
11. **Rule keys.** Every key of `csv_rules` and `escape_rules`, and every
    encoding, float form, text kind, type limit and placeholder of the rows
    of `bulk-load.json`, is one that the driver implements. The driver
    refuses any other key or value when it reads the file. The driver runs these five checks on the active rows
    only, as the Python reference `_check_rule_keys` in `load.py` does:
    (a) a `type_rules` limit stat is a known stat, and its keys are only
    `stat`, `min` and `max`; (b) the placeholders of a `type_rules` template
    are known; (c) the placeholders of `using_options` are only `maxerrors`
    or `logdir`; (d) `value_refusals.ignore_case` is a boolean; (e)
    `escape_rules.escape` is exactly 1 character. The driver never applies a
    hard-coded behaviour to a value that it does not know, and it never reads
    an unknown encoding as ASCII. Test: one offline test per check with a bad
    copy of the file: the stat `min_valu` for (a), the template
    `NUMERIC({precison},0)` for (b), the option `{log_dir}` for (c), a
    non-boolean `ignore_case` for (d), and a 2-character `escape` for (e).
    Each test asserts that the driver refuses the file.

12. **Name trim.** Blanks around a PLAIN name are not part of the name, as
    in SQL: `" id"` and `"id "` fold to ID, and the CSV header `id, name`
    gives the columns ID and NAME. The trim is in the ONE fold function of
    the driver (section 5.1), before the fold, so the catalog API and the
    load read a name the same way. The refusals of section 7.2 read the
    trimmed name, and a name of blanks only is empty. A quoted name keeps
    the blanks inside its quotes (`'" a "'` is the name ` a `).
13. **Windows same file.** When a check skips the device compare on
    Windows, the check returns false if the inode (file index) is 0. The
    check still compares the device of the two `lstat` results of the names.
    Test: two names with inode 0 return false. A differing device returns
    false.

14. **Drain types.** The recovery drain after a cancel, a timeout or an error
    reads every frame type that the load can see. That includes `e` (log
    file, to a null sink) and `x` (parser abort), through to `Z`. A drain
    that treats an unknown type as fatal closes the socket mid-answer (#188).
    Test: a die-style timeout, meaning an exception raised by the timer and
    not only `cancel()`, followed by the frames `e`, `x` and `Z`. The
    connection stays usable.

15. **Value check for every kind.** A value given with an explicit kind
    (float, integer, decimal, date and so on) is checked as text before any
    conversion. `1,5` for a float is a data error, never `1`. A DateTime or
    Timestamp with a sub-microsecond fraction is refused, never cut. Test:
    `1,5` for a float raises the data error. A timestamp with 7 fractional
    digits is refused and not truncated.

16. **Drain after E.** The drain that runs after an `E` error, not only after
    a cancel, also reads `e` and `x` frames with their real layouts. Test:
    the frames `E`, `e`, `Z` and the frames `E`, `x` (with a non-zero field),
    `Z`. Each sequence drains to `Z` and the connection stays usable.

17. **Windows inode 0.** Where the platform gives inode 0 for every file
    (Erlang on Windows), an inode compare proves nothing. The driver then
    needs another proof for its own file: the size and a hash of what it
    wrote, or a handle kept open from creation. The driver documents the
    proof in a code comment. Test: with inode 0 for every file, a file whose
    hash differs from the written content is refused.

18. **Failed load in caller transaction.** When a load runs inside the
    caller's open transaction, and the driver fails it after the server's
    INSERT may have run, the driver marks that transaction failed. These
    cases count: the log is outside the work directory, MAXERRORS is
    ignored, the file is never read, the count is above the rows sent, or any
    other driver check fails. Only ROLLBACK may run after that. COMMIT throws
    (SQLSTATE 25P02, or 40000 as in node). Test: for each failure case,
    COMMIT throws and ROLLBACK works.

19. **Late file request.** The drain after a cancel answers a late `l` (file
    request) frame with the error frame. It then reads on to `Z`. Test: a
    cancel, then a late `l` frame, then the error frame and `Z`. The driver
    sends the error frame in answer to `l`, and the connection stays open.

## 8. Done means

- Offline tests per the driver's step in `.github/workflows/ci.yml`.
- A live run on BOTH appliances with real output.
- README, SKILL.md and CHANGELOG of the driver updated.
- A changed committed binary (wheel, jar, library) rebuilt clean and
  committed with its source. The coordinator bundles the installers.

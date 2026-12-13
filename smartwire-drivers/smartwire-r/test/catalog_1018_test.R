# Offline test (#1018): the catalog API and the DDL reconstruction against
# the in-process fake appliance. The catalog rows of the DDL tests were
# recorded live on NPS 7.2 (the database name is TESTDB, the owner OWNER);
# the expected DDL text is the output of the reference reader
# packaging/catalog_queries.py for the same rows.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "R/catalog.R"))
source(file.path(here, "test/fake_nps.R"))

# ---- helpers ----------------------------------------------------------------------

# A data row with NULLs (NA) and any number of columns.
fDn <- function(vals) {
  bits <- integer((length(vals) + 7L) %/% 8L)
  for (i in seq_along(vals)) if (!is.na(vals[i])) {
    k <- (i - 1L) %/% 8L + 1L
    bits[k] <- bitwOr(bits[k], bitwShiftL(1L, 7L - (i - 1L) %% 8L))
  }
  b <- as.raw(bits)
  for (v in vals[!is.na(vals)]) b <- c(b, .pack_i32(nchar(v, "bytes") + 4L), charToRaw(v))
  fmsg("D", b)
}
# The answer of one SELECT: the columns (upper case, as NPS sends them) and rows.
answer <- function(cols, rows = list())
  c(fP(), fT(toupper(cols)), if (length(rows)) do.call(c, lapply(rows, fDn)),
    fC(paste("SELECT", length(rows))), fZ())
cols_of <- function(key) unlist(.sw_cat_query_row(.sw_cat_doc(), key, c(11L, 2L))$columns)
ans <- function(key, rows = list()) answer(cols_of(key), rows)
v72 <- function() answer("version", list("Release 7.2.1.11-P2 [Build 7]"))
v112 <- function() answer("version", list("Release 11.2.1.10 [Build 300]"))
# A fake connection whose version is known: the next call sends only its query.
fake_v <- function(version = c(11L, 2L, 1L, 10L)) {
  f <- fake_open()
  f$con$nps_version <- version
  f$con$identifier_case <- "UPPERCASE"      # (section 5.1) a plain name folds with no extra query
  # A call that sends a statement with no queued answer must fail fast,
  # not wait: so a removed guard shows as a failure, not as a hang.
  f$con$query_timeout <- 5
  f
}
err_of <- function(expr) tryCatch({ expr; NULL }, error = function(e) e)
must_fail <- function(expr, pattern, class = "smartwire_error") {
  e <- err_of(expr)
  if (is.null(e)) stop("expected an error matching '", pattern, "', but the call succeeded", call. = FALSE)
  if (!inherits(e, class)) stop("expected class ", class, ", got ", paste(class(e), collapse = "/"),
                                ": ", conditionMessage(e), call. = FALSE)
  if (!grepl(pattern, conditionMessage(e), fixed = TRUE))
    stop("expected '", pattern, "' in: ", conditionMessage(e), call. = FALSE)
  e
}
# (#1018) The fake answers are queued before the call, so the driver can
# read its answer while its own last small write still waits in the client
# socket (Nagle). So wait for the statements that a check expects, at most
# 10 s; then wait 0.2 s more, so that one statement too many shows too.
sent_n <- function(f, n) {
  got <- character(0)
  t0 <- Sys.time()
  repeat {
    got <- c(got, fake_sent(f))
    if (length(got) >= n || as.numeric(Sys.time() - t0, units = "secs") > 10) break
    Sys.sleep(0.05)
  }
  Sys.sleep(0.2)
  c(got, fake_sent(f))
}
nothing_sent <- function(f) stopifnot(identical(sent_n(f, 0L), character(0)))
with_file <- function(text, code) {
  p <- tempfile(fileext = ".json")
  if (!is.null(text)) writeBin(charToRaw(text), p)
  old <- options(smartwire.catalog_file = p)
  on.exit({ options(old); unlink(p) })
  code
}

# ---- the file ---------------------------------------------------------------------

local({
  master <- file.path(here, "..", "catalog-queries.json")
  copy <- file.path(here, "inst", "catalog-queries.json")
  if (!file.exists(master)) {
    cat("skip copy_equals_master: the master smartwire-drivers/catalog-queries.json is not here\n")
    return(invisible())
  }
  stopifnot(identical(readBin(master, "raw", file.size(master)), readBin(copy, "raw", file.size(copy))))
  cat("ok copy_equals_master\n")
})

local({
  doc <- .sw_cat_doc()
  stopifnot(length(doc$queries) >= 20L, identical(doc$parameter_contract$like_escape, "\\"))
  # A missing, broken or newer file is an error, never an empty catalog,
  # and the call sends nothing.
  f <- fake_open(); on.exit(fake_close(f))
  with_file(NULL, {
    must_fail(sw_tables(f$con), "cannot read")
    nothing_sent(f)
  })
  with_file("{\"version\": 1, \"queries\": [", must_fail(.sw_cat_doc(), "cannot parse"))
  with_file(sub("\"version\": 1", "\"version\": 2", paste(readLines(.sw_cat_path(), warn = FALSE), collapse = "\n")),
            must_fail(.sw_cat_doc(), "file version 2 is not supported"))
  with_file("{\"version\": 1, \"_about\": \"x\", \"parameter_contract\": {\"identifier_case\": \"stored\", \"like_escape\": \"\\\\\"}, \"queries\": [], \"ddl\": {}}",
            must_fail(.sw_cat_doc(), "'queries' must be a non-empty list"))
  old <- options(smartwire.catalog_file = c("a", "b")); must_fail(.sw_cat_doc(), "one file path"); options(old)
  cat("ok file_errors_are_errors\n")
})

# ---- versions -------------------------------------------------------------------------

VERSIONED <- '{"_about": "test", "version": 1,
 "parameter_contract": {"identifier_case": "stored", "like_escape": "\\\\", "empty_means": ["not_found", "empty"]},
 "identifier_folds": {"query": "identifier_case", "name_params": ["schema", "relation"], "pattern_params": [], "rows": [
  {"rule_order": 10, "is_active": true, "identifier_case": "UPPERCASE", "fold": "upper"}]},
 "queries": [
  {"key": "nps_version", "rule_order": 10, "is_active": true, "min_nps": "7.2", "max_nps": null, "view": null,
   "empty_means": "not_found", "sql": "SELECT version() AS version", "params": [], "columns": ["version"]},
  {"key": "things", "rule_order": 30, "is_active": true, "min_nps": "7.2", "max_nps": null, "view": "_v_any",
   "empty_means": "empty", "sql": "SELECT name FROM {FROM}", "params": [], "columns": ["name"]},
  {"key": "things", "rule_order": 20, "is_active": true, "min_nps": "7.2", "max_nps": "7.2", "view": "_v_seven",
   "empty_means": "empty", "sql": "SELECT name FROM {FROM}", "params": [], "columns": ["name"]},
  {"key": "things", "rule_order": 10, "is_active": true, "min_nps": "11.0", "max_nps": null, "view": "_v_eleven",
   "empty_means": "empty", "sql": "SELECT name FROM {FROM}", "params": [], "columns": ["name"]},
  {"key": "things", "rule_order": 5, "is_active": false, "min_nps": null, "max_nps": null, "view": "_v_off",
   "empty_means": "empty", "sql": "SELECT name FROM {FROM}", "params": [], "columns": ["name"]},
  {"key": "by_ident", "rule_order": 10, "is_active": true, "min_nps": "7.2", "view": null, "empty_means": "empty",
   "sql": "SELECT name FROM t WHERE x = :db", "params": [{"name": "db", "kind": "identifier", "required": true}],
   "columns": ["name"]},
  {"key": "by_unknown", "rule_order": 10, "is_active": true, "min_nps": "7.2", "view": null, "empty_means": "empty",
   "sql": "SELECT name FROM t WHERE x = :zz", "params": [], "columns": ["name"]},
  {"key": "opt_value", "rule_order": 10, "is_active": true, "min_nps": "7.2", "view": null, "empty_means": "empty",
   "sql": "SELECT name FROM t WHERE x = :v AND y = \'a:b\' AND z = 1::INT", "params": [{"name": "v", "kind": "value", "required": false, "default": null}],
   "columns": ["name"]},
  {"key": "ident_of_value", "rule_order": 10, "is_active": true, "min_nps": "7.2", "view": null, "empty_means": "empty",
   "sql": "SELECT name FROM {IDENT:v}", "params": [{"name": "v", "kind": "value", "required": true}], "columns": ["name"]},
  {"key": "opt_ident", "rule_order": 10, "is_active": true, "min_nps": "7.2", "view": null, "empty_means": "empty",
   "sql": "SELECT name FROM {IDENT:d}", "params": [{"name": "d", "kind": "identifier", "required": false, "default": null}],
   "columns": ["name"]},
  {"key": "no_view", "rule_order": 10, "is_active": true, "min_nps": "7.2", "view": null, "empty_means": "empty",
   "sql": "SELECT name FROM {FROM}", "params": [], "columns": ["name"]},
  {"key": "thing", "rule_order": 10, "is_active": true, "min_nps": "7.2", "view": "_v_any", "empty_means": "not_found",
   "sql": "SELECT name FROM {FROM} WHERE name = :thing", "params": [{"name": "thing", "kind": "value", "required": true}],
   "columns": ["name"]}],
 "ddl": {"statement_terminator": ";", "objects": [
  {"object": "silent", "rule_order": 10, "is_active": true, "min_nps": "7.2",
   "params": [{"name": "thing", "kind": "value", "required": true}], "sources": {"thing": "thing"},
   "object_source": "thing", "guards": [], "clause_order": ["c"],
   "clauses": {"c": {"if_set": "no_such_field", "template": "CREATE THING {name:ident}"}}}]}}'

local({
  stopifnot(identical(.sw_cat_parse_version("Release 7.2.1.11-P2 [Build 7]"), c(7L, 2L, 1L, 11L)),
            identical(.sw_cat_parse_version("Release 11.2.1.10 [Build 300]"), c(11L, 2L, 1L, 10L)))
  must_fail(.sw_cat_parse_version("no number"), "no NPS version")
  with_file(VERSIONED, {
    pick <- function(v) .sw_cat_query_row(.sw_cat_doc(), "things", v)$view
    # max_nps "7.2" holds 7.2.1.11; the inactive row never wins.
    stopifnot(identical(pick(c(7L, 2L, 1L, 11L)), "_v_seven"), identical(pick(c(11L, 2L, 1L, 10L)), "_v_eleven"),
              identical(pick(c(8L, 0L)), "_v_any"))
    must_fail(pick(c(7L, 1L, 5L)), "no active row for the catalog query 'things' on NPS 7.1.5")
    # Through a connection: the version query once, then the row for 7.2.
    f <- fake_open(); on.exit(fake_close(f))
    fake_serve(f, v72(), answer("name", list("A")))
    stopifnot(identical(sw_catalog_query(f$con, "things")$name, "A"))
    stopifnot(identical(sent_n(f, 2), c("SELECT version() AS version", "SELECT name FROM _v_seven")))
    stopifnot(identical(sw_nps_version(f$con), c(7L, 2L, 1L, 11L)),
              identical(f$con$db_version, "Release 7.2.1.11-P2 [Build 7]"))
    # The version is kept: the next call sends its query only.
    fake_serve(f, answer("name", list("B")))
    sw_catalog_query(f$con, "things")
    stopifnot(identical(sent_n(f, 1), "SELECT name FROM _v_seven"))
    # The text that dbGetInfo() keeps serves too: no version query.
    g <- fake_open(); on.exit(fake_close(g), add = TRUE)
    g$con$db_version <- "Release 11.2.1.10 [Build 300]"
    fake_serve(g, answer("name"))
    stopifnot(nrow(sw_catalog_query(g$con, "things")) == 0L,
              identical(sent_n(g, 1), "SELECT name FROM _v_eleven"))
    # An older server has no row: an error, and nothing after the version query.
    h <- fake_open(); on.exit(fake_close(h), add = TRUE)
    fake_serve(h, answer("version", list("Release 7.1.0.5 [Build 1]")))
    must_fail(sw_catalog_query(h$con, "things"), "no active row")
    stopifnot(identical(sent_n(h, 1), "SELECT version() AS version"))
    # No version row, or two, is an error, never a guess.
    k <- fake_open(); on.exit(fake_close(k), add = TRUE)
    fake_serve(k, answer("version", list("Release 7.2.1.11-P2 [Build 7]", "Release 11.2.1.10 [Build 300]")))
    must_fail(sw_nps_version(k$con), "2 version rows, not 1")
  })
  cat("ok version_row_choice\n")
})

local({
  # Guards that only a row of another file can reach.
  with_file(VERSIONED, {
    f <- fake_v(c(7L, 2L, 1L, 11L)); on.exit(fake_close(f))
    must_fail(sw_catalog_query(f$con, "by_ident", db = "D"), "uses :db, which is not a value parameter")
    must_fail(sw_catalog_query(f$con, "by_unknown"), "uses :zz, which is not a value parameter")
    must_fail(sw_catalog_query(f$con, "opt_value"), "needs the parameter 'v'")
    must_fail(sw_catalog_query(f$con, "ident_of_value", v = "T"), "{IDENT:v} is not an identifier parameter")
    must_fail(sw_catalog_query(f$con, "opt_ident"), "needs the identifier 'd'")
    must_fail(sw_catalog_query(f$con, "no_view"), "uses {FROM} but has no view")
    must_fail(sw_catalog_query(f$con, "things", list(1)), "each parameter needs one unique name")
    nothing_sent(f)
    # Quoted text and '::' casts of the template are not placeholders.
    stopifnot(identical(.sw_cat_build(.sw_cat_query_row(.sw_cat_doc(), "opt_value", c(7L, 2L)), list(v = "q")),
                        "SELECT name FROM t WHERE x = 'q' AND y = 'a:b' AND z = 1::INT"))
    # A DDL rule that renders no statement is an error, never empty DDL.
    fake_serve(f, answer("name", list("N")))
    must_fail(sw_ddl(f$con, "silent", "N"), "the rules gave no DDL")
    stopifnot(length(sent_n(f, 1)) == 1L)
  })
  # A view name that is not a _v_ name never reaches the SQL text.
  bad <- sub('"view": "_v_any"', '"view": "_v_any; DROP TABLE t"', VERSIONED, fixed = TRUE)
  with_file(bad, must_fail(.sw_cat_doc(), "'view' and 'xdb_view' must be _v_ view names"))
  cat("ok guards_of_other_rows\n")
})

# ---- SQL text: placeholders and quoting -------------------------------------------------------

local({
  doc <- .sw_cat_doc()
  b <- function(key, ...) .sw_cat_build(.sw_cat_query_row(doc, key, c(11L, 2L)), list(...))
  # {FROM} with "<database>"..view; a double quote in a name is doubled; a
  # value with ":schema" in it is not filled again; an int is bare.
  stopifnot(identical(b("schemas", database = 'SW"T', schema_pattern = "A:schema", min_schemaid = 0),
    "SELECT database, schema, owner, schemaid FROM \"SW\"\"T\".._v_schema WHERE schema LIKE 'A:schema' AND schemaid > 0 ORDER BY database, schema"))
  # Hostile values stay inside one literal; '\1' and '$1' are not read as
  # replacement patterns.
  stopifnot(identical(b("tables", schema_pattern = "x'; DROP TABLE t; --", table_pattern = "\\1$1", database = "DB"),
    "SELECT database, schema, tablename, objtype, owner, description, objid FROM \"DB\".._v_table WHERE schema LIKE 'x''; DROP TABLE t; --' AND tablename LIKE '\\1$1' AND objtype LIKE '%' AND objid > 200000 ORDER BY database, schema, tablename"))
  stopifnot(identical(b("table", schema = ":relation", relation = "T'1", min_objid = 5),
    "SELECT database, schema, tablename, objtype, owner, description, objid FROM _v_table WHERE schema = ':relation' AND tablename = 'T''1' AND objid > 5"))
  # A value that looks like a placeholder of the file stays a literal.
  stopifnot(grepl("WHERE schema LIKE '{IDENT:schema}' AND tablename LIKE '{FROM}'",
                  b("tables", schema_pattern = "{IDENT:schema}", table_pattern = "{FROM}"), fixed = TRUE))
  # {FROM:_v_x} takes the database too.
  stopifnot(grepl("FROM \"D x\".._v_table_organize_column o JOIN \"D x\".._v_table t ON",
                  b("organize_columns", schema = "S", relation = "R", database = "D x"), fixed = TRUE))
  # {IDENT:name}; the '...' text and the '::' of the template stay as they are.
  sq <- b("sequence_attributes", database = "D", schema = "S", sequence = 'Q"q')
  stopifnot(endsWith(sq, "FROM \"D\".\"S\".\"Q\"\"q\""), grepl("WHEN 20 THEN 'BIGINT'", sq, fixed = TRUE))
  # Defaults: NULL and NA mean the default ('%', 200000); a negative int
  # gets a space, so that it never makes '--'.
  stopifnot(grepl("schema LIKE '%' AND seqname LIKE '%' AND objid >  -3",
                  b("sequences", schema_pattern = NA, sequence_pattern = NULL, min_objid = -3), fixed = TRUE))
  cat("ok placeholders_and_quoting\n")
})

local({
  # The same through the public functions: the SQL that reaches the server.
  f <- fake_v(); on.exit(fake_close(f))
  fake_serve(f, ans("tables"))
  sw_tables(f$con, "\"x'; DROP TABLE t; --\"", schema_pattern = "\"$1\\1\"")
  stopifnot(identical(sent_n(f, 1),
    "SELECT database, schema, tablename, objtype, owner, description, objid FROM _v_table WHERE schema LIKE '$1\\1' AND tablename LIKE 'x''; DROP TABLE t; --' AND objtype LIKE '%' AND objid > 200000 ORDER BY database, schema, tablename"))
  fake_serve(f, ans("views"))
  sw_views(f$con, database = 'A"B', include_system = TRUE)
  stopifnot(grepl("FROM \"A\"\"B\".._v_view WHERE schema LIKE '%' AND viewname LIKE '%' AND objid > 0 ORDER",
                  sent_n(f, 1), fixed = TRUE))
  cat("ok public_functions_send_quoted_sql\n")
})

local({
  # Bad parameters stop before any I/O.
  f <- fake_v(); on.exit(fake_close(f))
  must_fail(sw_tables(f$con, database = ""), "must not be empty"); nothing_sent(f)
  must_fail(sw_tables(f$con, database = as.raw(c(0x41, 0, 0x42))), "must be one text"); nothing_sent(f)
  must_fail(sw_tables(f$con, database = c("A", "B")), "must be one text"); nothing_sent(f)
  # An R string cannot hold a NUL: R refuses it before the driver sees it.
  stopifnot(inherits(err_of(rawToChar(as.raw(c(0x41, 0, 0x42)))), "error"))
  must_fail(sw_catalog_query(f$con, "columns", relation = "T"), "needs the parameter 'schema'"); nothing_sent(f)
  must_fail(sw_catalog_query(f$con, "sequence_attributes", database = "D", schema = "S"),
            "needs the parameter 'sequence'"); nothing_sent(f)
  must_fail(sw_catalog_query(f$con, "sequence_attributes", database = "D", schema = "S", sequence = ""),
            "must not be empty"); nothing_sent(f)
  must_fail(sw_catalog_query(f$con, "tables", bogus = 1), "has no parameter bogus"); nothing_sent(f)
  must_fail(sw_catalog_query(f$con, "tables", min_objid = "1; DROP TABLE t"), "must be one whole number")
  must_fail(sw_catalog_query(f$con, "tables", min_objid = 1.5), "must be one whole number")
  must_fail(sw_catalog_query(f$con, "tables", min_objid = TRUE), "must be one whole number")
  must_fail(sw_catalog_query(f$con, "table", schema = 5, relation = "T"), "must be one text")
  must_fail(sw_catalog_query(f$con, "table", schema = c("A", "B"), relation = "T"), "must be one text")
  must_fail(sw_tables(f$con, include_system = NA), "include_system must be TRUE or FALSE")
  must_fail(sw_catalog_query(f$con, "no_such_key"), "no active row for the catalog query 'no_such_key'")
  nothing_sent(f)
  stopifnot(identical(sw_like_escape(c("A_B%C\\D", "plain")), c("A\\_B\\%C\\\\D", "plain")))
  must_fail(sw_like_escape(NA_character_), "no NA")
  cat("ok bad_parameters_send_nothing\n")
})

# ---- answers: empty_means, server errors, columns -------------------------------------------

local({
  f <- fake_v(); on.exit(fake_close(f))
  # not_found: no row of an exact lookup is an error.
  fake_serve(f, ans("columns"))
  e <- must_fail(sw_columns(f$con, "NONE", schema = "ADMIN"), "no such object", "smartwire_not_found")
  stopifnot(inherits(e, "smartwire_error"), grepl("relation=NONE", conditionMessage(e), fixed = TRUE))
  sent_n(f, 1)
  # empty: no row is a valid answer with the columns of the file.
  fake_serve(f, ans("distribution_columns"))
  d <- sw_catalog_query(f$con, "distribution_columns", schema = "ADMIN", relation = "R")
  stopifnot(is.data.frame(d), nrow(d) == 0L, identical(names(d), cols_of("distribution_columns")))
  sent_n(f, 1)
  # sw_keys: no such table is not_found, and no key query goes out.
  fake_serve(f, ans("table"))
  must_fail(sw_keys(f$con, "NONE", schema = "ADMIN"), "found no row", "smartwire_not_found")
  stopifnot(length(sent_n(f, 1)) == 1L)
  # sw_keys of a table with no key: four empty lists.
  fake_serve(f, ans("table", list(c("TESTDB", "ADMIN", "R", "TABLE", "OWNER", NA, "200101"))),
             ans("primary_key"), ans("unique_keys"), ans("foreign_keys"), ans("referencing_keys"))
  k <- sw_keys(f$con, "R", schema = "ADMIN")
  stopifnot(identical(names(k), c("primary_key", "unique_keys", "foreign_keys", "referencing_keys")),
            all(vapply(k, nrow, 0L) == 0L), length(sent_n(f, 5)) == 5L)
  cat("ok not_found_against_empty\n")
})

local({
  f <- fake_v(); on.exit(fake_close(f))
  # A server error raises; it is never an empty data frame.
  fake_serve(f, fP(), fE("Permission denied on \"_V_TABLE\"."), fZ())
  must_fail(sw_tables(f$con), "Permission denied")
  fake_serve(f, fP(), fE("relation does not exist TESTDB.ADMIN._V_RELATION_COLUMN"), fZ())
  must_fail(sw_columns(f$con, "T", schema = "ADMIN"), "relation does not exist")
  # Other columns than the file names: an error, never a value under a
  # wrong name.
  fake_serve(f, answer(c("database", "schema", "name")))
  must_fail(sw_tables(f$con), "the server gave the columns")
  # A statement with no row set is not "no rows".
  fake_serve(f, fP(), fC("CREATE TABLE"), fZ())
  must_fail(sw_tables(f$con), "0 row sets, not 1")
  # The session query: no current schema is an error, not the schema NA.
  fake_serve(f, answer(c("database", "schema"), list(c("TESTDB", NA))))
  must_fail(sw_columns(f$con, "T"), "did not give the current database and schema")
  sent_n(f, 5)
  # schema = NULL is the current schema.
  fake_serve(f, answer(c("database", "schema"), list(c("TESTDB", "ADMIN"))),
             ans("columns", list(c("TESTDB", "ADMIN", "T", "TABLE", "1", "X", "INTEGER", "false", NA, NA, "23", "4"))))
  stopifnot(identical(sw_columns(f$con, "T")$attname, "X"))
  s <- sent_n(f, 2)
  if (!(identical(s[1], "SELECT CURRENT_CATALOG AS database, CURRENT_SCHEMA AS schema") &&
        isTRUE(grepl("WHERE schema = 'ADMIN' AND name = 'T'", s[2], fixed = TRUE))))
    stop("the session default sent: ", paste(s, collapse = " | "), call. = FALSE)
  # A DBI connection (an S4 object with the slot ptr) works too.
  setClass("I1018Con", representation(ptr = "environment"))
  fake_serve(f, ans("databases", list(c("TESTDB", "OWNER", "200100", "ADMIN", "LATIN9"))))
  stopifnot(identical(sw_databases(new("I1018Con", ptr = f$con))$database, "TESTDB"))
  sent_n(f, 1)
  must_fail(sw_tables(list()), "must be an sw_connect() connection")
  cat("ok errors_are_never_empty_results\n")
})

# ---- all databases: the xdb view and its fallback ------------------------------------------

local({
  row1 <- c("DB1", "ADMIN", "T1", "TABLE", "OWNER", NA, "200101")
  row2 <- c("DB2", "ADMIN", "T2", "TABLE", "OWNER", NA, "200102")
  # The _xdb view answers: one query.
  f <- fake_v(); on.exit(fake_close(f))
  fake_serve(f, ans("tables", list(row1, row2)))
  stopifnot(identical(sw_tables(f$con, all_databases = TRUE)$tablename, c("T1", "T2")))
  s <- sent_n(f, 1)
  stopifnot(length(s) == 1L, grepl("FROM _v_table_xdb WHERE", s, fixed = TRUE))
  # The _xdb view is refused: the view of each database.
  fake_serve(f, fP(), fE("Permission denied on \"_V_TABLE_XDB\"."), fZ(),
             ans("databases", list(c("DB1", "OWNER", "1", "ADMIN", "LATIN9"), c("DB2", "OWNER", "2", "ADMIN", "LATIN9"))),
             ans("tables", list(row1)), ans("tables", list(row2)))
  got <- sw_tables(f$con, "T%", all_databases = TRUE)
  stopifnot(identical(got$tablename, c("T1", "T2")), identical(got$database, c("DB1", "DB2")))
  s <- sent_n(f, 4)
  stopifnot(length(s) == 4L, grepl("_v_table_xdb", s[1], fixed = TRUE), grepl("FROM _v_database", s[2], fixed = TRUE),
            grepl("FROM \"DB1\".._v_table WHERE schema LIKE '%' AND tablename LIKE 'T%'", s[3], fixed = TRUE),
            grepl("FROM \"DB2\".._v_table", s[4], fixed = TRUE))
  # Another error is the answer: no fallback.
  fake_serve(f, fP(), fE("relation does not exist _V_TABLE_XDB"), fZ())
  must_fail(sw_tables(f$con, all_databases = TRUE), "relation does not exist")
  stopifnot(length(sent_n(f, 1)) == 1L)
  # A database that refuses the read fails the whole call.
  fake_serve(f, fP(), fE("Permission denied on \"_V_TABLE_XDB\"."), fZ(),
             ans("databases", list(c("DB1", "OWNER", "1", "ADMIN", "LATIN9"), c("DB2", "OWNER", "2", "ADMIN", "LATIN9"))),
             ans("tables", list(row1)), fP(), fE("Permission denied on \"_V_TABLE\"."), fZ())
  e <- must_fail(sw_tables(f$con, all_databases = TRUE), "(database \"DB2\"; the cross-database view")
  stopifnot(length(sent_n(f, 4)) == 4L)
  # In an open transaction a refusal would fail the transaction: the reader
  # reads each database and does not try the _xdb view.
  f$con$in_tx <- TRUE
  fake_serve(f, ans("databases", list(c("DB1", "OWNER", "1", "ADMIN", "LATIN9"))), ans("tables", list(row1)))
  stopifnot(identical(sw_tables(f$con, all_databases = TRUE)$tablename, "T1"))
  s <- sent_n(f, 2)
  stopifnot(length(s) == 2L, !any(grepl("_xdb", s, fixed = TRUE)))
  f$con$in_tx <- FALSE
  # A database argument, or a query with no _xdb view: refused, nothing
  # sent, also in a transaction.
  for (tx in c(FALSE, TRUE)) {
    f$con$in_tx <- tx
    must_fail(sw_tables(f$con, database = "DB1", all_databases = TRUE), "takes no database parameter")
    must_fail(sw_catalog_query(f$con, "procedures", all_databases = TRUE), "has no cross-database view")
  }
  f$con$in_tx <- FALSE
  must_fail(sw_tables(f$con, all_databases = "yes"), "all_databases must be TRUE or FALSE")
  nothing_sent(f)
  cat("ok xdb_view_and_fallback\n")
})

# ---- DDL from recorded catalog rows ------------------------------------------------------------

REC <- list(
  list(key = "table", rows = list(c("TESTDB", "ADMIN", "I1018_PARENT", "TABLE", "OWNER", NA, "200101"))),
  list(key = "columns", rows = list(c("TESTDB", "ADMIN", "I1018_PARENT", "TABLE", "1", "ID", "INTEGER", "true", NA, NA, "23", "4"))),
  list(key = "primary_key", rows = list(c("TESTDB", "ADMIN", "I1018_PARENT", "I1018_PARENT_PK", "1", "ID", "NOT DEFERRABLE", "INITIALLY IMMEDIATE"))),
  list(key = "unique_keys", rows = list()),
  list(key = "foreign_keys", rows = list()),
  list(key = "distribution_columns", rows = list(c("TESTDB", "ADMIN", "I1018_PARENT", "1", "ID"))),
  list(key = "organize_columns", rows = list()),
  list(key = "table", rows = list(c("TESTDB", "ADMIN", "I1018_T", "TABLE", "OWNER", "issue 1018 table", "200101"))),
  list(key = "columns", rows = list(c("TESTDB", "ADMIN", "I1018_T", "TABLE", "1", "ID", "INTEGER", "true", NA, NA, "23", "4"),
    c("TESTDB", "ADMIN", "I1018_T", "TABLE", "2", "CUST", "CHARACTER VARYING(20)", "true", "'x'::\"NVARCHAR\"", "customer's name", "1043", "20"),
    c("TESTDB", "ADMIN", "I1018_T", "TABLE", "3", "AMT", "NUMERIC(12,3)", "false", "0", NA, "1700", "19"),
    c("TESTDB", "ADMIN", "I1018_T", "TABLE", "4", "FLAG", "BOOLEAN", "false", "'f'::BOOL", NA, "16", "1"),
    c("TESTDB", "ADMIN", "I1018_T", "TABLE", "5", "PID", "INTEGER", "false", NA, NA, "23", "4"))),
  list(key = "primary_key", rows = list(c("TESTDB", "ADMIN", "I1018_T", "I1018_T_PK", "1", "ID", "NOT DEFERRABLE", "INITIALLY IMMEDIATE"),
    c("TESTDB", "ADMIN", "I1018_T", "I1018_T_PK", "2", "CUST", "NOT DEFERRABLE", "INITIALLY IMMEDIATE"))),
  list(key = "unique_keys", rows = list(c("TESTDB", "ADMIN", "I1018_T", "I1018_T_UQ", "1", "AMT", "NOT DEFERRABLE", "INITIALLY IMMEDIATE"))),
  list(key = "foreign_keys", rows = list(c("TESTDB", "ADMIN", "I1018_T", "I1018_T_FK", "1", "PID", "TESTDB", "ADMIN", "I1018_PARENT", "ID", "1", "NO ACTION", "CASCADE", "UNSPECIFIED", "NOT DEFERRABLE", "INITIALLY IMMEDIATE", "I1018_PARENT_PK"))),
  list(key = "distribution_columns", rows = list(c("TESTDB", "ADMIN", "I1018_T", "1", "CUST"),
    c("TESTDB", "ADMIN", "I1018_T", "2", "ID"))),
  list(key = "organize_columns", rows = list(c("TESTDB", "ADMIN", "I1018_T", "1", "AMT"))),
  list(key = "table", rows = list(c("TESTDB", "ADMIN", "I1018_R", "TABLE", "OWNER", NA, "200101"))),
  list(key = "columns", rows = list(c("TESTDB", "ADMIN", "I1018_R", "TABLE", "1", "X", "INTEGER", "false", NA, NA, "23", "4"))),
  list(key = "primary_key", rows = list()),
  list(key = "unique_keys", rows = list()),
  list(key = "foreign_keys", rows = list()),
  list(key = "distribution_columns", rows = list()),
  list(key = "organize_columns", rows = list()),
  list(key = "view", rows = list(c("TESTDB", "ADMIN", "I1018_V", "OWNER", "issue 1018 view", "SELECT I1018_T.\"ID\", I1018_T.CUST FROM ADMIN.I1018_T WHERE (I1018_T.AMT > '0'::NUMERIC);", "VIEW"))),
  list(key = "procedure_definition", rows = list(c("TESTDB", "ADMIN", "I1018_P", "I1018_P(INTEGER, CHARACTER VARYING(20))", "(INTEGER, CHARACTER VARYING(20))", "INTEGER", "false", "false", "OWNER", NA, "\nBEGIN\n  RETURN $1 + 1;\nEND;\n"))),
  list(key = "sequence_attributes", rows = list(c("I1018_SEQ", "BIGINT", "20", "5", "3", "1", "1000", "true", "false", "1", "5"))),
  list(key = "synonym", rows = list(c("TESTDB", "ADMIN", "I1018_S", "TESTDB", "ADMIN", "I1018_T", "OWNER", NA)))
)
# The DDL that packaging/catalog_queries.py render_ddl() gives for these rows.
EXPECTED <- list(
  I1018_PARENT = "CREATE TABLE \"ADMIN\".\"I1018_PARENT\"\n(\n    \"ID\" INTEGER NOT NULL,\n    CONSTRAINT \"I1018_PARENT_PK\" PRIMARY KEY (\"ID\")\n)\nDISTRIBUTE ON (\"ID\");",
  I1018_T = c("CREATE TABLE \"ADMIN\".\"I1018_T\"\n(\n    \"ID\" INTEGER NOT NULL,\n    \"CUST\" CHARACTER VARYING(20) DEFAULT 'x'::\"NVARCHAR\" NOT NULL,\n    \"AMT\" NUMERIC(12,3) DEFAULT 0,\n    \"FLAG\" BOOLEAN DEFAULT 'f'::BOOL,\n    \"PID\" INTEGER,\n    CONSTRAINT \"I1018_T_PK\" PRIMARY KEY (\"ID\", \"CUST\"),\n    CONSTRAINT \"I1018_T_UQ\" UNIQUE (\"AMT\"),\n    CONSTRAINT \"I1018_T_FK\" FOREIGN KEY (\"PID\") REFERENCES \"ADMIN\".\"I1018_PARENT\" (\"ID\") ON UPDATE NO ACTION ON DELETE CASCADE\n)\nDISTRIBUTE ON (\"CUST\", \"ID\")\nORGANIZE ON (\"AMT\");",
              "COMMENT ON TABLE \"ADMIN\".\"I1018_T\" IS 'issue 1018 table';",
              "COMMENT ON COLUMN \"ADMIN\".\"I1018_T\".\"CUST\" IS 'customer''s name';"),
  I1018_R = "CREATE TABLE \"ADMIN\".\"I1018_R\"\n(\n    \"X\" INTEGER\n)\nDISTRIBUTE ON RANDOM;",
  I1018_V = c("CREATE OR REPLACE VIEW \"ADMIN\".\"I1018_V\" AS\nSELECT I1018_T.\"ID\", I1018_T.CUST FROM ADMIN.I1018_T WHERE (I1018_T.AMT > '0'::NUMERIC);",
              "COMMENT ON VIEW \"ADMIN\".\"I1018_V\" IS 'issue 1018 view';"),
  I1018_P = "CREATE OR REPLACE PROCEDURE \"ADMIN\".\"I1018_P\"(INTEGER, CHARACTER VARYING(20))\nRETURNS INTEGER\nEXECUTE AS CALLER\nLANGUAGE NZPLSQL AS\nBEGIN_PROC\nBEGIN\n  RETURN $1 + 1;\nEND;\nEND_PROC;",
  I1018_SEQ = "CREATE SEQUENCE \"ADMIN\".\"I1018_SEQ\" AS BIGINT START WITH 5 INCREMENT BY 3 MINVALUE 1 MAXVALUE 1000 CYCLE;",
  I1018_S = "CREATE SYNONYM \"ADMIN\".\"I1018_S\" FOR \"TESTDB\".\"ADMIN\".\"I1018_T\";")

# Queue the recorded answers of the calls i..j.
serve_rec <- function(f, idx) do.call(fake_serve, c(list(f), lapply(REC[idx], function(r) ans(r$key, r$rows))))

local({
  f <- fake_v(c(7L, 2L, 1L, 11L)); on.exit(fake_close(f))
  plan <- list(list("table", "I1018_PARENT", 1:7), list("table", "I1018_T", 8:14), list("table", "I1018_R", 15:21),
               list("view", "I1018_V", 22), list("procedure", "I1018_P", 23), list("sequence", "I1018_SEQ", 24),
               list("synonym", "I1018_S", 25))
  for (p in plan) {
    serve_rec(f, p[[3]])
    args <- list(f$con, p[[1]], p[[2]], schema = "ADMIN")
    if (p[[1]] == "procedure") args$arguments <- "(INTEGER, CHARACTER VARYING(20))"
    if (p[[1]] == "sequence") args$database <- "TESTDB"
    got <- do.call(sw_ddl_statements, args)
    sent <- sent_n(f, length(p[[3]]))
    if (!identical(got, EXPECTED[[p[[2]]]]))
      stop("DDL of ", p[[2]], " differs:\n", paste(got, collapse = "\n"), call. = FALSE)
    # One query for each source of the DDL rule, in the order of the file.
    stopifnot(length(sent) == length(p[[3]]))
  }
  # sw_ddl joins the statements with new lines.
  serve_rec(f, 22)
  stopifnot(identical(sw_ddl(f$con, "VIEW", "I1018_V", schema = "ADMIN"), paste(EXPECTED$I1018_V, collapse = "\n")))
  sent_n(f, 1)
  # The table rule asks the view of the given database.
  serve_rec(f, 15:21)
  sw_ddl(f$con, "table", "I1018_R", schema = "ADMIN", database = "TESTDB")
  stopifnot(all(grepl("FROM \"TESTDB\"..", sent_n(f, 7), fixed = TRUE)))
  cat("ok ddl_from_recorded_rows\n")
})

local({
  f <- fake_v(c(7L, 2L, 1L, 11L)); on.exit(fake_close(f))
  rec <- function(i, edit = identity) { r <- REC[[i]]; ans(r$key, lapply(r$rows, edit)) }
  # An external table: the guard of the file refuses it, no DDL.
  fake_serve(f, rec(15, function(v) { v[4] <- "EXTERNAL TABLE"; v }), rec(16), rec(17), rec(18), rec(19), rec(20), rec(21))
  must_fail(sw_ddl(f$con, "table", "I1018_R", schema = "ADMIN"), "objtype is 'EXTERNAL TABLE': only a permanent table")
  sent_n(f, 7)
  # Two object rows: no DDL of one of them.
  r <- REC[[15]]$rows[[1]]
  fake_serve(f, ans("table", list(r, r)), rec(16), rec(17), rec(18), rec(19), rec(20), rec(21))
  must_fail(sw_ddl(f$con, "table", "I1018_R", schema = "ADMIN"), "2 object rows, not 1")
  sent_n(f, 7)
  # A sequence of a type that the rule does not know (data_type NULL).
  fake_serve(f, rec(24, function(v) { v[2] <- NA; v }))
  must_fail(sw_ddl(f$con, "sequence", "I1018_SEQ", schema = "ADMIN", database = "TESTDB"),
            "data_type is 'NULL': the sequence has a DATATYPE OID")
  sent_n(f, 1)
  # No such table: not_found at the first source, no other query.
  fake_serve(f, ans("table"))
  must_fail(sw_ddl(f$con, "table", "I1018_NONE", schema = "ADMIN"), "no such object", "smartwire_not_found")
  stopifnot(length(sent_n(f, 1)) == 1L)
  # A NULL name in a row must not become "" or "NA" in the DDL.
  fake_serve(f, rec(15), rec(16, function(v) { v[6] <- NA; v }), rec(17), rec(18), rec(19), rec(20), rec(21))
  must_fail(sw_ddl(f$con, "table", "I1018_R", schema = "ADMIN"), "the DDL field 'attname' is NULL")
  sent_n(f, 7)
  # A NULL in a list of key columns too.
  fake_serve(f, rec(1), rec(2), rec(3, function(v) { v[6] <- NA; v }), rec(4), rec(5), rec(6), rec(7))
  must_fail(sw_ddl(f$con, "table", "I1018_PARENT", schema = "ADMIN"), "the DDL field 'attname'")
  sent_n(f, 7)
  # Bad arguments stop before any I/O.
  must_fail(sw_ddl(f$con, "procedure", "I1018_P", schema = "ADMIN"), "needs the parameter 'arguments'")
  must_fail(sw_ddl(f$con, "table", "T", schema = "ADMIN", arguments = "()"), "has no parameter arguments")
  must_fail(sw_ddl(f$con, "table", "T", "ADMIN", "DB", "x"), "each extra argument needs a name")
  must_fail(sw_ddl(f$con, "index", "T", schema = "ADMIN"), "no active row for the DDL object 'index'")
  must_fail(sw_ddl(f$con, c("table", "view"), "T", schema = "ADMIN"), "kind must be one text")
  nothing_sent(f)
  # The current schema and database are the defaults of a sequence.
  fake_serve(f, answer(c("database", "schema"), list(c("TESTDB", "ADMIN"))), rec(24))
  stopifnot(identical(sw_ddl(f$con, "sequence", "I1018_SEQ"), EXPECTED$I1018_SEQ))
  s <- sent_n(f, 2)
  stopifnot(length(s) == 2L, endsWith(s[2], "FROM \"TESTDB\".\"ADMIN\".\"I1018_SEQ\""))
  cat("ok ddl_guards\n")
})

local({
  # DDL helpers: 'if' is a BOOLEAN test, 'if_set' a presence test (DEFAULT 0
  # is set although 0 is false).
  stopifnot(.sw_cat_is_true("true"), .sw_cat_is_true("t"), .sw_cat_is_true(TRUE), .sw_cat_is_true(1),
            !.sw_cat_is_true("false"), !.sw_cat_is_true("f"), !.sw_cat_is_true("0"), !.sw_cat_is_true(" No "),
            !.sw_cat_is_true(""), !.sw_cat_is_true(NA), !.sw_cat_is_true(NULL),
            .sw_cat_is_set("0"), !.sw_cat_is_set(""), !.sw_cat_is_set(NA_character_), !.sw_cat_is_set(NULL))
  # A value with '\1', '$1' and a placeholder text goes into DDL as it is.
  get <- function(n) switch(n, a = "x\\1$1{b}", b = "B", q = 'he said "hi"', l = "it's")
  stopifnot(identical(.sw_cat_format("{a}|{b}|{q:ident}|{l:literal}", get),
                      "x\\1$1{b}|B|\"he said \"\"hi\"\"\"|'it''s'"))
  cat("ok ddl_format\n")
})

cat("all catalog_1018 offline checks passed\n")

# Offline tests of the DBI backend (#988) against the in-process fake
# appliance (helper-fake_nps.R). Answers are queued before each call.

# A row descriptor with given type OIDs.
fT_oids <- function(names, oids) {
  b <- .pack_i16(length(names))
  for (i in seq_along(names))
    b <- c(b, charToRaw(names[i]), as.raw(0), .pack_i32(oids[i]), .pack_i16(4L),
           .pack_i32(-1L), as.raw(0))
  fmsg("T", b)
}
# A data row with NULLs: NA in vals is a NULL column.
fD_na <- function(vals) {
  bits <- integer((length(vals) + 7L) %/% 8L)
  for (i in seq_along(vals)) if (!is.na(vals[i])) {
    k <- (i - 1L) %/% 8L + 1L
    bits[k] <- bitwOr(bits[k], bitwShiftL(1L, 7L - (i - 1L) %% 8L))
  }
  b <- as.raw(bits)
  for (v in vals[!is.na(vals)]) b <- c(b, .pack_i32(nchar(v, "bytes") + 4L), charToRaw(v))
  fmsg("D", b)
}
dbi_fake <- function(bigint = "integer64") {
  f <- fake_open()
  f$conn <- .sw_dbi_wrap(f$con, bigint)
  # (#1018) The catalog reader picks its rows for the server version. The
  # fake gives none, so the version of the connection is set here.
  f$con$nps_version <- c(11L, 2L, 1L, 10L)
  f
}
# (#1018) The catalog reader checks the columns against the file.
fT_tables <- function() fT_oids(c("DATABASE", "SCHEMA", "TABLENAME", "OBJTYPE", "OWNER", "DESCRIPTION", "OBJID"),
                                c(rep(1043L, 6L), 23L))
fT_views <- function() fT_oids(c("DATABASE", "SCHEMA", "VIEWNAME", "OWNER", "DESCRIPTION", "OBJID"),
                               c(rep(1043L, 5L), 23L))

test_that("typed columns follow the type OIDs", {
  f <- dbi_fake(); on.exit(fake_close(f))
  oids <- c(16L, 21L, 23L, 2500L, 20L, 701L, 1700L, 1082L, 1184L, 1083L, 2568L, 2530L, 1186L)
  nm <- c("B", "S", "I", "T", "G", "F", "N", "D", "TS", "TM", "VB", "NV", "IV")
  fake_serve(f, fP(), fT_oids(nm, oids),
             fD_na(c("true", "-5", "42", "7", "9007199254740993", "0.1", "12.50",
                     "2024-02-29", "2024-02-29 13:45:01.5", "23:59:59.999999", "X'00FF10'",
                     "café", "1 day")),
             fD_na(c("false", NA, NA, NA, NA, NA, NA, "0044-03-15 BC", NA, NA, "X''", NA, NA)),
             fC("SELECT 2"), fZ())
  df <- dbGetQuery(f$conn, "select * from t")
  expect_identical(df$B, c(TRUE, FALSE))
  expect_identical(df$S, c(-5L, NA)); expect_identical(df$I, c(42L, NA))
  expect_identical(df$T, c(7L, NA))
  expect_s3_class(df$G, "integer64")
  expect_identical(as.character(df$G[1]), "9007199254740993")
  expect_identical(df$F, c(0.1, NA)); expect_identical(df$N, c(12.5, NA))
  expect_s3_class(df$D, "Date")
  expect_identical(format(df$D[1]), "2024-02-29")
  # 44 BC is the astronomical year -43.
  expect_identical(as.numeric(df$D[2]), .date2j(-43, 3, 15) - .date2j(1970, 1, 1))
  expect_s3_class(df$TS, "POSIXct")
  expect_identical(attr(df$TS, "tzone"), "UTC")
  expect_equal(as.numeric(df$TS[1]),
               as.numeric(as.POSIXct("2024-02-29 13:45:01", tz = "UTC")) + 0.5)
  expect_s3_class(df$TM, "hms")
  expect_equal(as.numeric(df$TM[1]), 86399.999999)
  expect_s3_class(df$VB, "blob")
  expect_identical(df$VB[[1]], as.raw(c(0x00, 0xff, 0x10)))
  expect_identical(df$VB[[2]], raw(0))
  expect_identical(df$NV, c("café", NA))
  expect_identical(df$IV, c("1 day", NA))
})

test_that("bigint = numeric, character and integer", {
  for (b in c("numeric", "character", "integer")) {
    f <- dbi_fake(b)
    fake_serve(f, fP(), fT_oids("G", 20L), fD_na("3000000000"), fC("SELECT 1"), fZ())
    if (b == "integer") expect_warning(df <- dbGetQuery(f$conn, "select g"), "integer range")
    else df <- dbGetQuery(f$conn, "select g")
    expect_identical(df$G, switch(b, numeric = 3e9, character = "3000000000", integer = NA_integer_))
    fake_close(f)
  }
})

test_that("a value that does not convert is an error, never a silent NA", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fT_oids("D", 1082L), fD_na("not a date"), fC("SELECT 1"), fZ())
  expect_error(dbGetQuery(f$conn, "select d"), "does not convert")
  fake_serve(f, fP(), fT_oids("B", 16L), fD_na("maybe"), fC("SELECT 1"), fZ())
  expect_error(dbGetQuery(f$conn, "select b"), "does not convert")
})

test_that("dbFetch(n) streams in chunks and keeps the count", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fT_oids("ID", 23L), rows_of(1, 25), fC("SELECT 25"), fZ())
  res <- dbSendQuery(f$conn, "select id from t")
  expect_identical(dbColumnInfo(res)$type, "integer")
  got <- integer(0)
  while (!dbHasCompleted(res)) {
    df <- dbFetch(res, 10)
    expect_lte(nrow(df), 10L)
    got <- c(got, df$ID)
  }
  expect_identical(got, 1:25)
  expect_identical(dbGetRowCount(res), 25)
  expect_identical(nrow(dbFetch(res, 0)), 0L)
  expect_true(dbClearResult(res))
  expect_false(dbIsValid(res))
  expect_error(dbFetch(res), "cleared")
})

test_that("bad n values are refused", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fT_oids("ID", 23L), rows_of(1, 3), fC("SELECT 3"), fZ())
  res <- dbSendQuery(f$conn, "select id from t")
  for (n in list(-2, 1.5, NA_real_, "1", c(1, 2))) expect_error(dbFetch(res, n), "n must be")
  expect_identical(dbFetch(res, Inf)$ID, 1:3)
  dbClearResult(res)
})

test_that("an early dbClearResult() drains with no cancel; the connection stays usable", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fT_oids("ID", 23L), rows_of(1, 50), fC("SELECT 50"), fZ())
  res <- dbSendQuery(f$conn, "select id from t")
  expect_identical(dbFetch(res, 2)$ID, 1:2)
  dbClearResult(res)
  expect_false(isTRUE(f$con$busy))
  fake_serve(f, fP(), fT_oids("ONE", 23L), fD("1"), fC("SELECT 1"), fZ())
  expect_identical(dbGetQuery(f$conn, "select 1")$ONE, 1L)
})

test_that("a second dbSendQuery() closes the open result with a warning", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fT_oids("ID", 23L), rows_of(1, 5), fC("SELECT 5"), fZ())
  res1 <- dbSendQuery(f$conn, "select id from t")
  fake_serve(f, fP(), fT_oids("ONE", 23L), fD("1"), fC("SELECT 1"), fZ())
  expect_warning(res2 <- dbSendQuery(f$conn, "select 1"), "closed the open result")
  expect_false(dbIsValid(res1))
  expect_identical(dbFetch(res2)$ONE, 1L)
  dbClearResult(res2)
})

test_that("dbExecute gives the count from the server tags", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fC("INSERT 0 3"), fZ())
  expect_identical(dbExecute(f$conn, "insert into t select * from u"), 3)
  fake_serve(f, fP(), fC("CREATE TABLE"), fZ())
  expect_identical(dbExecute(f$conn, "create table t (a int)"), 0)
})

test_that("SQL literals quote values; no value is read as a pattern", {
  q <- .sw_dbi_literals(c("O'Brien", "a''b", "$1 \\1 \\\\", NA, "€"))
  expect_identical(q[1], "'O''Brien'")
  expect_identical(q[2], "'a''''b'")
  expect_identical(q[3], "'$1 \\1 \\\\'")
  expect_identical(q[4], "NULL")
  expect_identical(q[5], "'€'")
  expect_identical(.sw_dbi_literals(c(TRUE, NA, FALSE)), c("true", "NULL", "false"))
  expect_identical(.sw_dbi_literals(c(1L, NA)), c(" 1", "NULL"))
  expect_identical(.sw_dbi_literals(0.1 + 0.2), " CAST('0.30000000000000004' AS DOUBLE PRECISION)")
  expect_identical(.sw_dbi_literals(5), " 5")
  expect_error(.sw_dbi_literals(Inf), "no SQL literal")
  expect_error(.sw_dbi_literals(NaN), "no SQL literal")
  expect_identical(.sw_dbi_literals(as.Date("2024-02-29")), "'2024-02-29'::DATE")
  expect_identical(.sw_dbi_literals(as.Date(.date2j(-43, 3, 15) - .date2j(1970, 1, 1),
                                            origin = "1970-01-01")), "'0044-03-15 BC'::DATE")
  expect_identical(.sw_dbi_literals(as.POSIXct("2024-02-29 13:45:01.25", tz = "UTC")),
                   "'2024-02-29 13:45:01.25'::TIMESTAMP")
  expect_identical(.sw_dbi_literals(hms::hms(3661.5)), "'01:01:01.5'::TIME")
  expect_identical(.sw_dbi_literals(blob::blob(as.raw(c(0, 255)), NULL)),
                   c("x'00ff'::VARBINARY(2)", "NULL"))
  expect_identical(.sw_dbi_literals(bit64::as.integer64("9007199254740993")),
                   " 9007199254740993")
  expect_identical(.sw_dbi_literals(factor("x'y")), "'x''y'")
})

test_that("dbQuoteString and dbQuoteIdentifier double the quotes", {
  f <- dbi_fake(); on.exit(fake_close(f))
  expect_identical(as.character(dbQuoteString(f$conn, c("it's", NA))), c("'it''s'", "NULL"))
  expect_identical(as.character(dbQuoteIdentifier(f$conn, 'a"b')), '"a""b"')
})

test_that("dbBind runs one text per row; a '?' in a literal is no placeholder", {
  f <- dbi_fake(); on.exit(fake_close(f))
  res <- dbSendStatement(f$conn, "insert into t values (?, '?', ?)")
  expect_false(dbHasCompleted(res))
  expect_error(dbFetch(res), "dbBind")
  expect_identical(fake_sent(f), character(0))      # nothing sent before the bind
  fake_serve(f, fP(), fC("INSERT 0 1"), fC("INSERT 0 1"), fC("INSERT 0 1"), fZ())
  dbBind(res, list(1:3, c("a'b", NA, "$1")))
  expect_identical(dbGetRowsAffected(res), 3)
  sent <- fake_sent(f)
  expect_identical(sent, paste("insert into t values ( 1, '?', 'a''b');",
                               "insert into t values ( 2, '?', NULL);",
                               "insert into t values ( 3, '?', '$1')", sep = "\n"))
  expect_error(dbBind(res, list(1)), "2 placeholder")
  expect_error(dbBind(res, list(a = 1, b = 2)), "without names")
  expect_error(dbBind(res, list(1:2, 1:3)), "same length")
  dbClearResult(res)
})

test_that("dbGetQuery with params binds and streams one query", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fT_oids("X", 23L), fD("7"), fC("SELECT 1"), fZ())
  df <- dbGetQuery(f$conn, "select ? as x", params = list(7L))
  expect_identical(df$X, 7L)
  expect_identical(fake_sent(f), "select  7 as x")
})

test_that("transactions: begin, commit, rollback and their errors", {
  f <- dbi_fake(); on.exit(fake_close(f))
  expect_error(dbCommit(f$conn), "no transaction")
  expect_error(dbRollback(f$conn), "no transaction")
  fake_serve(f, fP(), fC("BEGIN"), fZ())
  dbBegin(f$conn)
  expect_error(dbBegin(f$conn), "open already")
  fake_serve(f, fP(), fC("COMMIT"), fZ())
  dbCommit(f$conn)
  expect_identical(sw_transaction_status(f$con), "idle")
  expect_identical(fake_sent(f), c("BEGIN", "COMMIT"))
})

test_that("dbCommit of a failed transaction rolls back and raises 40000", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fC("BEGIN"), fZ())
  dbBegin(f$conn)
  fake_serve(f, fP(), fE("divide by 0"), fZ())
  expect_error(dbExecute(f$conn, "insert into t select 1/0"), "divide")
  expect_identical(sw_transaction_status(f$con), "failed")
  fake_serve(f, fP(), fC("ROLLBACK"), fZ())
  e <- tryCatch(dbCommit(f$conn), error = function(e) e)
  expect_identical(e$sqlstate, "40000")
  expect_identical(fake_sent(f), c("BEGIN", "insert into t select 1/0", "ROLLBACK"))
  expect_identical(sw_transaction_status(f$con), "idle")
})

test_that("dbWithTransaction rolls back when the code fails", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fC("BEGIN"), fZ(), fP(), fC("INSERT 0 1"), fZ(), fP(), fC("ROLLBACK"), fZ())
  expect_error(dbWithTransaction(f$conn, {
    dbExecute(f$conn, "insert into t values (1)")
    stop("boom")
  }), "boom")
  expect_identical(fake_sent(f), c("BEGIN", "insert into t values (1)", "ROLLBACK"))
  expect_identical(sw_transaction_status(f$con), "idle")
})

test_that("dbDataType maps R types to NPS types", {
  d <- Smartwire()
  expect_identical(dbDataType(d, TRUE), "BOOLEAN")
  expect_identical(dbDataType(d, 1L), "INTEGER")
  expect_identical(dbDataType(d, 1.5), "DOUBLE PRECISION")
  expect_identical(dbDataType(d, "a"), "NVARCHAR(255)")
  expect_identical(dbDataType(d, strrep("x", 300)), "NVARCHAR(300)")
  expect_identical(dbDataType(d, strrep("x", 20000)), "NVARCHAR(16000)")
  expect_identical(dbDataType(d, Sys.Date()), "DATE")
  expect_identical(dbDataType(d, Sys.time()), "TIMESTAMP")
  expect_identical(dbDataType(d, hms::hms(1)), "TIME")
  expect_identical(dbDataType(d, blob::blob(raw(3))), "VARBINARY(255)")
  expect_identical(dbDataType(d, bit64::as.integer64(1)), "BIGINT")
  expect_identical(dbDataType(d, factor("a")), "NVARCHAR(255)")
  expect_error(dbDataType(d, list(1)), "no NPS type")
})

test_that("catalog SQL takes values as literals and keeps the master text", {
  sql <- .sw_catalog_sql("tables", list(schema_pattern = "AD'MIN", table_pattern = "T\\_1"))
  expect_match(sql, "FROM _v_table WHERE schema LIKE 'AD''MIN' AND tablename LIKE 'T\\_1'",
               fixed = TRUE)
  expect_match(sql, "objid > 200000", fixed = TRUE)
  expect_identical(.sw_like_exact("A_B%C"), "A\\_B\\%C")
})

test_that("dbWriteTable creates and fills the table in one transaction", {
  f <- dbi_fake(); on.exit(fake_close(f))
  # dbExistsTable: CURRENT_SCHEMA, then the tables and views queries (empty).
  fake_serve(f, fP(), fT_oids("S", 1043L), fD("ADMIN"), fC("SELECT 1"), fZ(),
             fP(), fT_tables(), fC("SELECT 0"), fZ(),
             fP(), fT_views(), fC("SELECT 0"), fZ(),
             fP(), fC("BEGIN"), fZ(),
             fP(), fC("CREATE TABLE"), fZ(),
             fP(), fC("INSERT 0 1"), fC("INSERT 0 1"), fZ(),
             fP(), fC("COMMIT"), fZ())
  dbWriteTable(f$conn, "I988_W", data.frame(a = 1:2, b = c("x", "y'z")))
  sent <- fake_sent(f)
  expect_identical(sent[4], "BEGIN")
  expect_identical(sent[5], 'CREATE TABLE "I988_W" (\n  "a" INTEGER,\n  "b" NVARCHAR(255)\n)')
  expect_identical(sent[6], paste0('INSERT INTO "I988_W" ("a", "b") VALUES ( 1, \'x\');\n',
                                   'INSERT INTO "I988_W" ("a", "b") VALUES ( 2, \'y\'\'z\')'))
  expect_identical(sent[7], "COMMIT")
  expect_identical(sw_transaction_status(f$con), "idle")
})

test_that("a failed dbWriteTable rolls its transaction back", {
  f <- dbi_fake(); on.exit(fake_close(f))
  f$con$current_schema <- "ADMIN"
  fake_serve(f, fP(), fT_tables(), fC("SELECT 0"), fZ(),
             fP(), fT_views(), fC("SELECT 0"), fZ(),
             fP(), fC("BEGIN"), fZ(),
             fP(), fC("CREATE TABLE"), fZ(),
             fP(), fE("value too large for column"), fZ(),
             fP(), fC("ROLLBACK"), fZ())
  expect_error(dbWriteTable(f$conn, "I988_W", data.frame(a = "x")), "too large")
  sent <- fake_sent(f)
  expect_identical(sent[length(sent)], "ROLLBACK")
  expect_identical(sw_transaction_status(f$con), "idle")
})

test_that("dbWriteTable refuses an existing table without overwrite or append", {
  f <- dbi_fake(); on.exit(fake_close(f))
  f$con$current_schema <- "ADMIN"
  fake_serve(f, fP(), fT_tables(),
             fD_na(c("TESTDB", "ADMIN", "I988_W", "TABLE", "ADMIN", NA, "200500")), fC("SELECT 1"), fZ(),
             fP(), fT_views(), fC("SELECT 0"), fZ())
  expect_error(dbWriteTable(f$conn, "I988_W", data.frame(a = 1)), "exists already")
  expect_error(dbWriteTable(f$conn, "I988_W", data.frame(a = 1), overwrite = TRUE, append = TRUE),
               "cannot both")
})

test_that("dbDisconnect closes; a second call warns", {
  f <- dbi_fake(); on.exit(fake_close(f))
  expect_true(dbIsValid(f$conn))
  dbDisconnect(f$conn)
  expect_false(dbIsValid(f$conn))
  expect_warning(dbDisconnect(f$conn), "closed already")
  expect_error(dbGetQuery(f$conn, "select 1"), "closed")
})

test_that("fold_names: lower-case names in R, upper case on the server", {
  f <- dbi_fake(); on.exit(fake_close(f))
  f$con$fold_names <- TRUE
  expect_identical(as.character(dbQuoteIdentifier(f$conn, c("sales", "Mixed", "a b", "x1"))),
                   c('"SALES"', '"Mixed"', '"a b"', '"X1"'))
  id <- dbUnquoteIdentifier(f$conn, SQL('"SALES"'))[[1]]
  expect_identical(unname(id@name), "sales")
  fake_serve(f, fP(), fT_oids(c("A", "Mixed"), c(23L, 23L)), fD(c("1", "2")), fC("SELECT 1"), fZ())
  expect_identical(names(dbGetQuery(f$conn, "select 1 as a, 2 as \"Mixed\"")), c("a", "Mixed"))
  f$con$fold_names <- FALSE
  expect_identical(as.character(dbQuoteIdentifier(f$conn, "sales")), '"sales"')
  fake_serve(f, fP(), fT_oids("A", 23L), fD("1"), fC("SELECT 1"), fZ())
  expect_identical(names(dbGetQuery(f$conn, "select 1 as a")), "A")
})

test_that("dbBind takes a vector, refuses a statement with no placeholder", {
  f <- dbi_fake(); on.exit(fake_close(f))
  res <- dbSendQuery(f$conn, "select ? as a, ? as b")
  fake_serve(f, fP(), fT_oids(c("A", "B"), c(23L, 23L)), fD(c("1", "2")), fC("SELECT 1"), fZ())
  dbBind(res, c(1L, 2L))
  expect_identical(fake_sent(f), "select  1 as a,  2 as b")
  expect_identical(dbFetch(res)$B, 2L)
  expect_identical(dbGetRowsAffected(res), 0)
  dbClearResult(res)
  fake_serve(f, fP(), fT_oids("A", 23L), fD("1"), fC("SELECT 1"), fZ())
  res <- dbSendQuery(f$conn, "select 1 as a")
  expect_error(dbBind(res, list()), "no placeholders")
  dbClearResult(res)
  res <- dbSendStatement(f$conn, "insert into t values (?)")
  expect_identical(dbGetRowsAffected(res), NA_integer_)
  dbClearResult(res)
})

test_that("a factor parameter warns; a zero-length bind runs nothing and warns not", {
  f <- dbi_fake(); on.exit(fake_close(f))
  res <- dbSendStatement(f$conn, "insert into t values (?)")
  fake_serve(f, fP(), fC("INSERT 0 1"), fZ())
  expect_warning(dbBind(res, list(factor("x"))), "factor")
  expect_identical(fake_sent(f), "insert into t values ('x')")
  dbClearResult(res)
  res <- dbSendQuery(f$conn, "select ? as a")
  expect_silent(dbBind(res, list(integer(0))))
  expect_silent(df <- dbFetch(res))
  expect_identical(nrow(df), 0L)
  expect_identical(fake_sent(f), character(0))
  dbClearResult(res)
})

test_that("dbFetch(n = NA) gives some rows; a statement result warns on fetch", {
  f <- dbi_fake(); on.exit(fake_close(f))
  fake_serve(f, fP(), fT_oids("ID", 23L), rows_of(1, 3), fC("SELECT 3"), fZ())
  res <- dbSendQuery(f$conn, "select id from t")
  expect_identical(dbFetch(res, n = NA)$ID, 1:3)
  dbClearResult(res)
  fake_serve(f, fP(), fC("INSERT 0 2"), fZ())
  res <- dbSendStatement(f$conn, "insert into t select * from u")
  expect_warning(df <- dbFetch(res), "no rows")
  expect_identical(dbGetRowsAffected(res), 2)
  dbClearResult(res)
})

test_that("dbWriteTable checks row.names; an Id with unnamed parts works", {
  f <- dbi_fake(); on.exit(fake_close(f))
  expect_error(dbWriteTable(f$conn, "T", data.frame(a = 1), row.names = letters), "row.names")
  expect_error(dbWriteTable(f$conn, "T", data.frame(a = 1), row.names = list(1L)), "row.names")
  expect_identical(.sw_table_parts(f$conn, Id("S", "T")), list(schema = "S", table = "T"))
  expect_identical(.sw_table_parts(f$conn, Id(schema = "S", table = "T")), list(schema = "S", table = "T"))
  expect_identical(.sw_table_parts(f$conn, Id("T")), list(schema = NULL, table = "T"))
})

test_that("POSIXlt and raw values get typed literals", {
  expect_identical(.sw_dbi_literals(as.POSIXlt("2024-02-29 13:45:01", tz = "UTC")),
                   "'2024-02-29 13:45:01'::TIMESTAMP")
  expect_identical(.sw_dbi_literals(list(as.raw(c(1, 2)))), "x'0102'::VARBINARY(2)")
  expect_identical(.sw_dbi_literals(blob::blob(raw(0))), "x''::VARBINARY(1)")
})

test_that("an empty identifier vector quotes and unquotes to length 0", {
  f <- dbi_fake(); on.exit(fake_close(f))
  for (fold in c(FALSE, TRUE)) {
    f$con$fold_names <- fold
    expect_identical(dbQuoteIdentifier(f$conn, character()), SQL(character()))
    expect_length(dbUnquoteIdentifier(f$conn, dbQuoteIdentifier(f$conn, character())), 0L)
  }
})

test_that("dbWriteTable refuses a bad name and duplicate field.types before it sends SQL", {
  f <- dbi_fake(); on.exit(fake_close(f))
  expect_error(dbWriteTable(f$conn, c("T", "T"), data.frame(a = 1L)), "one table name")
  expect_error(dbWriteTable(f$conn, NA_character_, data.frame(a = 1L)), "one table name")
  expect_error(dbWriteTable(f$conn, "T", data.frame(a = 1L),
                            field.types = c(a = "INTEGER", a = "INTEGER")), "more than once")
  expect_identical(fake_sent(f), character(0))
})

test_that("named values for '?' placeholders are refused", {
  f <- dbi_fake(); on.exit(fake_close(f))
  res <- dbSendQuery(f$conn, "select ? as a")
  expect_error(dbBind(res, c(a = 1L)), "without names")
  expect_identical(fake_sent(f), character(0))
  dbClearResult(res)
})

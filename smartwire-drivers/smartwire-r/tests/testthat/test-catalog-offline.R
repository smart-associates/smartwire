# Offline tests (#1018) of the catalog reader behind the DBI methods, against
# the in-process fake appliance (helper-fake_nps.R). The full offline test of
# the catalog API is test/catalog_1018_test.R.

cat_fake <- function() {
  f <- fake_open()
  # A removed guard can send a statement that has no queued answer.
  # The timeout makes that test fail in seconds, not hang (#1018).
  f$con$query_timeout <- 5
  f$conn <- .sw_dbi_wrap(f$con, "integer64")
  f
}
cat_answer <- function(cols, rows = list()) {
  d <- lapply(rows, function(v) {
    bits <- integer((length(v) + 7L) %/% 8L)
    for (i in seq_along(v)) if (!is.na(v[i])) {
      k <- (i - 1L) %/% 8L + 1L
      bits[k] <- bitwOr(bits[k], bitwShiftL(1L, 7L - (i - 1L) %% 8L))
    }
    b <- as.raw(bits)
    for (x in v[!is.na(v)]) b <- c(b, .pack_i32(nchar(x, "bytes") + 4L), charToRaw(x))
    fmsg("D", b)
  })
  c(fP(), fT(toupper(cols)), if (length(d)) do.call(c, d), fC(paste("SELECT", length(rows))), fZ())
}
# (#1018) The answers are queued before the call, so the last small write of
# the driver can reach the fake after the driver read its answer (Nagle).
# Wait for the expected statements, at most 10 s, then 0.2 s more.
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
TABLE_COLS <- c("database", "schema", "tablename", "objtype", "owner", "description", "objid")
VIEW_COLS <- c("database", "schema", "viewname", "owner", "description", "objid")

test_that("dbListTables reads the server version once and uses the rows of the file", {
  f <- cat_fake(); on.exit(fake_close(f))
  fake_serve(f, cat_answer("s", list("ADMIN")),
             cat_answer("version", list("Release 7.2.1.11-P2 [Build 7]")),
             cat_answer(TABLE_COLS, list(c("TESTDB", "ADMIN", "T1", "TABLE", "OWNER", NA, "200101"))),
             cat_answer(VIEW_COLS, list(c("TESTDB", "ADMIN", "V1", "OWNER", NA, "200102"))))
  expect_identical(dbListTables(f$conn), c("T1", "V1"))
  sent <- sent_n(f, 4)
  expect_identical(sent[2], "SELECT version() AS version")
  expect_match(sent[3], "FROM _v_table WHERE schema LIKE 'ADMIN' AND tablename LIKE '%'", fixed = TRUE)
  expect_identical(f$con$nps_version, c(7L, 2L, 1L, 11L))
  # The second call sends no version query and no CURRENT_SCHEMA query.
  fake_serve(f, cat_answer(TABLE_COLS), cat_answer(VIEW_COLS))
  expect_identical(dbListTables(f$conn), character(0))
  sent <- sent_n(f, 2)
  expect_length(sent, 2L)
})

test_that("dbExistsTable matches the exact name: '_' is escaped", {
  f <- cat_fake(); on.exit(fake_close(f))
  f$con$current_schema <- "ADMIN"
  f$con$nps_version <- c(11L, 2L, 1L, 10L)
  fake_serve(f, cat_answer(TABLE_COLS), cat_answer(VIEW_COLS))
  expect_false(dbExistsTable(f$conn, "I1018_T"))
  sent <- sent_n(f, 2)
  expect_match(sent[1], "tablename LIKE 'I1018\\_T'", fixed = TRUE)
  expect_match(sent[2], "viewname LIKE 'I1018\\_T'", fixed = TRUE)
  fake_serve(f, cat_answer(TABLE_COLS), cat_answer(VIEW_COLS, list(c("TESTDB", "S2", "I1018_V", "OWNER", NA, "1"))))
  expect_true(dbExistsTable(f$conn, Id(schema = "S2", table = "I1018_V")))
  # A read of the socket goes to a variable first: an expectation can
  # evaluate its argument twice, and a second read finds nothing.
  sent <- sent_n(f, 2)
  expect_match(sent[1], "schema LIKE 'S2'", fixed = TRUE)
})

test_that("a failed catalog read is an error, never 'no tables'", {
  f <- cat_fake(); on.exit(fake_close(f))
  f$con$current_schema <- "ADMIN"
  f$con$nps_version <- c(11L, 2L, 1L, 10L)
  fake_serve(f, fP(), fE("Permission denied on \"_V_TABLE\"."), fZ())
  expect_error(dbListTables(f$conn), "Permission denied", class = "smartwire_error")
  sent_n(f, 1)
  # Other columns than the file names: an error.
  fake_serve(f, cat_answer(c("database", "schema", "tablename")))
  expect_error(dbExistsTable(f$conn, "T"), "the server gave the columns", class = "smartwire_error")
  sent_n(f, 1)
  # No current schema: an error, never the schema NA.
  g <- cat_fake(); on.exit(fake_close(g), add = TRUE)
  fake_serve(g, cat_answer("s"))
  expect_error(dbListTables(g$conn), "did not give the current schema", class = "smartwire_error")
  sent <- sent_n(g, 1)
  expect_length(sent, 1L)
})

test_that("the sw_* catalog functions take a DBI connection", {
  f <- cat_fake(); on.exit(fake_close(f))
  f$con$nps_version <- c(11L, 2L, 1L, 10L)
  # (section 5.1) A plain pattern folds with the identifier_case of the
  # server: the connection has read it, so no extra query is sent.
  f$con$identifier_case <- "UPPERCASE"
  fake_serve(f, cat_answer(TABLE_COLS, list(c("TESTDB", "ADMIN", "T1", "TABLE", "OWNER", NA, "200101"))))
  expect_identical(sw_tables(f$conn, "t%")$tablename, "T1")
  sent <- sent_n(f, 1)
  expect_match(sent, "tablename LIKE 'T%'", fixed = TRUE)
  expect_identical(.sw_catalog_sql("tables", list(), version = c(11L, 2L)), .sw_catalog_sql("tables"))
})

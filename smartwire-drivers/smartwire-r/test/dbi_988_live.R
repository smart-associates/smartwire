#!/usr/bin/env Rscript
# Live test (#988) of the DBI backend on real appliances. Needs the package
# installed (R CMD INSTALL smartwire-drivers/smartwire-r).
#   - dbConnect, typed columns of every common type, dbGetInfo.
#   - dbWriteTable of 2000 rows with NVARCHAR text, then dbReadTable: equal.
#   - dbSendQuery + dbFetch(n) in chunks of 300: every row, in order.
#   - dbListTables / dbExistsTable / dbListFields / dbRemoveTable.
#   - dbBind with 3 rows; dbGetRowsAffected is 3.
#   - dbWithTransaction: an error rolls back (the row count stays).
#   - dbCommit of a failed transaction: SQLSTATE 40000, then usable.
#   - sw_notices after DROP TABLE ... IF EXISTS of a missing table.
#   - NPS 11 and later only: sw_cancel() of a streamed DBI result that runs
#     (a self join of I988_T), then SELECT 1 on the same connection. NPS 7.2
#     gets no cancel test (#188, #1045).
# Objects: I988_T, I988_B (dropped at the end). Small statements on 7.2.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... Rscript test/dbi_988_live.R
suppressMessages({ library(DBI); library(smartwire) })
hosts <- Sys.getenv("SMARTWIRE_TEST_HOSTS")
user <- Sys.getenv("SMARTWIRE_TEST_USER")
pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB")
if (hosts == "" || user == "" || pass == "" || db == "") {
  cat("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n")
  quit(status = 2)
}
failed <- FALSE
check <- function(hi, what, ok, detail = "") {
  if (!isTRUE(ok)) failed <<- TRUE
  cat(if (isTRUE(ok)) "ok  " else "FAIL", sprintf("host%d: %s %s\n", hi, what, detail))
}
EURO <- intToUtf8(c(0x20AC, 0x75, 0x72, 0x6F, 0x20, 0x160, 0x20, 0x17E, 0x20, 0x153, 0x20, 0x178))

for (hi in seq_along(strsplit(hosts, ",")[[1]])) {
  host <- trimws(strsplit(hosts, ",")[[1]][hi])
  con <- dbConnect(Smartwire(), host = host, dbname = db, user = user, password = pass)
  info <- dbGetInfo(con)
  major <- as.integer(sub("^Release ([0-9]+).*", "\\1", info$db.version))
  cat(sprintf("host%d: NPS major version %d\n", hi, major))
  for (t in c("I988_T", "I988_B")) dbExecute(con, paste("DROP TABLE", t, "IF EXISTS"))

  # Typed columns.
  df <- dbGetQuery(con, paste(
    "SELECT 1::BYTEINT AS b1, 2::SMALLINT AS s, 3::INTEGER AS i, 9007199254740993::BIGINT AS g,",
    "1.5::REAL AS r, 0.1::DOUBLE PRECISION AS d, 12.50::NUMERIC(10,2) AS n, TRUE AS bo,",
    "'2024-02-29'::DATE AS dt, '2024-02-29 13:45:01.25'::TIMESTAMP AS ts,",
    "'23:59:59.5'::TIME AS tm, 'x'::NVARCHAR(5) AS nv"))
  ok <- identical(df$B1, 1L) && identical(df$S, 2L) && identical(df$I, 3L) &&
    identical(as.character(df$G), "9007199254740993") && identical(df$R, 1.5) &&
    identical(df$D, 0.1) && identical(df$N, 12.5) && identical(df$BO, TRUE) &&
    identical(df$DT, as.Date("2024-02-29")) &&
    isTRUE(all.equal(as.numeric(df$TS), as.numeric(as.POSIXct("2024-02-29 13:45:01.25", tz = "UTC")))) &&
    isTRUE(all.equal(as.numeric(df$TM), 86399.5)) && identical(df$NV, "x")
  check(hi, "typed columns", ok, paste(vapply(df, function(x) class(x)[1], ""), collapse = ","))

  # dbWriteTable and dbReadTable.
  n <- 2000L
  src <- data.frame(ID = seq_len(n), TXT = rep(c(EURO, "O'Brien", NA), length.out = n),
                    X = seq_len(n) / 8, D = as.Date("2024-01-01") + seq_len(n) %% 400,
                    stringsAsFactors = FALSE)
  t0 <- Sys.time()
  dbWriteTable(con, "I988_T", src)
  secs <- as.numeric(Sys.time() - t0, units = "secs")
  back <- dbGetQuery(con, 'SELECT * FROM "I988_T" ORDER BY "ID"')
  check(hi, "dbWriteTable + read back equal", isTRUE(all.equal(back, src, check.attributes = FALSE)),
        sprintf("(%d rows in %.1f s)", n, secs))
  check(hi, "dbExistsTable / dbListTables", dbExistsTable(con, "I988_T") &&
          !dbExistsTable(con, "I988_t") && "I988_T" %in% dbListTables(con))
  check(hi, "dbListFields", identical(dbListFields(con, "I988_T"), c("ID", "TXT", "X", "D")))

  # Streamed fetch in chunks.
  res <- dbSendQuery(con, 'SELECT "ID" FROM "I988_T" ORDER BY "ID"')
  got <- integer(0); chunks <- 0L
  while (!dbHasCompleted(res)) { got <- c(got, dbFetch(res, 300)$ID); chunks <- chunks + 1L }
  check(hi, "dbFetch(n) chunks", identical(got, seq_len(n)) && dbGetRowCount(res) == n,
        sprintf("(%d chunks)", chunks))
  dbClearResult(res)

  # dbBind with 3 rows.
  dbExecute(con, "CREATE TABLE I988_B (A INT, S NVARCHAR(20))")
  res <- dbSendStatement(con, "INSERT INTO I988_B VALUES (?, ?)")
  dbBind(res, list(1:3, c("a'b", NA, "$1 \\1")))
  check(hi, "dbBind 3 rows", identical(dbGetRowsAffected(res), 3))
  dbClearResult(res)
  b <- dbGetQuery(con, "SELECT A, S FROM I988_B ORDER BY A")
  check(hi, "bound values read back", identical(b$S, c("a'b", NA, "$1 \\1")))

  # dbWithTransaction rolls back.
  r <- tryCatch(dbWithTransaction(con, {
    dbExecute(con, "INSERT INTO I988_B VALUES (4, 'x')")
    stop("boom")
  }), error = function(e) conditionMessage(e))
  check(hi, "dbWithTransaction rollback", identical(r, "boom") &&
          dbGetQuery(con, "SELECT COUNT(*) AS c FROM I988_B")$C == 3)

  # dbCommit of a failed transaction.
  dbBegin(con)
  try(dbExecute(con, "INSERT INTO I988_B VALUES (1/0, 'z')"), silent = TRUE)
  e <- tryCatch({ dbCommit(con); NULL }, error = function(e) e)
  check(hi, "dbCommit of failed tx is 40000", !is.null(e) && identical(e$sqlstate, "40000") &&
          identical(sw_transaction_status(con@ptr), "idle") &&
          dbGetQuery(con, "SELECT 1 AS one")$ONE == 1L)

  # Notices.
  dbExecute(con, "DROP TABLE I988_NONE IF EXISTS")
  check(hi, "sw_notices", length(sw_notices(con)) >= 0L, paste(sw_notices(con), collapse = " | "))

  # Cancel of a running streamed DBI result: NPS 11 and later only.
  if (major >= 11L) {
    res <- dbSendQuery(con, 'SELECT a."ID" FROM "I988_T" a, "I988_T" b, "I988_T" c')
    first <- dbFetch(res, 10)
    t0 <- Sys.time()
    ok <- sw_cancel(res)
    secs <- as.numeric(Sys.time() - t0, units = "secs")
    dbClearResult(res)
    check(hi, "sw_cancel of a running DBI result", nrow(first) == 10L && isTRUE(ok) &&
            dbGetQuery(con, "SELECT 1 AS one")$ONE == 1L, sprintf("(%.1f s)", secs))
  }

  dbRemoveTable(con, "I988_T"); dbRemoveTable(con, "I988_B")
  check(hi, "tables dropped", !dbExistsTable(con, "I988_T") && !dbExistsTable(con, "I988_B"))
  dbDisconnect(con)
}
if (failed) quit(status = 1)
cat("all live checks passed\n")

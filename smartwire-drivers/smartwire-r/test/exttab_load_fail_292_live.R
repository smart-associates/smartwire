#!/usr/bin/env Rscript
# Live test (#292): a failed local-file load on a real appliance. The driver
# sends the 12-byte EXTAB_ERROR frame, reads 'x', 'e', 'E' and 'Z', and keeps
# the session. The error holds the local reason and the server text. Short
# statements only; the driver closes no socket here. The test creates the
# table SW292_R_T in the test database and drops it at the end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST] \
#     Rscript test/exttab_load_fail_292_live.R
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
hosts <- strsplit(Sys.getenv("SMARTWIRE_TEST_HOSTS"), ",")[[1]]
user <- Sys.getenv("SMARTWIRE_TEST_USER"); pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB", "SWTEST")
if (!length(hosts) || user == "" || pass == "") {
  cat("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n"); quit(status = 2)
}
failed <- FALSE
check <- function(ok, what) {
  cat(if (isTRUE(ok)) "  ok  " else "  FAIL", what, "\n"); if (!isTRUE(ok)) failed <<- TRUE
}
err_of <- function(expr) tryCatch({ expr; NULL }, error = function(e) e)
count_rows <- function(c) sw_query(c, "SELECT COUNT(*) AS n FROM SW292_R_T")$N
missing_file <- file.path(tempfile("sw292"), "missing.dat")
load_sql <- function(f) sprintf(paste0("INSERT INTO SW292_R_T SELECT * FROM EXTERNAL '%s' (a INT) ",
                                       "USING (REMOTESOURCE 'odbc' DELIMITER '|')"), f)
for (h in hosts) {
  cat("== host", match(h, hosts), "\n")
  con <- sw_connect(h, db, user, pass)
  on.exit(try(sw_close(con), silent = TRUE), add = TRUE)
  tryCatch({
    sw_query(con, "DROP TABLE SW292_R_T IF EXISTS")
    sw_query(con, "CREATE TABLE SW292_R_T (a INT)")
    t0 <- Sys.time()
    e <- err_of(sw_query(con, load_sql(missing_file)))
    m <- if (is.null(e)) "no error" else conditionMessage(e)
    check(!is.null(e) && grepl("No such file or directory", m, fixed = TRUE) &&
            grepl("Transaction rolled back by client", m, fixed = TRUE),
          paste("1 the error has the local reason and the server text:", gsub(missing_file, "<file>", m, fixed = TRUE)))
    check(!isTRUE(con$closed), "1 the connection stays open")
    check(identical(sw_query(con, "SELECT 7 AS a")$A, "7"), "1 the same session runs the next query")
    check(count_rows(con) == "0", "1 no row stored")
    check(as.numeric(Sys.time() - t0, units = "secs") < 5, "1 no wait for a deadline")
    e2 <- err_of(sw_query(con, "SELECT 1/0"))
    check(!is.null(e2) && !grepl("No such file", conditionMessage(e2), fixed = TRUE),
          "1 the next error carries no old reason")
    # 2. Inside a transaction: the transaction is failed; ROLLBACK ends it.
    sw_query(con, "BEGIN")
    sw_execute(con, "INSERT INTO SW292_R_T VALUES (1)")
    e <- err_of(sw_query(con, load_sql(missing_file)))
    check(!is.null(e), "2 the failed load raises inside the transaction")
    e <- err_of(sw_query(con, "SELECT 1"))
    check(!is.null(e) && grepl("25P02", conditionMessage(e), fixed = TRUE), "2 the next statement raises 25P02")
    sw_query(con, "ROLLBACK")
    check(count_rows(con) == "0", "2 the row of the failed transaction is not stored")
    # 3. A load refused by local_data_dir: the same frame, the session kept.
    root <- tempfile("sw292root"); dir.create(root)
    c2 <- sw_connect(h, db, user, pass, local_data_dir = root)
    e <- err_of(sw_query(c2, load_sql("/etc/hostname")))
    m <- if (is.null(e)) "no error" else conditionMessage(e)
    check(!is.null(e) && grepl("refused", m, fixed = TRUE) &&
            grepl("Transaction rolled back by client", m, fixed = TRUE), paste("3 the refused load: local reason and server text:", m))
    check(!isTRUE(c2$closed) && identical(sw_query(c2, "SELECT 8 AS a")$A, "8"), "3 the session works after the refusal")
    sw_close(c2)
    # 4. Control: a good load still works.
    good <- tempfile("sw292good"); writeLines(c("1", "2", "3"), good)
    check(sw_execute(con, load_sql(good)) == 3, "4 a good load stores 3 rows")
  }, finally = {
    try(sw_query(con, "DROP TABLE SW292_R_T IF EXISTS"), silent = TRUE)
    try(sw_close(con), silent = TRUE)
  })
}
if (failed) quit(status = 1)
cat("ok exttab_load_fail_292_live\n")

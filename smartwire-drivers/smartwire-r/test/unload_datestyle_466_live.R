#!/usr/bin/env Rscript
# Live test (#488, #466): SET DATESTYLE is refused and a date stays readable;
# two unloads (a relative and an absolute name) give the rows once. The test
# creates the table SW466_R in the test database and drops it at the end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST] \
#     Rscript test/unload_datestyle_466_live.R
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
for (h in hosts) {
  cat("== host", match(h, hosts), "\n")
  dir <- normalizePath(tempfile("sw466r_"), mustWork = FALSE); dir.create(dir)
  con <- sw_connect(h, db, user, pass, local_data_dir = dir)
  e <- tryCatch({ sw_query(con, "SET DATESTYLE TO 'GERMAN'"); NULL }, error = function(e) e)
  check(inherits(e, "smartwire_error") && grepl("DATESTYLE", conditionMessage(e)), "SET DATESTYLE refused")
  d <- sw_query(con, "SELECT DATE '2024-03-04' AS d")
  check(grepl("2024-03-04", format(d[[1]][1])), paste("date after the refusal:", format(d[[1]][1])))
  try(sw_query(con, "DROP TABLE SW466_R"), silent = TRUE)
  sw_query(con, "CREATE TABLE SW466_R (i INT, v VARCHAR(20))")
  for (r in c("1,'a'", "2,NULL", "3,'c,d'")) sw_query(con, sprintf("INSERT INTO SW466_R VALUES (%s)", r))
  for (name in c("rel.txt", file.path(dir, "abs.txt"))) {
    for (i in 1:2)
      sw_query(con, sprintf(paste0("CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' DELIMITER '|' ",
                                   "NULLVALUE 'NULL') AS SELECT * FROM SW466_R"), name))
    f <- file.path(dir, basename(name))
    n <- if (file.exists(f)) length(readLines(f)) else -1L
    check(n == 3L, sprintf("two unloads to %s give 3 lines (got %d)", basename(name), n))
  }
  sw_query(con, "DROP TABLE SW466_R")
  sw_close(con)
  unlink(dir, recursive = TRUE)
}
quit(status = if (failed) 1L else 0L)

#!/usr/bin/env Rscript
# Live test (#862): a failed unload removes the file it created, and the
# retry after a data fix works. It creates T862_R in the test database and drops it.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... Rscript test/unload_cleanup_862_live.R
source(if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R")
hosts <- strsplit(Sys.getenv("SMARTWIRE_TEST_HOSTS"), ",")[[1]]
user <- Sys.getenv("SMARTWIRE_TEST_USER"); pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB")
if (!length(hosts) || user == "" || pass == "" || db == "") { cat("set the SMARTWIRE_TEST_* variables\n"); quit(status = 2) }
failed <- FALSE
check <- function(ok, what) { if (!isTRUE(ok)) failed <<- TRUE; cat(if (isTRUE(ok)) "ok  " else "FAIL", what, "\n") }
for (i in seq_along(hosts)) {
  cat("-- host", i, "\n")
  con <- sw_connect(hosts[i], db, user, pass)
  sw_execute(con, "DROP TABLE T862_R IF EXISTS")
  sw_execute(con, "CREATE TABLE T862_R (ID INT, V VARCHAR(20)) DISTRIBUTE ON RANDOM")
  sw_execute(con, "INSERT INTO T862_R VALUES (1, 'a|b')")
  f <- tempfile("t862r_", fileext = ".txt")
  sql <- sprintf(paste0("CREATE EXTERNAL TABLE '%s' USING (REMOTESOURCE 'odbc' DELIMITER '|') ",
                        "AS SELECT * FROM T862_R"), f)
  e <- tryCatch({ sw_query(con, sql); NULL }, error = function(e) e)
  check(!is.null(e), paste("the unload fails:", if (!is.null(e)) conditionMessage(e)))
  check(!file.exists(f), "the failed unload left no file")
  sw_execute(con, "UPDATE T862_R SET V = 'ab'")
  e <- tryCatch({ sw_query(con, sql); NULL }, error = function(e) e)
  check(is.null(e) && file.exists(f) && identical(readLines(f), "1|ab"),
        paste("the retry works", if (!is.null(e)) conditionMessage(e)))
  unlink(f)
  sw_execute(con, "DROP TABLE T862_R IF EXISTS")
  sw_close(con)
}
quit(status = if (failed) 1 else 0)

#!/usr/bin/env Rscript
# Live test (#716): statement 3 of a text fails; the error names it and says
# whether statements 1-2 are committed. A second session counts the rows.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST] Rscript test/batch_counts_716_live.R
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
hosts <- Sys.getenv("SMARTWIRE_TEST_HOSTS")
user <- Sys.getenv("SMARTWIRE_TEST_USER")
pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB", "SWTEST")
if (hosts == "" || user == "" || pass == "") {
  cat("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n")
  quit(status = 2)
}
failed <- FALSE
check <- function(ok, what) {
  cat(if (ok) "ok  " else "FAIL", what, "\n")
  if (!ok) failed <<- TRUE
}
sql <- paste("insert into SW716_R values ('a')",
             "insert into SW716_R select 'b' union all select 'c'",
             "insert into SW716_R values ('toolong')",
             "insert into SW716_R values ('d')", sep = "; ")
for (host in strsplit(hosts, ",")[[1]]) {
  a <- sw_connect(host, db, user, pass); b <- sw_connect(host, db, user, pass)
  try(sw_execute(a, "drop table SW716_R"), silent = TRUE)
  sw_execute(a, "create table SW716_R (s varchar(3))")
  cnt <- function() as.integer(sw_query(b, "select count(*) c from SW716_R")$C)
  for (tx in c(FALSE, TRUE)) {
    sw_execute(a, "truncate table SW716_R")
    if (tx) sw_query(a, "begin")
    e <- tryCatch(sw_query_multi(a, sql), error = function(e) e)
    m <- conditionMessage(e)
    check(inherits(e, "smartwire_error") && length(e$results) == 2L, "two results kept")
    check(grepl("statement 3 failed", m, fixed = TRUE) && grepl("(3 rows)", m, fixed = TRUE),
          "message names set 3 and 3 rows")
    if (tx) {
      check(grepl("not committed", m, fixed = TRUE) && cnt() == 0L, "tx: not committed, 0 visible")
      try(sw_query(a, "rollback"), silent = TRUE)
    } else {
      check(grepl("are committed", m, fixed = TRUE) && cnt() == 3L, "autocommit: committed, 3 visible")
    }
  }
  sw_execute(a, "drop table SW716_R")
  sw_close(a); sw_close(b)
}
quit(status = if (failed) 1 else 0)

#!/usr/bin/env Rscript
# Live test (#237, #238) against real appliances. Every query is short: R has
# no cancel, and NPS 7.2 restarts when a client closes its socket during a query.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST] Rscript test/live_237_test.R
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
err_of <- function(expr) tryCatch({ expr; "" }, error = function(e) conditionMessage(e))
check <- function(ok, what) {
  cat(if (ok) "ok  " else "FAIL", what, "\n")
  if (!ok) failed <<- TRUE
}
failed <- FALSE

for (host in strsplit(hosts, ",")[[1]]) {
  cat("== host", which(strsplit(hosts, ",")[[1]] == host), "\n")
  con <- sw_connect(host, db, user, pass)
  try(sw_execute(con, "drop table SW237_R_T"), silent = TRUE)
  sw_execute(con, "create table SW237_R_T (i int, s varchar(5))")

  # Item 2: empty SQL, then two statements that must give their own rows.
  check(grepl("empty SQL", err_of(sw_query(con, ""))), "empty SQL refused")
  check(grepl("empty SQL", err_of(sw_query(con, "  \n"))), "blank SQL refused")
  check(identical(sw_query(con, "select 11 as a")$A, "11"), "select 11 after empty SQL")
  check(identical(sw_query(con, "select 13 as a")$A, "13"), "select 13 gives 13")

  # Item 1: the transaction case of the issue.
  sw_query(con, "begin")
  check(sw_transaction_status(con) == "active", "begin opens")
  e <- err_of(sw_query(con, "select * from SW237_R_NOSUCH"))
  check(nzchar(e), paste("error in transaction:", e))
  check(sw_transaction_status(con) == "failed", "status failed")
  check(grepl("25P02", err_of(sw_execute(con, "insert into SW237_R_T values (1,'a')"))),
        "insert refused 25P02")
  check(grepl("25P02", err_of(sw_query(con, "select 99 as a"))), "select refused 25P02")
  check(grepl("40000", err_of(sw_query(con, "commit"))), "commit fails 40000")
  check(sw_transaction_status(con) == "idle", "status idle after commit")
  check(identical(sw_query(con, "select count(*) as n from SW237_R_T")$N, "0"),
        "no row stored")
  # The same in one call, and ROLLBACK ends it.
  e <- err_of(sw_query(con, "begin; select 1/0; select 3"))
  check(nzchar(e) && sw_transaction_status(con) == "failed", "begin + error in one call")
  sw_query(con, "rollback")
  check(sw_transaction_status(con) == "idle", "rollback ends the failed transaction")
  # A good transaction still commits.
  sw_query(con, "begin work")
  check(sw_execute(con, "insert into SW237_R_T values (2,'b')") == 1L, "insert in transaction")
  sw_query(con, "commit work")
  check(sw_transaction_status(con) == "idle", "commit work closes")

  # Item 3: multi-statement text.
  df <- sw_query(con, "select 1 as a; select 2 as a; select 3 as c")
  check(identical(names(df), "C") && identical(df$C, "3"), "sw_query gives last select only")
  rs <- sw_query_multi(con, "select 1 as a; select 2 as b")
  check(length(rs) == 2L && identical(rs[[1]]$data$A, "1") && identical(rs[[2]]$data$B, "2"),
        "sw_query_multi gives each result")
  e <- tryCatch(sw_query_multi(con, "select 1 as a; select 1/0; select 3"),
                smartwire_error = function(e) e)
  check(inherits(e, "smartwire_error") && length(e$results) == 1L, "error in the middle")
  check(identical(sw_query(con, "select i from SW237_R_T")$I, "2"), "committed row is there")

  sw_execute(con, "drop table SW237_R_T")
  sw_close(con)

  # A second session sees the committed row only (table dropped: check it is gone).
  con2 <- sw_connect(host, db, user, pass)
  check(grepl("does not exist", err_of(sw_query(con2, "select * from SW237_R_T"))),
        "SW237_R_T dropped")
  sw_close(con2)

  # #238: wrong database gives a reason; a bad level fails before I/O.
  e <- err_of(sw_connect(host, "SW237_R_NOSUCHDB", user, pass))
  check(grepl("does not exist", e), paste("wrong database reason:", e))
  check(grepl("0..3", err_of(sw_connect(host, db, user, pass, security_level = -1L))),
        "security_level -1 refused")
}
if (failed) quit(status = 1)
cat("[OK] live_237_test\n")

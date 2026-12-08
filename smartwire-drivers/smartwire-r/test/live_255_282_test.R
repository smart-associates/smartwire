#!/usr/bin/env Rscript
# Live test (#255, #282) against real appliances. Short statements only.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST] Rscript test/live_255_282_test.R
# #282: the test hides a failed statement from the driver (it clears the
# failed flag), so the driver sends COMMIT in an aborted transaction. The
# server answers with the tag COMMIT and the notice "COMMIT ignored"; the
# driver must fail with 40000, and a second connection must see no row.
# #255: NPS never answers COMMIT with the tag ROLLBACK, so the live part
# checks that the statement counting invents no 40000 on real answers.
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)

hosts <- strsplit(Sys.getenv("SMARTWIRE_TEST_HOSTS"), ",")[[1]]
user <- Sys.getenv("SMARTWIRE_TEST_USER")
pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB", "SWTEST")
if (!length(hosts) || user == "" || pass == "") {
  cat("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n")
  quit(status = 2)
}
failed <- FALSE
check <- function(ok, what) {
  cat(if (isTRUE(ok)) "ok  " else "FAIL", what, "\n")
  if (!isTRUE(ok)) failed <<- TRUE
}
err_of <- function(expr) tryCatch({ expr; NULL }, error = function(e) e)
rows <- function(con2, v)
  sw_query(con2, sprintf("select count(*) as n from SW282_R_T where i = %d", v))$N

for (i in seq_along(hosts)) {
  cat("== host", i, "\n")
  con <- sw_connect(hosts[i], db, user, pass)
  con2 <- sw_connect(hosts[i], db, user, pass)
  try(sw_execute(con, "drop table SW282_R_T"), silent = TRUE)
  sw_execute(con, "create table SW282_R_T (i int)")

  # #282: COMMIT of an aborted transaction that the driver did not see.
  sw_query(con, "begin")
  sw_execute(con, "insert into SW282_R_T values (1)")
  check(!is.null(err_of(sw_query(con, "select 1/0 as a"))), "the statement fails")
  con$tx_failed <- FALSE                  # hide the failure from the driver
  e <- err_of(sw_query(con, "commit"))
  check(!is.null(e) && identical(e$sqlstate, "40000") &&
          grepl("COMMIT ignored", conditionMessage(e), ignore.case = TRUE),
        paste("COMMIT ignored gives 40000:", if (!is.null(e)) conditionMessage(e)))
  check(identical(sw_transaction_status(con), "idle"), "status idle after 40000")
  check(identical(rows(con2, 1L), "0"), "no row committed")

  # The same with COMMIT WORK in a /* nested */ comment text.
  sw_query(con, "begin")
  sw_execute(con, "insert into SW282_R_T values (2)")
  invisible(err_of(sw_query(con, "select 1/0 as a")))
  con$tx_failed <- FALSE
  e <- err_of(sw_query(con, "/* a /* b */ c */ commit work"))
  check(!is.null(e) && identical(e$sqlstate, "40000"), "COMMIT WORK after nested comment: 40000")
  check(identical(rows(con2, 2L), "0"), "no row committed (COMMIT WORK)")

  # #255: real answers make no 40000.
  sw_query(con, "begin")
  sw_execute(con, "insert into SW282_R_T values (3)")
  r <- err_of(sw_query_multi(con, "commit; rollback"))
  check(is.null(r), "commit; rollback succeeds")
  check(identical(rows(con2, 3L), "1"), "row 3 committed")
  sw_query(con, "begin")
  e <- err_of(sw_query_multi(con, "insert into SW282_R_T values (4); select ';commit' as a; commit"))
  check(is.null(e), "insert; select ';commit'; commit succeeds")
  check(identical(rows(con2, 4L), "1"), "row 4 committed")
  e <- err_of(sw_query(con, "commit"))
  check(is.null(e), "COMMIT with no transaction (notice 'no transaction in progress') succeeds")
  sw_query(con, "begin")
  sw_execute(con, "insert into SW282_R_T values (5)")
  check(is.null(err_of(sw_query(con, "rollback"))), "rollback succeeds")
  check(identical(rows(con2, 5L), "0"), "row 5 rolled back")

  sw_execute(con, "drop table SW282_R_T")
  sw_close(con); sw_close(con2)
}
cat(if (failed) "[FAIL] live_255_282_test\n" else "[OK] live_255_282_test\n")
quit(status = if (failed) 1 else 0)

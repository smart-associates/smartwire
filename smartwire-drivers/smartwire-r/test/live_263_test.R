#!/usr/bin/env Rscript
# Live test (#263) against real appliances.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB"        every host: short statements only
#   SMARTWIRE_TEST_CANCEL_HOSTS="hostB"       the cancel cases: NEVER an NPS 7.2
#   SMARTWIRE_TEST_USER=... SMARTWIRE_TEST_PASSWORD=... [SMARTWIRE_TEST_DB=SWTEST]
#   Rscript test/live_263_test.R
# On every host: the session gives BackendKeyData, a statement runs with no
# query_timeout, and query_timeout validation. On the cancel hosts: a long
# cross join stops at query_timeout (cancel, drain, 57014) and the
# connection stays usable; an interrupt does the same; sw_close() of a busy
# connection cancels first, and the server then runs no statement for it.
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)

hosts <- strsplit(Sys.getenv("SMARTWIRE_TEST_HOSTS"), ",")[[1]]
cancel_hosts <- strsplit(Sys.getenv("SMARTWIRE_TEST_CANCEL_HOSTS"), ",")[[1]]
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
LONG <- "select count(*) from SW263_R_T a, SW263_R_T b, SW263_R_T c, SW263_R_T d"
# Statements of a session that still run, from a second connection.
running <- function(con2, pid)
  sw_query(con2, sprintf(
    "select count(*) as n from _v_session where id = %d and status = 'active'", pid))$N

for (i in seq_along(hosts)) {
  host <- hosts[i]
  cancel_ok <- host %in% cancel_hosts
  cat("== host", i, if (cancel_ok) "(cancel cases)" else "(short statements only)", "\n")
  con <- sw_connect(host, db, user, pass)
  check(is.integer(con$backend_pid) && is.integer(con$backend_key), "BackendKeyData kept")
  check(grepl("^[0-9.]+$", con$addr), "host name resolved once to an IPv4 address")
  check(is.null(con$query_timeout), "no query_timeout by default")
  check(identical(sw_query(con, "select 5 as a")$A, "5"), "statement with no timeout")
  e <- err_of(sw_connect(host, db, user, pass, query_timeout = -1))
  check(!is.null(e) && grepl("query_timeout", conditionMessage(e)), "query_timeout -1 refused")
  if (cancel_ok) {
    try(sw_execute(con, "drop table SW263_R_T"), silent = TRUE)
    sw_execute(con, "create table SW263_R_T (i int) distribute on random")
    sw_execute(con, "insert into SW263_R_T select 1 from _v_dual")
    for (k in 1:9) sw_execute(con, "insert into SW263_R_T select i from SW263_R_T")  # 512 rows
    con2 <- sw_connect(host, db, user, pass)
    pid <- sw_query(con, "select current_sid as s")   # session id for _v_session
    sid <- as.integer(pid$S)

    # 1. query_timeout: cancel, drain, 57014, usable.
    con$query_timeout <- 2
    t0 <- Sys.time()
    e <- err_of(sw_query(con, LONG))
    took <- as.numeric(Sys.time() - t0, units = "secs")
    check(!is.null(e) && identical(e$sqlstate, "57014"),
          paste("timeout gives 57014:", if (!is.null(e)) conditionMessage(e)))
    check(took < 15, sprintf("timeout ends in %.1f s", took))
    check(!isTRUE(con$closed) && !isTRUE(con$busy), "connection usable after timeout")
    con$query_timeout <- NULL
    check(identical(sw_query(con, "select 6 as a")$A, "6"), "next statement runs")

    # 2. Interrupt: cancel, drain, 57014, usable.
    system(sprintf("(sleep 2; kill -INT %d) >/dev/null 2>&1 &", Sys.getpid()))
    e <- err_of(sw_query(con, LONG))
    check(!is.null(e) && identical(e$sqlstate, "57014") &&
            grepl("interrupted", conditionMessage(e)),
          paste("interrupt gives 57014:", if (!is.null(e)) conditionMessage(e)))
    check(identical(sw_query(con, "select 7 as a")$A, "7"), "usable after interrupt")

    # 2b. (PR #297 review) A second interrupt does not cut the drain: 57014,
    # and the connection stays usable. NPS ends a cancelled statement fast,
    # so the second interrupt can also come after the call; the wait below
    # takes it then.
    system(sprintf("(sleep 2; kill -INT %d; sleep 0.05; kill -INT %d) >/dev/null 2>&1 &",
                   Sys.getpid(), Sys.getpid()))
    e <- tryCatch(sw_query(con, LONG), error = function(e) e,
                  interrupt = function(i) simpleError("the interrupt escaped"))
    check(identical(e$sqlstate, "57014"),
          paste("two interrupts give 57014:", conditionMessage(e)))
    late <- tryCatch({ Sys.sleep(1); "no" }, interrupt = function(i) "yes")
    cat("     (second interrupt after the call:", late, ")\n")
    check(!isTRUE(con$closed) && identical(sw_query(con, "select 8 as a")$A, "8"),
          "usable after two interrupts")

    # 3. sw_close() of a busy connection (the state that an interrupt during
    # the cancel wait leaves): cancel, drain, close; the server stops.
    writeBin(c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
               charToRaw(LONG), as.raw(0)), con$s)
    flush(con$s)
    con$busy <- TRUE; con$framing_ok <- TRUE; con$closed <- TRUE
    Sys.sleep(2)
    check(identical(running(con2, sid), "1"), "the long statement runs (second connection)")
    t0 <- Sys.time()
    w <- NULL
    withCallingHandlers(sw_close(con), warning = function(x) {
      w <<- conditionMessage(x); invokeRestart("muffleWarning") })
    check(is.null(w), paste("close drained with no warning", if (!is.null(w)) w))
    check(isTRUE(con$sock_closed), sprintf("closed in %.1f s",
                                           as.numeric(Sys.time() - t0, units = "secs")))
    Sys.sleep(1)
    check(identical(running(con2, sid), "0"), "no statement of the closed session runs")
    sw_execute(con2, "drop table SW263_R_T")
    sw_close(con2)
  } else {
    sw_close(con)
  }
}
cat(if (failed) "[FAIL] live_263_test\n" else "[OK] live_263_test\n")
quit(status = if (failed) 1 else 0)

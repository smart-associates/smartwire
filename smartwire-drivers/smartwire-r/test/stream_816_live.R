#!/usr/bin/env Rscript
# Live test (#816, #817) against real appliances. It creates T816R_N (1024
# rows) in the test database and drops it at the end.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... \
#   SMARTWIRE_TEST_PASSWORD=... SMARTWIRE_TEST_DB=... Rscript test/stream_816_live.R [mode]
# mode "small" (default): small queries only, safe on NPS 7.2.
# mode "mem_stream" / "mem_query": read 1,048,576 rows (a cross join) once,
#   with sw_fetch(5000) or with sw_query(), and print the peak memory of the
#   process (VmHWM). Run these on NPS 11.2 only, one host, one per process.
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
hosts <- strsplit(Sys.getenv("SMARTWIRE_TEST_HOSTS"), ",")[[1]]
user <- Sys.getenv("SMARTWIRE_TEST_USER"); pass <- Sys.getenv("SMARTWIRE_TEST_PASSWORD")
db <- Sys.getenv("SMARTWIRE_TEST_DB")
mode <- commandArgs(TRUE)[1]; if (is.na(mode)) mode <- "small"
if (!length(hosts) || user == "" || pass == "" || db == "") {
  cat("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n")
  quit(status = 2)
}
failed <- FALSE
check <- function(ok, what) {
  if (!isTRUE(ok)) failed <<- TRUE
  cat(if (isTRUE(ok)) "ok  " else "FAIL", what, "\n")
}
hwm <- function() {
  l <- grep("^VmHWM", readLines("/proc/self/status"), value = TRUE)
  as.numeric(gsub("[^0-9]", "", l)) / 1024
}
setup <- function(con) {
  sw_execute(con, "DROP TABLE T816R_N IF EXISTS")
  sw_execute(con, "CREATE TABLE T816R_N (X INT8) DISTRIBUTE ON RANDOM")
  sw_execute(con, "INSERT INTO T816R_N VALUES (0)")
  for (k in 0:9) sw_execute(con, sprintf("INSERT INTO T816R_N SELECT X + %d FROM T816R_N", 2^k))
}
err_of <- function(expr) tryCatch({ expr; NULL }, error = function(e) e)

if (mode %in% c("mem_stream", "mem_query")) {
  con <- sw_connect(hosts[1], db, user, pass)
  setup(con)
  sql <- "SELECT A.X * 1024 + B.X FROM T816R_N A CROSS JOIN T816R_N B"
  t0 <- Sys.time(); base <- hwm()
  n <- 0
  if (mode == "mem_stream") {
    res <- sw_send_query(con, sql)
    while (!sw_has_completed(res)) n <- n + nrow(sw_fetch(res, 5000))
    sw_clear_result(res)
  } else {
    n <- nrow(sw_query(con, sql))
  }
  cat(sprintf("%s rows=%d VmHWM_before=%.1f MB VmHWM_after=%.1f MB seconds=%.0f\n", mode, n,
              base, hwm(), as.numeric(Sys.time() - t0, units = "secs")))
  check(n == 1048576, paste(mode, "reads every row"))
  sw_execute(con, "DROP TABLE T816R_N IF EXISTS")
  sw_close(con)
  quit(status = if (failed) 1 else 0)
}

for (i in seq_along(hosts)) {
  cat("-- host", i, "\n")
  con <- sw_connect(hosts[i], db, user, pass)
  setup(con)
  # 1. A stream reads the same rows as sw_query().
  all <- sw_query(con, "SELECT X FROM T816R_N ORDER BY X")
  res <- sw_send_query(con, "SELECT X FROM T816R_N ORDER BY X")
  got <- character(0)
  while (!sw_has_completed(res)) got <- c(got, sw_fetch(res, 100)$X)
  sw_clear_result(res)
  check(identical(got, all$X) && length(got) == 1024L, "stream gives the 1024 rows of sw_query")
  # 2. Early clear after 10 rows (no cancel), then a new query.
  res <- sw_send_query(con, "SELECT X FROM T816R_N")
  invisible(sw_fetch(res, 10))
  e <- err_of(sw_query(con, "SELECT 1"))
  check(!is.null(e) && grepl("busy", conditionMessage(e)), "a second query while open is busy")
  ok <- sw_clear_result(res)
  check(isTRUE(ok) && identical(sw_query(con, "SELECT 7 AS A")$A, "7"),
        "early clear, then the connection works")
  # 3. Early clear inside a transaction keeps the transaction.
  sw_execute(con, "BEGIN")
  sw_execute(con, "INSERT INTO T816R_N VALUES (-1)")
  res <- sw_send_query(con, "SELECT X FROM T816R_N")
  invisible(sw_fetch(res, 10)); sw_clear_result(res)
  check(identical(sw_transaction_status(con), "active") &&
        identical(sw_query(con, "SELECT COUNT(*) AS N FROM T816R_N WHERE X = -1")$N, "1"),
        "early clear inside a transaction keeps it open")
  sw_execute(con, "ROLLBACK")
  # 4. SQLSTATE (#817), text unchanged.
  e <- err_of(sw_query(con, "SELECT * FROM NO_SUCH_TAB_T816R"))
  check(!is.null(e) && identical(e$sqlstate, "42P01") && startsWith(conditionMessage(e), "ERROR:  relation does not exist"),
        paste("missing table: 42P01 /", if (!is.null(e)) conditionMessage(e)))
  e <- err_of({ r <- sw_send_query(con, "SELECT 1 / (X - X) FROM T816R_N"); sw_fetch(r, 2000) })
  check(!is.null(e) && identical(e$sqlstate, "22012"),
        paste("divide by zero in a stream: 22012 /", if (!is.null(e)) conditionMessage(e)))
  check(identical(sw_query(con, "SELECT 8 AS A")$A, "8"), "usable after a stream error")
  # 5. A slow caller with a 1 s timeout reads all rows.
  res <- sw_send_query(con, "SELECT X FROM T816R_N", timeout = 1)
  n <- 0
  while (!sw_has_completed(res)) { Sys.sleep(0.4); n <- n + nrow(sw_fetch(res, 300)) }
  check(n == 1024, "slow caller with timeout 1 s reads all rows")
  sw_execute(con, "DROP TABLE T816R_N IF EXISTS")
  sw_close(con)
}
quit(status = if (failed) 1 else 0)

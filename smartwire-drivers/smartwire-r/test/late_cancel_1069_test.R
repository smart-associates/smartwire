# Regression test (#1069, rule 9.10.1 of docs/session-settings.md): a cancel
# request that reaches NPS after the 'Z' of a statement, while the session is
# idle in a transaction, aborts that transaction. NPS 11.2 then sends an extra
# 'E' ("Query was cancelled.") and 'Z'. The driver must (1) send no cancel
# when the complete answer is already received, and (2) read a late 'E' with
# its 'Z', mark the transaction failed and raise, never read it as the answer
# of the next statement. The fake appliance is a child process
# (fake_nps_proc.R): its event log shows every cancel request.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))
source(file.path(here, "test/fake_nps_proc.R"), local = TRUE)
options(smartwire.cancel_seconds = 3, smartwire.drain_seconds = 4)

CANCEL <- "cancel 16 80877102 4711 -12345"
no_cancel <- function(ev) !any(startsWith(ev, "cancel"))

# 1. sw_cancel() when the complete answer is in the socket buffer but not
#    parsed: no cancel request, the connection stays usable. Inside a
#    transaction too, where a late cancel would abort it.
for (in_tx in c(FALSE, TRUE)) local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 3), fC("SELECT 3"), fZ()); log_event("sent")
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("2"), fC("SELECT 1"), fZ())
    watch(10)')
  f$con$in_tx <- in_tx
  res <- sw_send_query(f$con, "select a from t")
  invisible(fake_proc_log(f, until = "sent"))
  Sys.sleep(0.3)                         # the rest of the answer is now received
  stopifnot(!isTRUE(res$eof), isTRUE(sw_cancel(res)), !isTRUE(f$con$closed))
  stopifnot(identical(sw_transaction_status(f$con), if (in_tx) "active" else "idle"))
  stopifnot(identical(sw_query(f$con, "select 2")$A, "2"))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(no_cancel(ev), identical(ev, c("sent", "query select 2", "eof", "done")))
  cat("ok cancel_after_complete_answer_sends_nothing in_tx =", in_tx, "\n")
})

# 2. A paused consumer under a timeout: the answer is complete in the buffer,
#    the caller waits longer than the timeout, then fetches. No cancel, no
#    error, every row.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 50), fC("SELECT 50"), fZ()); log_event("sent")
    watch(10)')
  f$con$in_tx <- TRUE
  res <- sw_send_query(f$con, "select a from t", timeout = 0.5)
  Sys.sleep(1)
  d <- sw_fetch(res, 100)
  stopifnot(nrow(d) == 50L, sw_has_completed(res),
            identical(sw_transaction_status(f$con), "active"))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(no_cancel(ev))
  cat("ok paused_consumer_no_cancel\n")
})

# 3. A streamed result times out inside a transaction; the cancel crosses
#    the end of the answer, and the server sends a late 'E' and 'Z'. The
#    driver reads them, raises 57014, and marks the transaction failed. The
#    next statement is refused with nothing sent; ROLLBACK works.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 3))
    ev <- watch(10)
    if (startsWith(ev, "cancel")) send(fC("SELECT 3"), fZ(), fE("Query was cancelled."), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fC("ROLLBACK"), fZ())
    watch(10)')
  f$con$in_tx <- TRUE
  res <- sw_send_query(f$con, "select slow", timeout = 1)
  stopifnot(nrow(sw_fetch(res, 3)) == 3L)
  e <- fake_err(sw_fetch(res, 3))
  stopifnot(identical(e$sqlstate, "57014"), grepl("rolled back", conditionMessage(e)))
  stopifnot(identical(sw_transaction_status(f$con), "failed"), !isTRUE(f$con$closed))
  e2 <- fake_err(sw_query(f$con, "select 2"))
  stopifnot(identical(e2$sqlstate, "25P02"))
  sw_query(f$con, "ROLLBACK")
  stopifnot(identical(sw_transaction_status(f$con), "idle"))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "query ROLLBACK", "eof", "done")))
  cat("ok stream_late_error_marks_tx_failed\n")
})

# 4. sw_query() times out inside a transaction; the cancel crosses the end of
#    the answer and the late 'E' comes at once: the call raises 57014 (not
#    "the result stands"), the transaction is failed.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), fD("1"))
    ev <- watch(10)
    if (startsWith(ev, "cancel")) send(fC("SELECT 1"), fZ(), fE("Query was cancelled."), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fC("ROLLBACK"), fZ())
    watch(10)')
  f$con$in_tx <- TRUE
  f$con$query_timeout <- 1
  e <- fake_err(sw_query(f$con, "select slow"))
  stopifnot(identical(e$sqlstate, "57014"), grepl("rolled back", conditionMessage(e)))
  stopifnot(identical(sw_transaction_status(f$con), "failed"))
  sw_query(f$con, "ROLLBACK")
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "query ROLLBACK", "eof", "done")))
  cat("ok query_late_error_raises_57014\n")
})

# 5. The late 'E' comes after the 0.5 s wait. The next statement finds it
#    first: a COMMIT becomes a ROLLBACK and raises 40000; a SELECT raises
#    57014 with nothing sent. Never is the late 'E' the answer of the next
#    statement.
for (nxt in c("COMMIT", "select 2")) local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), fD("1"))
    ev <- watch(10)
    if (startsWith(ev, "cancel")) { send(fC("SELECT 1"), fZ()); Sys.sleep(1.2)
                                    send(fE("Query was cancelled."), fZ()); log_event("late") }
    q <- read_query(); log_event(paste("query", q))
    send(fC("ROLLBACK"), fZ())
    watch(10)')
  f$con$in_tx <- TRUE
  f$con$query_timeout <- 1
  r <- withCallingHandlers(sw_query(f$con, "select slow"),
                           warning = function(w) invokeRestart("muffleWarning"))
  stopifnot(identical(r$A, "1"), identical(sw_transaction_status(f$con), "active"))
  invisible(fake_proc_log(f, until = "late"))
  Sys.sleep(0.3)                         # the late 'E' is now in the buffer
  f$con$query_timeout <- NULL
  e <- fake_err(sw_query(f$con, nxt))
  if (nxt == "COMMIT") {
    stopifnot(identical(e$sqlstate, "40000"), identical(sw_transaction_status(f$con), "idle"))
  } else {
    stopifnot(identical(e$sqlstate, "57014"), identical(sw_transaction_status(f$con), "failed"))
    sw_query(f$con, "ROLLBACK")
  }
  stopifnot(!isTRUE(f$con$closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "late", "query ROLLBACK", "eof", "done")))
  cat("ok next_statement_reads_late_error_first next =", nxt, "\n")
})

# 6. sw_query() under a timeout that has passed while the complete answer
#    waits in the socket buffer (the fake sends the answer before it reads
#    the statement): no cancel, the result stands, the transaction stays open.
local({
  f <- fake_proc_start('
    send(fT("A"), fD("7"), fC("SELECT 1"), fZ()); log_event("sent")
    q <- read_query(); log_event(paste("query", q))
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("2"), fC("SELECT 1"), fZ())
    watch(10)')
  invisible(fake_proc_log(f, until = "sent"))
  Sys.sleep(0.3)
  f$con$in_tx <- TRUE
  f$con$query_timeout <- 1e-6            # the deadline passes before the first wait
  r <- sw_query(f$con, "select 7")
  stopifnot(is.data.frame(r), identical(r$A, "7"),
            identical(sw_transaction_status(f$con), "active"), !isTRUE(f$con$closed))
  f$con$query_timeout <- NULL
  stopifnot(identical(sw_query(f$con, "select 2")$A, "2"))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(no_cancel(ev),
            identical(ev, c("sent", "query select 7", "query select 2", "eof", "done")))
  cat("ok query_timeout_after_complete_answer_sends_nothing\n")
})

# 7. sw_close() of a busy connection whose answer is already received: no
#    cancel request goes before the close.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), fD("1"), fC("SELECT 1"), fZ()); log_event("sent")
    watch(10)')
  writeBin(c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)), charToRaw("select 1"), as.raw(0)),
           f$con$s)
  flush(f$con$s)
  f$con$busy <- TRUE; f$con$framing_ok <- TRUE   # a call stopped between two messages
  invisible(fake_proc_log(f, until = "sent"))
  Sys.sleep(0.3)
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(no_cancel(ev), identical(ev, c("sent", "eof", "done")))
  cat("ok close_after_complete_answer_sends_nothing\n")
})

# 8. The bounds of the hold. The server sends rows without end, and the test
#    makes the reader slow (2 ms for each message), so the server stays ahead
#    and no probe finds an empty socket. The cancel must still go: after 1 s
#    of reading (the byte bound is off), and after 8 MiB (the time bound is
#    off). The fake writes only when the socket takes data, so it can see the
#    cancel connection while the driver waits for its close.
STREAM_SCRIPT <- '
    q <- read_query()
    send(fT("A"))
    chunk <- fD(strrep("x", %d))
    sent <- 0; end <- Sys.time() + 30; got <- FALSE
    repeat {
      r <- socketSelect(list(main, srv), write = c(TRUE, FALSE), timeout = 1)
      if (isTRUE(r[2])) { ev <- watch(2); got <- TRUE; break }
      if (isTRUE(r[1])) { send(chunk); sent <- sent + length(chunk) }
      if (Sys.time() > end || sent > %s) break
    }
    log_event(paste("bytes", sent))
    send(fE("Query was cancelled."), fZ())
    if (!got) watch(15)
    watch(10)'
slow_reader <- function(expr) {
  fast <- .sw_msg
  # Slow only in the hold (con$gate_read), not in the drain after the cancel.
  .sw_msg <<- function(con) { if (isTRUE(con$gate_read)) Sys.sleep(0.002); fast(con) }
  on.exit(.sw_msg <<- fast)
  expr
}
local({
  .SW_HOLD_MAX_BYTES <<- Inf
  on.exit(.SW_HOLD_MAX_BYTES <<- 8 * 1048576)
  f <- fake_proc_start(sprintf(STREAM_SCRIPT, 8192L, "1024 * 1048576"))
  res <- sw_send_query(f$con, "select a from endless")
  Sys.sleep(0.5)                         # the rows flow now
  t0 <- Sys.time()
  stopifnot(isTRUE(slow_reader(sw_cancel(res))), !isTRUE(f$con$closed))
  took <- as.numeric(Sys.time() - t0, units = "secs")
  sw_close(f$con)
  ev <- fake_proc_log(f)
  i <- which(startsWith(ev, "cancel"))
  stopifnot(length(i) == 1L, i < which(startsWith(ev, "bytes")), took >= 1)
  cat("ok hold_ends_after_1s_of_reading\n")
})
local({
  .SW_HOLD_MAX_SECS <<- 600
  on.exit(.SW_HOLD_MAX_SECS <<- 1)
  f <- fake_proc_start(sprintf(STREAM_SCRIPT, 16384L, "48 * 1048576"))
  res <- sw_send_query(f$con, "select a from endless")
  Sys.sleep(0.5)
  rx0 <- f$con$rx
  stopifnot(isTRUE(slow_reader(sw_cancel(res))), !isTRUE(f$con$closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  i <- which(startsWith(ev, "cancel")); b <- which(startsWith(ev, "bytes"))
  sent <- as.numeric(sub("bytes ", "", ev[b]))
  # The cancel came before the server gave up at 48 MiB, and the reader had
  # read 8 MiB or more before it.
  stopifnot(length(i) == 1L, i < b, sent >= 8 * 1048576, sent < 48 * 1048576,
            f$con$rx - rx0 >= 8 * 1048576)
  cat("ok hold_ends_after_8MiB\n")
})

# 9. The late 'E' comes after the first look of the next statement. The
#    watch stays on inside the transaction: the statement after it finds the
#    'E' first and raises; it never reads it as its own answer.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), fD("1"))
    ev <- watch(10)
    if (startsWith(ev, "cancel")) send(fC("SELECT 1"), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("2"), fC("SELECT 1"), fZ(), fE("Query was cancelled."), fZ()); log_event("late")
    q <- read_query(); log_event(paste("query", q))
    send(fC("ROLLBACK"), fZ())
    watch(10)')
  f$con$in_tx <- TRUE
  f$con$query_timeout <- 1
  r <- withCallingHandlers(sw_query(f$con, "select slow"),
                           warning = function(w) invokeRestart("muffleWarning"))
  f$con$query_timeout <- NULL
  stopifnot(identical(sw_query(f$con, "select 2")$A, "2"))
  invisible(fake_proc_log(f, until = "late"))
  Sys.sleep(0.3)
  e <- fake_err(sw_query(f$con, "select 3"))
  stopifnot(identical(e$sqlstate, "57014"), identical(sw_transaction_status(f$con), "failed"))
  sw_query(f$con, "ROLLBACK")
  stopifnot(identical(sw_transaction_status(f$con), "idle"), !isTRUE(f$con$late_watch))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "query select 2", "late", "query ROLLBACK", "eof", "done")))
  cat("ok late_watch_lasts_for_the_transaction\n")
})

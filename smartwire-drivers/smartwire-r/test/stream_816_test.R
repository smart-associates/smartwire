# Regression test (#816): sw_query() held the whole answer in memory. A
# streamed result (sw_send_query + sw_fetch) reads rows from the socket only
# when the caller asks. The owner rules (see R/smartwire.R, "streamed
# results") each have a case here. The fake appliance is a child process
# (fake_nps_proc.R): its event log shows every cancel request and close, so a
# case fails when an early end sends a cancel.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))
source(file.path(here, "test/fake_nps_proc.R"), local = TRUE)
options(smartwire.cancel_seconds = 3, smartwire.drain_seconds = 2)

CANCEL <- "cancel 16 80877102 4711 -12345"
no_cancel <- function(ev) !any(startsWith(ev, "cancel"))

# 1. Rows come in batches; the driver reads only what a fetch asks for.
local({
  f <- fake_proc_start('
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), rows_of(1, 2500), fC("SELECT 2500"), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("9"), fC("SELECT 1"), fZ())
    watch()')
  res <- sw_send_query(f$con, "select a from t")
  stopifnot(identical(sw_column_info(res)$name, "A"))
  d1 <- sw_fetch(res, 1000)
  # Only the asked rows were read: nothing waits in the buffer, the answer
  # has not ended.
  stopifnot(nrow(d1) == 1000L, identical(d1$A[1], "1"), length(res$st$rows) == 0L,
            !isTRUE(res$eof))
  d2 <- sw_fetch(res, 1000); d3 <- sw_fetch(res, 1000)
  stopifnot(nrow(d2) == 1000L, nrow(d3) == 500L, identical(d3$A[500], "2500"),
            sw_has_completed(res), nrow(sw_fetch(res, 10)) == 0L)
  sw_clear_result(res)
  stopifnot(identical(sw_query(f$con, "select 9")$A, "9"))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c("query select a from t", "query select 9", "eof", "done")))
  cat("ok rows_come_in_batches\n")
})

# 2. An early clear sends NO cancel (owner rule), also inside a transaction:
#    the driver reads the rest and drops it; the connection stays usable.
for (in_tx in c(FALSE, TRUE)) local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 3000), fC("SELECT 3000"), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("5"), fC("SELECT 1"), fZ())
    watch(10)')
  f$con$in_tx <- in_tx
  res <- sw_send_query(f$con, "select a from t")
  stopifnot(nrow(sw_fetch(res, 10)) == 10L)
  stopifnot(isTRUE(sw_clear_result(res)), !isTRUE(f$con$closed), !isTRUE(f$con$busy))
  e <- fake_err(sw_fetch(res, 10))
  stopifnot(grepl("cleared", conditionMessage(e)))
  stopifnot(identical(sw_query(f$con, "select 5")$A, "5"))
  stopifnot(identical(sw_transaction_status(f$con), if (in_tx) "active" else "idle"))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(no_cancel(ev), identical(ev, c("query select 5", "eof", "done")))
  cat("ok early_clear_drains_without_cancel in_tx =", in_tx, "\n")
})

# 3. A server error in the middle: the error has its SQLSTATE (#817), the
#    rest is read with no cancel, the connection stays usable.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 5), fE("Divide by 0"), fZ())
    watch(10)')
  res <- sw_send_query(f$con, "select 1/(a-6) from t")
  stopifnot(nrow(sw_fetch(res, 3)) == 3L)
  e <- fake_err(sw_fetch(res, 10))
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "22012"),
            identical(conditionMessage(e), "ERROR:  Divide by 0"))
  stopifnot(!isTRUE(f$con$closed), !isTRUE(f$con$busy), is.null(f$con$stream))
  e <- fake_err(sw_fetch(res, 1))
  stopifnot(grepl("ended with an error", conditionMessage(e)))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c("eof", "done")))
  cat("ok server_error_mid_stream\n")
})

# 4. sw_close() with an open result: drain with no cancel, then close; a later
#    fetch is an error, never a normal end.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 2000), fC("SELECT 2000"), fZ())
    watch(10)')
  res <- sw_send_query(f$con, "select a from t")
  invisible(sw_fetch(res, 5))
  sw_close(f$con)
  e <- fake_err(sw_fetch(res, 5))
  stopifnot(identical(e$sqlstate, "08006"),
            grepl("closed before the end of the stream", conditionMessage(e)))
  stopifnot(!sw_has_completed(res) || identical(res$state, "lost"))
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c("eof", "done")))
  cat("ok close_with_open_result_drains_without_cancel\n")
})

# 5. The timeout counts only the wait for the server. A slow caller (2 s
#    between fetches, timeout 1 s) reads every row; the server sends a batch
#    every 0.6 s.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"))
    for (k in 0:3) { send(rows_of(k * 10 + 1, k * 10 + 10)); Sys.sleep(0.6) }
    send(fC("SELECT 40"), fZ())
    watch(10)')
  res <- sw_send_query(f$con, "select a from t", timeout = 1)
  n <- 0L
  while (!sw_has_completed(res)) {
    Sys.sleep(2)
    n <- n + nrow(sw_fetch(res, 10))
  }
  stopifnot(n == 40L)
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c("eof", "done")))
  cat("ok timeout_ignores_caller_time\n")
})

# 6. A real stall of the server: the deadline wakes the wait, the driver
#    sends the cancel request, drains, and fails with 57014. Usable after.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 3))
    ev <- watch(10)
    if (startsWith(ev, "cancel")) send(fE("Query was cancelled."), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("2"), fC("SELECT 1"), fZ())
    watch(10)')
  res <- sw_send_query(f$con, "select slow", timeout = 1)
  stopifnot(nrow(sw_fetch(res, 3)) == 3L)
  t0 <- Sys.time()
  e <- fake_err(sw_fetch(res, 3))
  el <- as.numeric(Sys.time() - t0, units = "secs")
  stopifnot(identical(e$sqlstate, "57014"), grepl("timeout of 1 s", conditionMessage(e)),
            el < 5)
  stopifnot(!isTRUE(f$con$closed), identical(sw_query(f$con, "select 2")$A, "2"))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "query select 2", "eof", "done")))
  cat("ok stall_times_out_with_cancel\n")
})

# 7. Explicit sw_cancel(): the only other cancel.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 3))
    ev <- watch(10)
    if (startsWith(ev, "cancel")) send(fE("Query was cancelled."), fZ())
    watch(10)')
  res <- sw_send_query(f$con, "select slow")
  invisible(sw_fetch(res, 3))
  stopifnot(isTRUE(sw_cancel(res)), !isTRUE(f$con$closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "eof", "done")))
  cat("ok explicit_cancel\n")
})

# 8. The drain deadline restarts at each message: a message every 1.2 s with
#    a 2 s drain deadline is no stall. Total time 6 s > 2 s.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 2))
    for (k in 1:5) { Sys.sleep(1.2); send(fD("x")) }
    send(fC("SELECT 7"), fZ())
    watch(10)')
  res <- sw_send_query(f$con, "select a from t")
  invisible(sw_fetch(res, 1))
  stopifnot(isTRUE(sw_clear_result(res)), !isTRUE(f$con$closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c("eof", "done")))
  cat("ok drain_deadline_restarts_per_message\n")
})

# 8b. A slow live server with the limit as a connection argument: gaps of
#     1.2 s < 2 s, total 6 s > 2 s, no error. The connection argument wins
#     over the option (0.5 s here would fail the case).
local({
  old <- options(smartwire.drain_seconds = 0.5); on.exit(options(old))
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 2))
    for (k in 1:5) { Sys.sleep(1.2); send(fD("x")) }
    send(fC("SELECT 7"), fZ())
    watch(10)')
  f$con$drain_seconds <- 2
  res <- sw_send_query(f$con, "select a from t")
  invisible(sw_fetch(res, 1))
  stopifnot(isTRUE(sw_clear_result(res)), !isTRUE(f$con$closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c("eof", "done")))
  cat("ok slow_server_connection_limit_no_error\n")
})

# 8c. The default limit is 60 s; sw_connect() checks the argument.
local({
  old <- options(smartwire.drain_seconds = NULL); on.exit(options(old))
  c0 <- new.env(); stopifnot(.sw_early_drain_seconds(c0) == 60)
  c0$drain_seconds <- 7; stopifnot(.sw_early_drain_seconds(c0) == 7)
  e <- fake_err(sw_connect("127.0.0.1", "D", "u", "p", drain_seconds = -1))
  stopifnot(grepl("drain_seconds must be", conditionMessage(e)))
  cat("ok drain_limit_default_and_check\n")
})

# 9b. sw_close() with an open result and a silent server: the close ends
#     with the same error.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 2))
    watch(15)')
  res <- sw_send_query(f$con, "select a from t")
  invisible(sw_fetch(res, 1))
  e <- fake_err(sw_close(f$con))
  stopifnot(identical(e$sqlstate, "08006"), grepl("may still run", conditionMessage(e)),
            isTRUE(f$con$closed))
  ev <- fake_proc_log(f)
  stopifnot(no_cancel(ev), identical(ev, c("eof", "done")))
  cat("ok close_with_silent_server_raises\n")
})

# 9. A silent server on an early end: no cancel; after the no-data deadline
#    the driver closes the connection with a warning, and later calls fail.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 2))
    watch(15)')
  res <- sw_send_query(f$con, "select a from t")
  invisible(sw_fetch(res, 1))
  f$con$in_tx <- TRUE
  t0 <- Sys.time()
  e <- fake_err(sw_clear_result(res))
  el <- as.numeric(Sys.time() - t0, units = "secs")
  # (#816 owner decision) An ERROR the caller sees, with the risk named.
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "08006"),
            grepl("sent nothing for 2 s", conditionMessage(e)),
            grepl("may still run the statement", conditionMessage(e)),
            grepl("rolls back an open transaction", conditionMessage(e)),
            isTRUE(f$con$closed), el >= 1.5, el < 6,
            identical(sw_transaction_status(f$con), "closed"))
  e <- fake_err(sw_query(f$con, "select 1"))
  stopifnot(grepl("connection is closed", conditionMessage(e)))
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c("eof", "done")))
  cat("ok silent_server_drain_closes_without_cancel\n")
})

# 10. The server closes the connection in the middle: an error (08006),
#     never a normal end, and no crash.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 3))
    close(main)')
  res <- sw_send_query(f$con, "select a from t")
  stopifnot(nrow(sw_fetch(res, 3)) == 3L)
  e <- fake_err(sw_fetch(res, 3))
  stopifnot(identical(e$sqlstate, "08006"), !sw_has_completed(res) || res$state == "lost")
  stopifnot(identical(res$state, "lost"), isTRUE(f$con$closed))
  e <- fake_err(sw_fetch(res, 3))
  stopifnot(identical(e$sqlstate, "08006"))
  cat("ok server_close_mid_stream_is_an_error\n")
})

# 11. Busy: while a result is open, another statement fails and sends
#     nothing. A text of two statements is refused before the send.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fT("A"), fD("1"), fD("2"), fC("SELECT 2"), fZ())
  res <- sw_send_query(f$con, "select a from t")
  stopifnot(identical(fake_sent(f), "select a from t"))
  e <- fake_err(sw_query(f$con, "select 1"))
  stopifnot(grepl("busy", conditionMessage(e)), identical(fake_sent(f), character(0)))
  e <- fake_err(sw_send_query(f$con, "select 1"))
  stopifnot(grepl("busy", conditionMessage(e)))
  stopifnot(identical(sw_fetch(res, 10)$A, c("1", "2")), sw_has_completed(res))
  e <- fake_err(sw_send_query(f$con, "select 1; select 2"))
  stopifnot(grepl("one statement", conditionMessage(e)), identical(fake_sent(f), character(0)))
  # A statement with no rows: sw_fetch() gives NULL.
  fake_serve(f, fC("CREATE TABLE"), fZ())
  res <- sw_send_query(f$con, "create table t816 (a int)")
  stopifnot(is.null(sw_fetch(res)), sw_has_completed(res))
  cat("ok busy_and_one_statement\n")
})

# 12. (PR #836 review) The connection breaks during the drain of an early
#     clear: a reset, or a message that cannot be framed. The clear raises
#     (never a clean clear), the socket is closed, and no cancel goes.
for (how in c("reset", "garbage")) local({
  f <- fake_proc_start(sprintf('
    q <- read_query()
    send(fT("A"), rows_of(1, 2))
    Sys.sleep(0.5)
    if ("%s" == "reset") close(main) else { send(as.raw(1)); watch(10) }', how))
  res <- sw_send_query(f$con, "select a from t")
  invisible(sw_fetch(res, 1))
  e <- fake_err(sw_clear_result(res))
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "08006"),
            grepl("may still run the statement", conditionMessage(e)),
            grepl("rolls back an open transaction", conditionMessage(e)),
            isTRUE(f$con$closed), isTRUE(f$con$sock_closed))
  ev <- fake_proc_log(f)
  stopifnot(no_cancel(ev))
  cat("ok drain_break_raises_and_closes", how, "\n")
})

# 13. (PR #836 review) Ctrl-C during sw_fetch() is an early end: the driver
#     drains with NO cancel, then signals the interrupt again. The
#     connection stays usable.
local({
  f <- fake_proc_start('
    q <- read_query()
    send(fT("A"), rows_of(1, 2))
    Sys.sleep(2.5)
    send(rows_of(3, 50), fC("SELECT 50"), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("4"), fC("SELECT 1"), fZ())
    watch(10)')
  options(smartwire.drain_seconds = 5)
  res <- sw_send_query(f$con, "select a from t")
  invisible(sw_fetch(res, 2))
  system(sprintf("(sleep 1; kill -INT %d) >/dev/null 2>&1 &", Sys.getpid()))
  got <- tryCatch({ sw_fetch(res, 100); "no interrupt" }, interrupt = function(i) "interrupt")
  options(smartwire.drain_seconds = 2)
  stopifnot(identical(got, "interrupt"), !isTRUE(f$con$closed), is.null(f$con$stream))
  stopifnot(identical(sw_query(f$con, "select 4")$A, "4"))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(no_cancel(ev), identical(ev, c("query select 4", "eof", "done")))
  cat("ok interrupt_drains_without_cancel\n")
})

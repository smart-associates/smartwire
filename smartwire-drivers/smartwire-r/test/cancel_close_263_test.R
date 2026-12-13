# Regression test (#263): a quiet statement read as a closed connection, and
# a later close (sw_close() or garbage collection) closed the socket while the
# server still ran the statement. NPS 7.2 restarts in that case (#188).
#   1. A statement that sends nothing for longer than the socket timeout is
#      no failure: the driver waits while the socket is alive.
#   2. query_timeout: the driver sends the NPS cancel request (code 80877102
#      with the BackendKeyData), reads the answer to 'Z', and fails with
#      sqlstate 57014. The connection stays usable.
#   3. An interrupt (Ctrl-C) does the same.
#   4. sw_close() of a busy connection sends the cancel request BEFORE it
#      closes the socket, also when the stream position is lost.
#   5. Garbage collection of a busy connection does the same.
# The fake server is a child process (fake_nps_proc.R); its event log shows
# the order in which the cancel request and the close arrived.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))
source(file.path(here, "test/fake_nps_proc.R"), local = TRUE)  # it reads `here`
options(smartwire.cancel_seconds = 3, smartwire.drain_seconds = 4)

CANCEL <- "cancel 16 80877102 4711 -12345"

# 1. Quiet for 4 s with a 2 s socket timeout: the answer still arrives.
local({
  f <- fake_proc_start('
    q <- read_query(); log_event(paste("query", q))
    Sys.sleep(4)
    send(fT("A"), fD("7"), fC("SELECT"), fZ())
    watch()', sock_timeout = 2)
  df <- sw_query(f$con, "select 7 as a")
  stopifnot(identical(df$A, "7"), !isTRUE(f$con$closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c("query select 7 as a", "eof", "done")))
  cat("ok quiet_statement_is_not_a_closed_connection\n")
})

# 2. query_timeout: cancel, drain to 'Z', 57014; the connection stays usable.
local({
  f <- fake_proc_start('
    read_query()
    ev <- watch()
    if (startsWith(ev, "cancel")) send(fE("Query was cancelled."), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("2"), fC("SELECT"), fZ())
    watch()')
  f$con$query_timeout <- 1
  t0 <- Sys.time()
  e <- fake_err(sw_query(f$con, "select long"))
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "57014"),
            grepl("query_timeout", conditionMessage(e), fixed = TRUE),
            grepl("Query was cancelled.", conditionMessage(e), fixed = TRUE))
  stopifnot(!isTRUE(f$con$closed), !isTRUE(f$con$busy))
  stopifnot(identical(sw_query(f$con, "select 2 as a")$A, "2"))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "query select 2 as a", "eof", "done")))
  cat("ok query_timeout_cancels_and_drains\n")
})

# 3. An interrupt during the wait: cancel, drain, 57014, usable.
local({
  f <- fake_proc_start('
    read_query()
    ev <- watch()
    if (startsWith(ev, "cancel")) send(fE("Query was cancelled."), fZ())
    watch()')
  system(sprintf("(sleep 1; kill -INT %d) >/dev/null 2>&1 &", Sys.getpid()))
  e <- fake_err(sw_query(f$con, "select long"))
  stopifnot(identical(e$sqlstate, "57014"),
            grepl("interrupted", conditionMessage(e), fixed = TRUE))
  stopifnot(!isTRUE(f$con$closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "eof", "done")))
  cat("ok interrupt_cancels_and_drains\n")
})

# 4a. The answer stops in the middle of a message (the position is lost).
# (PR #1105, R-1) A pause there is no close: the driver waits while the
# socket is alive, here for longer than the 1 s socket timeout. The
# query_timeout then ends the call: the driver must cancel BEFORE it closes.
local({
  f <- fake_proc_start('
    read_query()
    send(charToRaw("T"), raw(4))           # a message cut after its marker
    watch()
    watch()
    watch()', sock_timeout = 1)
  f$con$query_timeout <- 2
  e <- fake_err(sw_query(f$con, "select long"))
  stopifnot(identical(e$sqlstate, "57014"),
            grepl("query_timeout", conditionMessage(e), fixed = TRUE),
            !grepl("closed mid-message", conditionMessage(e), fixed = TRUE),
            isTRUE(f$con$closed), !isTRUE(f$con$busy))
  # The connection records why it broke, and a later call says so.
  e2 <- fake_err(sw_query(f$con, "select 2"))
  stopifnot(grepl("connection is closed: ", conditionMessage(e2), fixed = TRUE))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  # The position is lost, so the driver waits to the drain deadline (the
  # cancel goes twice), never only for 1 s of silence (PR #297 review).
  stopifnot(identical(ev, c(CANCEL, CANCEL, "eof", "done")))
  cat("ok close_after_broken_answer_cancels_first\n")
})

# 4b. sw_close() of a busy connection whose stream is in step: cancel, drain
# to 'Z', then close.
local({
  f <- fake_proc_start('
    read_query()
    ev <- watch()
    if (startsWith(ev, "cancel")) { Sys.sleep(0.5); send(fE("Query was cancelled."), fZ()) }
    watch()')
  # The state that an interrupt during the cancel wait leaves behind.
  writeBin(c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
             charToRaw("select long"), as.raw(0)), f$con$s)
  flush(f$con$s)
  f$con$busy <- TRUE; f$con$framing_ok <- TRUE; f$con$closed <- TRUE
  sw_close(f$con)
  stopifnot(isTRUE(f$con$sock_closed))
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "eof", "done")))
  cat("ok close_of_busy_connection_cancels_and_drains\n")
})

# 5. Garbage collection of a busy connection: the finalizer cancels and
# drains before R closes the socket.
local({
  f <- fake_proc_start('
    read_query()
    ev <- watch()
    if (startsWith(ev, "cancel")) send(fE("Query was cancelled."), fZ())
    watch()')
  writeBin(c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
             charToRaw("select long"), as.raw(0)), f$con$s)
  flush(f$con$s)
  f$con$busy <- TRUE; f$con$framing_ok <- TRUE; f$con$closed <- TRUE
  reg.finalizer(f$con, .sw_finalize)       # as sw_connect() does
  f$con <- NULL
  invisible(gc()); invisible(gc())
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "eof", "done")))
  cat("ok gc_of_busy_connection_cancels_and_drains\n")
})

# ---- PR #297 review --------------------------------------------------------

# 6. The cancel request goes once more at half of drain_seconds: the server
# here answers only the second one. (#318) This guards the query_timeout path,
# which the PR #297 review did not change: it also passes on the code before
# the review. The review changes are guarded in cancel_notes_318_test.R and by
# tests 8 to 11.
local({
  f <- fake_proc_start('
    read_query()
    watch()
    ev <- watch()
    if (startsWith(ev, "cancel")) send(fE("Query was cancelled."), fZ())
    watch()')
  f$con$query_timeout <- 1
  e <- fake_err(sw_query(f$con, "select long"))
  stopifnot(identical(e$sqlstate, "57014"), !isTRUE(f$con$closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, CANCEL, "eof", "done")))
  cat("ok cancel_resent_at_half_of_drain\n")
})

# 7. The server never answers: the driver closes only at the drain deadline
# (never on silence), after two cancel requests. (#318) Like test 6, this
# guards the query_timeout path, which the review did not change. Test 10 is
# the one for the lost stream position.
local({
  f <- fake_proc_start('
    read_query()
    watch(); t0 <- Sys.time()
    watch()
    ev <- watch()
    log_event(sprintf("%s %.1f", ev, as.numeric(Sys.time() - t0, units = "secs")))')
  f$con$query_timeout <- 1
  e <- fake_err(sw_query(f$con, "select long"))
  stopifnot(identical(e$sqlstate, "57014"), isTRUE(f$con$closed),
            isTRUE(f$con$sock_closed))
  ev <- fake_proc_log(f)
  stopifnot(identical(ev[1:3], c(CANCEL, CANCEL, "eof")), startsWith(ev[4], "eof "))
  after <- as.numeric(sub("eof ", "", ev[4]))
  stopifnot(after >= getOption("smartwire.drain_seconds") - 0.5)
  cat(sprintf("ok drain_deadline_closes_after_%.1f_s\n", after))
})

# 8. A second interrupt during the drain does not cut it: the driver still
# reads to 'Z' (the second cancel goes out), and the call fails with 57014.
local({
  f <- fake_proc_start('
    read_query()
    watch()
    ev <- watch()
    if (startsWith(ev, "cancel")) { log_event("Z sent"); send(fE("Query was cancelled."), fZ()) }
    watch()')
  system(sprintf("(sleep 1; kill -INT %d; sleep 1; kill -INT %d) >/dev/null 2>&1 &",
                 Sys.getpid(), Sys.getpid()))
  e <- tryCatch(sw_query(f$con, "select long"), error = function(e) e,
                interrupt = function(i) "interrupt escaped")
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "57014"))
  stopifnot(!isTRUE(f$con$closed), !isTRUE(f$con$sock_closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, CANCEL, "Z sent", "eof", "done")))
  cat("ok second_interrupt_does_not_cut_the_drain\n")
})

# 9. An interrupt during sw_close() does not cut its drain either.
local({
  f <- fake_proc_start('
    read_query()
    ev <- watch()
    if (startsWith(ev, "cancel") && watch(1.5) == "timeout") {
      log_event("Z sent"); send(fE("Query was cancelled."), fZ())
    }
    watch()')
  writeBin(c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
             charToRaw("select long"), as.raw(0)), f$con$s)
  flush(f$con$s)
  f$con$busy <- TRUE; f$con$framing_ok <- TRUE; f$con$closed <- TRUE
  # Ctrl-C at 0.7 s; 'Z' comes at 1.5 s, before the second cancel at 2 s.
  system(sprintf("(sleep 0.7; kill -INT %d) >/dev/null 2>&1 &", Sys.getpid()))
  r <- tryCatch({ sw_close(f$con); "closed" }, interrupt = function(i) "interrupt after close")
  if (r == "closed") Sys.sleep(1.5)        # let a late interrupt arrive here, harmless
  stopifnot(isTRUE(f$con$sock_closed))
  ev <- fake_proc_log(f)
  # "timeout": the socket stayed open for the 1.5 s before 'Z'.
  stopifnot(identical(ev, c(CANCEL, "timeout", "Z sent", "eof", "done")))
  cat("ok interrupt_during_close_does_not_cut_the_drain\n")
})

# 10. The connection lost its stream position (the answer stops in the
# middle of a message, and the query_timeout ends the call), and the server
# stays silent: the driver closes only at the drain deadline, never after
# 1 s of silence. (PR #1105, R-1) The pause itself is no close.
local({
  f <- fake_proc_start('
    read_query()
    send(charToRaw("T"), raw(4))
    ev <- watch(); t0 <- Sys.time()
    watch()
    ev <- watch()
    log_event(sprintf("%s %.1f", ev, as.numeric(Sys.time() - t0, units = "secs")))', sock_timeout = 1)
  f$con$query_timeout <- 2
  e <- fake_err(sw_query(f$con, "select long"))
  stopifnot(identical(e$sqlstate, "57014"), isTRUE(f$con$closed))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev[1:3], c(CANCEL, CANCEL, "eof")))
  stopifnot(as.numeric(sub("eof ", "", ev[4])) >= getOption("smartwire.drain_seconds") - 0.5)
  cat("ok lost_position_closes_only_at_deadline\n")
})

# 11. With options(warn = 2), a failed cancel request still does not stop
# sw_close(): its warnings become messages, never errors.
local({
  op <- options(warn = 2); on.exit(options(op))
  con <- new.env(parent = emptyenv())
  srv <- NULL
  for (port in sample(20000:60000, 50)) {
    srv <- tryCatch(serverSocket(port), error = function(e) NULL)
    if (!is.null(srv)) break
  }
  s <- socketConnection("127.0.0.1", port, open = "r+b", blocking = TRUE, timeout = 1)
  ss <- socketAccept(srv, blocking = FALSE, open = "r+b", timeout = 5)
  close(srv)                             # the cancel connection is refused
  con$s <- s; con$host <- "127.0.0.1"; con$port <- port
  con$backend_pid <- 1L; con$backend_key <- 2L
  con$busy <- TRUE; con$framing_ok <- TRUE
  # (#1069) The answer is not complete (no 'Z'), so the close must cancel.
  # With the 'Z' received, the driver sends no cancel at all.
  writeBin(fC("SELECT"), ss); flush(ss)
  msgs <- character(0)
  r <- withCallingHandlers(tryCatch({ sw_close(con); "ok" }, error = function(e) conditionMessage(e)),
                           message = function(m) { msgs <<- c(msgs, conditionMessage(m))
                                                    invokeRestart("muffleMessage") })
  close(ss)
  stopifnot(identical(r, "ok"), isTRUE(con$sock_closed),
            any(grepl("cancel request failed", msgs, fixed = TRUE)))
  cat("ok warn2_does_not_stop_close\n")
})

# 12. The cancel request goes to the address that sw_connect() resolved.
local({
  stopifnot(identical(.sw_resolve("localhost"), "127.0.0.1"),
            identical(.sw_resolve("127.0.0.1"), "127.0.0.1"),
            identical(suppressWarnings(.sw_resolve("no.such.host.invalid")), "no.such.host.invalid"))
  con <- new.env(); con$host <- "nps.example"; con$addr <- "192.0.2.7"
  stopifnot(identical(.sw_cancel_target(con), "192.0.2.7"))
  con$addr <- NULL
  stopifnot(identical(.sw_cancel_target(con), "nps.example"))
  cat("ok cancel_goes_to_the_resolved_address\n")
})

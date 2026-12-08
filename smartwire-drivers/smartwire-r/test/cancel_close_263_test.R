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

# 4a. The answer breaks mid-message (the position is lost) and the call
# fails. sw_close() later must cancel BEFORE it closes.
local({
  f <- fake_proc_start('
    read_query()
    send(charToRaw("T"), raw(4))           # a message cut after its marker
    watch()
    watch()', sock_timeout = 1)
  e <- fake_err(sw_query(f$con, "select long"))
  stopifnot(isTRUE(f$con$closed), isTRUE(f$con$busy))
  # The connection records why it broke, and a later call says so.
  e2 <- fake_err(sw_query(f$con, "select 2"))
  stopifnot(grepl("connection is closed: ", conditionMessage(e2), fixed = TRUE),
            grepl("mid-message", conditionMessage(e2), fixed = TRUE))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(CANCEL, "eof", "done")))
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

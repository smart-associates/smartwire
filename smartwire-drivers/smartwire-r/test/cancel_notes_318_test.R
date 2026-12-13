# Regression test (#318): the notes of the PR #297 review of the R cancel and
# close path.
#   1. .sw_quiet_drain accepted any 9 bytes that look like ReadyForQuery plus
#      1 s of silence. Row data can look so. Now the look-alike counts only
#      when the server has acknowledged the cancel request (it closed the
#      cancel connection) BEFORE those bytes arrived.
#   2. .sw_drain / .sw_answer checked the deadline only between messages. A
#      message that stops in the middle held the driver for the socket timeout.
#   3. Each interrupt in .sw_cancel_hold restarted the whole cancel wait.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))
source(file.path(here, "test/fake_nps_proc.R"), local = TRUE)  # it reads `here`

CANCEL <- "cancel 16 80877102 4711 -12345"

# 1. The server never acknowledges the first cancel (it keeps that connection
# open) and sends a ReadyForQuery look-alike, then nothing. The driver must
# not end the drain on that silence: it waits for the deadline (8 s).
# (PR #1105, R-1) The answer stops in the middle of a message, and a pause
# there is no close: the query_timeout (1 s) ends the call, and the call
# cancels and drains before it closes.
local({
  op <- options(smartwire.cancel_seconds = 3, smartwire.drain_seconds = 8)
  on.exit(options(op))
  f <- fake_proc_start('
    read_query()
    send(charToRaw("T"), raw(4))
    cs <- socketAccept(srv, blocking = TRUE, open = "r+b", timeout = 10)
    readBin(cs, "raw", 16L); log_event("cancel held")
    send(charToRaw("Z"), raw(8))
    watch(); watch()
    close(cs)', sock_timeout = 1)
  f$con$query_timeout <- 1
  t0 <- Sys.time()
  e <- suppressWarnings(fake_err(sw_query(f$con, "select long")))
  suppressWarnings(sw_close(f$con))
  took <- as.numeric(Sys.time() - t0, units = "secs")
  stopifnot(identical(e$sqlstate, "57014"), isTRUE(f$con$sock_closed))
  # The drain deadline of 8 s began before the 3 s cancel wait: about 1 + 8 s
  # in all. Without the guard, the 1 s of silence after the look-alike ends
  # the drain: about 1 + 3 + 1 s. 8 s splits the two with a margin.
  stopifnot(took >= 8)
  cat(sprintf("ok look_alike_ready_for_query_needs_an_acknowledged_cancel (%.1f s)\n", took))
})

# 2. A message that stops in the middle: the driver ends the drain at the
# deadline (4 s), not after the 10 s socket timeout.
local({
  op <- options(smartwire.cancel_seconds = 3, smartwire.drain_seconds = 4)
  on.exit(options(op))
  f <- fake_proc_start('
    read_query()
    watch()
    send(charToRaw("D"), raw(4), .pack_i32(100L), raw(5))
    watch(); watch()', sock_timeout = 10)
  f$con$query_timeout <- 1
  t0 <- Sys.time()
  e <- fake_err(sw_query(f$con, "select long"))
  took <- as.numeric(Sys.time() - t0, units = "secs")
  stopifnot(inherits(e, "smartwire_error"), isTRUE(f$con$closed))
  stopifnot(took < 8)                  # 1 s query_timeout + 4 s drain, not + 10 s
  cat(sprintf("ok drain_deadline_holds_inside_one_message (%.1f s)\n", took))
})

# 3. Repeated Ctrl-C does not restart the cancel wait: the hold ends at
# cancel_seconds (3 s) from its start. The listener never closes the cancel
# connection.
local({
  op <- options(smartwire.cancel_seconds = 3)
  on.exit(options(op))
  srv <- NULL
  for (port in sample(20000:60000, 50)) {
    srv <- tryCatch(serverSocket(port), error = function(e) NULL)
    if (!is.null(srv)) break
  }
  con <- new.env(parent = emptyenv())
  con$host <- "127.0.0.1"; con$port <- port; con$backend_pid <- 1L; con$backend_key <- 2L
  system(sprintf("for i in 1 2 3 4 5 6 7 8; do sleep 0.7; kill -INT %d; done >/dev/null 2>&1 &",
                 Sys.getpid()))
  t0 <- Sys.time()
  r <- suppressWarnings(.sw_cancel_hold(con))
  took <- as.numeric(Sys.time() - t0, units = "secs")
  # let the late interrupts arrive here, harmless
  while (as.numeric(Sys.time() - t0, units = "secs") < 7)
    tryCatch(Sys.sleep(0.5), interrupt = function(i) NULL)
  close(srv)
  stopifnot(identical(r, FALSE), took < 4.5)
  cat(sprintf("ok interrupts_do_not_restart_the_cancel_wait (%.1f s)\n", took))
})
cat("[OK] cancel_notes_318_test\n")

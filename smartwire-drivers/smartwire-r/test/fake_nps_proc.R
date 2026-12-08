# Test helper (#263): a scripted fake NPS in a CHILD Rscript process. The
# in-process fake (fake_nps.R) cannot answer while the driver waits, so it
# cannot stay quiet for a time, nor take a cancel request. This one can.
#
# The child script runs with these names:
#   main             the accepted query connection
#   send(...)        write answer frames (fC(), fZ(), ... from fake_nps.R)
#   read_query()     the SQL text of the next 'P' message, or NA at end of file
#   watch(secs)      wait for the next event on the query connection or the
#                    listen socket, log it and return it: "cancel <len> <code>
#                    <pid> <key>" (a cancel request, read and closed), "eof",
#                    "data" or "timeout"
#   log_event(text)  add a line to the event log
# The parent reads the log with fake_proc_log(). Events are in the order in
# which the child saw them, so a test can assert "cancel before eof".

fake_proc_start <- function(script, sock_timeout = 3, pid = 4711L, key = -12345L) {
  here_dir <- normalizePath(here)
  dir <- tempfile("swfake"); dir.create(dir)
  portf <- file.path(dir, "port"); logf <- file.path(dir, "log")
  child <- file.path(dir, "child.R")
  writeLines(c(
    sprintf('source("%s")', file.path(here_dir, "R/smartwire.R")),
    sprintf('source("%s")', file.path(here_dir, "test/fake_nps.R")),
    sprintf('LOGF <- "%s"', logf),
    'log_event <- function(x) cat(x, "\\n", file = LOGF, append = TRUE, sep = "")',
    'srv <- NULL',
    'for (port in sample(20000:60000, 50)) {',
    '  srv <- tryCatch(serverSocket(port), error = function(e) NULL)',
    '  if (!is.null(srv)) break',
    '}',
    sprintf('writeLines(as.character(port), "%s.tmp"); file.rename("%s.tmp", "%s")',
            portf, portf, portf),
    'main <- socketAccept(srv, blocking = TRUE, open = "r+b", timeout = 30)',
    'send <- function(...) { writeBin(c(...), main); flush(main) }',
    'read_query <- function() {',
    '  h <- readBin(main, "raw", 5L)',
    '  if (length(h) < 5L) return(NA_character_)',
    '  b <- raw(0)',
    '  repeat { x <- readBin(main, "raw", 1L); if (!length(x) || x == 0) break; b <- c(b, x) }',
    '  rawToChar(b)',
    '}',
    'watch <- function(secs = 30) {',
    '  end <- Sys.time() + secs',
    '  repeat {',
    '    if (Sys.time() > end) { log_event("timeout"); return("timeout") }',
    '    ready <- socketSelect(list(main, srv), timeout = 0.2)',
    '    if (ready[2]) {',
    '      cs <- socketAccept(srv, blocking = TRUE, open = "r+b", timeout = 5)',
    '      b <- readBin(cs, "raw", 16L)',
    '      close(cs)',
    '      ev <- paste("cancel", .unpack_i32(b[1:4]), .unpack_i32(b[5:8]),',
    '                  .unpack_i32(b[9:12]), .unpack_i32(b[13:16]))',
    '      log_event(ev); return(ev)',
    '    }',
    '    if (ready[1]) {',
    '      ev <- if (length(readBin(main, "raw", 1L))) "data" else "eof"',
    '      log_event(ev); return(ev)',
    '    }',
    '  }',
    '}',
    'tryCatch({',
    script,
    '}, error = function(e) log_event(paste("child error:", conditionMessage(e))))',
    'log_event("done")'), child)
  system2(file.path(R.home("bin"), "Rscript"), c("--vanilla", child),
          wait = FALSE, stdout = FALSE, stderr = FALSE)
  end <- Sys.time() + 30
  while (!file.exists(portf)) {
    if (Sys.time() > end) stop("the fake NPS child did not start")
    Sys.sleep(0.05)
  }
  port <- as.integer(readLines(portf))
  s <- socketConnection("127.0.0.1", port, open = "r+b", blocking = TRUE,
                        timeout = sock_timeout)
  con <- new.env(parent = emptyenv())
  con$s <- s; con$closed <- FALSE; con$local_data_dir <- NULL
  con$ext_refused <- NULL; con$update_count <- -1L
  con$in_tx <- FALSE; con$tx_failed <- FALSE
  con$host <- "127.0.0.1"; con$port <- port
  con$backend_pid <- pid; con$backend_key <- key
  list(con = con, logf = logf)
}

# The event lines of the child. With until, wait (at most secs) until that
# line is in the log.
fake_proc_log <- function(f, until = "done", secs = 30) {
  end <- Sys.time() + secs
  repeat {
    ev <- if (file.exists(f$logf)) readLines(f$logf, warn = FALSE) else character(0)
    if (is.null(until) || until %in% ev || Sys.time() > end) return(ev)
    Sys.sleep(0.05)
  }
}

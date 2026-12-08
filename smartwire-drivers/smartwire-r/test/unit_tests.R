# Offline unit tests: hash vectors (RFC 1321 / FIPS 180-4), base64
# (RFC 4648), Julian dates, decimal formatting, int64 rendering.
# run from the repo root or test/: locate R/smartwire.R either way
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
hex <- function(r) paste(sprintf("%02x", as.integer(r)), collapse = "")
stopifnot(hex(.md5(raw(0))) == "d41d8cd98f00b204e9800998ecf8427e")
stopifnot(hex(.md5(charToRaw("abc"))) == "900150983cd24fb0d6963f7d28e17f72")
stopifnot(hex(.sha256(raw(0))) ==
  "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
stopifnot(hex(.sha256(charToRaw("abc"))) ==
  "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
stopifnot(.base64(charToRaw("foobar")) == "Zm9vYmFy")
stopifnot(.base64(charToRaw("f")) == "Zg==")
stopifnot(all(.j2date(.date2j(2026, 7, 22)) == c(2026, 7, 22)))
stopifnot(.fmt_decimal("314", 2, FALSE) == "3.14")
stopifnot(.fmt_decimal("5", 3, FALSE) == "0.005")
# int64 exact rendering: 9000000000 little-endian
b <- as.raw(c(0x00, 0x1a, 0x71, 0x18, 0x02, 0, 0, 0))
stopifnot(.le64_str(b, 0L) == "9000000000")
# Regression test (#29): a load from a missing client file. The server sends
# 'l'; the client answers the version exchange. A file that cannot be opened
# must be answered with EXTAB_SOCK_ERROR (int32 2) + message + object (each an
# int16 length and the bytes), never left unanswered (the server then waits for
# ever) and never DONE (reads as an empty file). The server then ends the
# session: the connection must be marked closed and the next call must fail at
# once. Real loopback socket; the server side plays the bytes seen live.
local({
  missing <- sprintf("/tmp/sw29_missing_%d.dat", Sys.getpid())
  srv <- NULL                # serverSocket() cannot pick a port: probe for a free one
  for (port in sample(20000:60000, 50)) {
    srv <- tryCatch(serverSocket(port), error = function(e) NULL)
    if (!is.null(srv)) break
  }
  stopifnot(!is.null(srv))
  cs <- socketConnection("127.0.0.1", port, open = "r+b", blocking = TRUE, timeout = 10)
  ss <- socketAccept(srv, blocking = TRUE, open = "r+b", timeout = 10)
  con <- new.env(parent = emptyenv())
  con$s <- cs; con$closed <- FALSE; con$local_data_dir <- NULL; con$ext_refused <- NULL
  # the server's side of the exchange, then its own reply and end of session
  writeBin(c(raw(4), charToRaw(missing), as.raw(0), .pack_i32(1L), .pack_i32(0L),
             .pack_i32(8192L)), ss); flush(ss)
  rbody <- c(charToRaw("ERROR: Transaction rolled back by client"), as.raw(0))
  reply <- c(charToRaw("E"), raw(4), .pack_i32(length(rbody)), rbody)
  # the client must write: [int32 1], then int32 2 + two int16-length strings
  # the reply is queued before the call; the client reads it after its frame
  writeBin(reply, ss); flush(ss)
  caught <- tryCatch(.ext_load_file(con), error = function(e) e)
  got <- readBin(ss, "raw", 4 + 4 + 2 + 2 + 2 + 2 + 4096, size = 1L)
  stopifnot(inherits(caught, "error"))
  m <- conditionMessage(caught)
  stopifnot(grepl("external table load failed", m, fixed = TRUE))
  stopifnot(grepl("No such file or directory", m, fixed = TRUE))
  stopifnot(grepl("Transaction rolled back by client", m, fixed = TRUE))
  stopifnot(isTRUE(con$closed))
  stopifnot(all(got[1:4] == .pack_i32(1L)))                 # client version
  stopifnot(all(got[5:8] == .pack_i32(2L)))                 # EXTAB_SOCK_ERROR, not DONE (3)
  mlen <- as.integer(got[9]) * 256L + as.integer(got[10])
  emsg <- rawToChar(got[11:(10L + mlen)])
  stopifnot(grepl("No such file or directory", emsg, fixed = TRUE))
  p <- 11L + mlen
  olen <- as.integer(got[p]) * 256L + as.integer(got[p + 1L])
  stopifnot(rawToChar(got[(p + 2L):(p + 1L + olen)]) == missing)
  stopifnot(length(got) == p + 1L + olen)                   # no stray bytes
  nxt <- tryCatch(sw_query(con, "SELECT 1"), error = function(e) e)
  stopifnot(inherits(nxt, "error"), grepl("connection is closed", conditionMessage(nxt), fixed = TRUE))
  close(ss); close(srv)
  cat("ok load_missing_file_sends_extab_error_and_closes:", m, "\n")
})
# Regression test (#46): a numeric parameter must render as one isolated
# token. A bare negative number after a '-' in the template ("100-?" with -1)
# formed a '--' comment and dropped the rest of the statement. The test stubs
# sw_query to capture the rendered SQL, so no connection is needed.
local({
  stopifnot(.sw_literal(-1) == " -1", .sw_literal(5L) == " 5",
            .sw_literal(1.5) == " 1.5", .sw_literal(1e10) == " 10000000000")
  stopifnot(.sw_literal(NA) == "NULL", .sw_literal(TRUE) == "true",
            .sw_literal("o'brien") == "'o''brien'")
  rendered <- NULL
  real <- sw_query
  sw_query <<- function(con, sql) rendered <<- sql
  on.exit(sw_query <<- real)
  sw_query_params(NULL, "SELECT * FROM a WHERE b > 100-? AND owner_id = ?", list(-1, "alice"))
  stopifnot(identical(rendered, "SELECT * FROM a WHERE b > 100- -1 AND owner_id = 'alice'"))
  stopifnot(!grepl("--", rendered, fixed = TRUE))
  cat("ok numeric_literals_have_a_leading_space:", rendered, "\n")
})
# Regression test (#44): the server picks the external-table block size. 0 or a
# negative value never reaches EOF (a zero-length read is never "short"), so
# the load loop spun for ever. 0, negative and over-16-MiB values must be
# answered with EXTAB_SOCK_ERROR (int32 2) and no file data; a control run with
# 4096 must still send DATA then DONE. A 15 s alarm-style guard: the call runs
# under setTimeLimit, so a spin fails the test instead of hanging it.
local({
  file <- sprintf("/tmp/sw44_%d.dat", Sys.getpid())
  writeBin(charToRaw("dummy-data"), file)
  on.exit(unlink(file))
  run_load <- function(bs) {
    srv <- NULL
    for (port in sample(20000:60000, 50)) {
      srv <- tryCatch(serverSocket(port), error = function(e) NULL)
      if (!is.null(srv)) break
    }
    stopifnot(!is.null(srv))
    cs <- socketConnection("127.0.0.1", port, open = "r+b", blocking = TRUE, timeout = 10)
    ss <- socketAccept(srv, blocking = TRUE, open = "r+b", timeout = 10)
    con <- new.env(parent = emptyenv())
    con$s <- cs; con$closed <- FALSE; con$local_data_dir <- NULL; con$ext_refused <- NULL
    writeBin(c(raw(4), charToRaw(file), as.raw(0), .pack_i32(1L), .pack_i32(0L),
               .pack_i32(bs)), ss); flush(ss)
    rbody <- c(charToRaw("ERROR: rolled back"), as.raw(0))
    writeBin(c(charToRaw("E"), raw(4), .pack_i32(length(rbody)), rbody), ss); flush(ss)
    setTimeLimit(elapsed = 15, transient = TRUE)
    caught <- tryCatch(.ext_load_file(con), error = function(e) e)
    setTimeLimit(elapsed = Inf)
    got <- readBin(ss, "raw", 4 + 4 + 2 + 2 + 2 + 2 + 4096, size = 1L)
    close(ss); close(srv)
    list(caught = caught, got = got, con = con)
  }
  # R's .pack_i32 takes an unsigned view, so -1 is sent as 0xFFFFFFFF
  for (bs in c(0, -1, 16 * 1024 * 1024 + 1)) {
    r <- run_load(bs)
    stopifnot(inherits(r$caught, "error"),
              grepl("invalid block size", conditionMessage(r$caught), fixed = TRUE))
    stopifnot(all(r$got[1:4] == .pack_i32(1L)), all(r$got[5:8] == .pack_i32(2L)))
    stopifnot(!grepl("dummy-data", rawToChar(r$got[r$got != 0]), fixed = TRUE))
    stopifnot(isTRUE(r$con$closed))
    cat("ok block_size", bs, "refused\n")
  }
  r <- run_load(4096L)
  stopifnot(!inherits(r$caught, "error"))
  stopifnot(all(r$got[5:8] == .pack_i32(1L)), all(r$got[9:12] == .pack_i32(10L)),
            rawToChar(r$got[13:22]) == "dummy-data", all(r$got[23:26] == .pack_i32(3L)))
  cat("ok control block_size 4096 sends data\n")
})
# ---- Regression test #80: placeholder scanner -------------------------------
local({
  pay <- "' OR 1=1 --"; safe <- "''' OR 1=1 --'"
  chop <- function(q) substr(q, 1L, nchar(q) - 1L)
  for (q in c("SELECT * FROM t -- don't\nWHERE status <> 'pending?' AND owner = ?",
              "SELECT /* it's */ * FROM t WHERE a = '?' AND b = ?",
              "SELECT * FROM t WHERE \"o'brien\" = 1 AND c = '?' AND d = ?"))
    stopifnot(.sw_render_params(q, list(pay)) == paste0(chop(q), safe))
  stopifnot(.sw_render_params("SELECT 1 -- what?\nWHERE a = ?", list(7)) ==
              "SELECT 1 -- what?\nWHERE a =  7")
  q <- "SELECT 'it''s ?', \"a\"\"?\", /**/ 'x' FROM t WHERE a = ?"
  stopifnot(.sw_render_params(q, list(7)) == paste0(chop(q), " 7"))
  stopifnot(.sw_render_params("SELECT a - ? FROM t WHERE b = ?", list(1, "x")) ==
              "SELECT a -  1 FROM t WHERE b = 'x'")
  stopifnot(.sw_render_params("SELECT 1", list()) == "SELECT 1")
  for (bad in c("SELECT 'abc WHERE a = ?", "SELECT \"abc WHERE a = ?",
                "SELECT /* abc WHERE a = ?", "SELECT /* /* */ ? */ WHERE a = ?", "SELECT /*/"))
    stopifnot(inherits(try(.sw_render_params(bad, list(1)), silent = TRUE), "try-error"))
  cat("ok placeholder scanner #80\n")
})
# Regression test (#93): NaN and infinity are refused, not rendered as the
# identifiers NaN / Inf. NA (not NaN) is still NULL.
local({
  for (v in list(NaN, Inf, -Inf)) {
    e <- tryCatch(.sw_literal(v), error = function(e) e)
    stopifnot(inherits(e, "error"), grepl("NaN and infinity", conditionMessage(e), fixed = TRUE))
  }
  stopifnot(.sw_literal(NA_real_) == "NULL", .sw_literal(NA) == "NULL", .sw_literal(12.5) == " 12.5")
  cat("ok non-finite literals refused #93\n")
})
# Regression test (#95): the NUL-terminated load and log names and the log
# directory length are capped at 65536. A peer that never sends the NUL is
# refused and the connection closed; a 1 MiB stream must take linear time.
local({
  mk <- function(bytes) {
    srv <- NULL
    for (port in sample(20000:60000, 50)) {
      srv <- tryCatch(serverSocket(port), error = function(e) NULL)
      if (!is.null(srv)) break
    }
    cs <- socketConnection("127.0.0.1", port, open = "r+b", blocking = TRUE, timeout = 10)
    ss <- socketAccept(srv, blocking = TRUE, open = "r+b", timeout = 10)
    con <- new.env(parent = emptyenv())
    con$s <- cs; con$closed <- FALSE; con$local_data_dir <- NULL; con$ext_refused <- NULL
    writeBin(bytes, ss); flush(ss)
    list(con = con, ss = ss, srv = srv)
  }
  long <- rep(as.raw(0x41), 70000L)
  for (case in list(list(".ext_load_file", c(raw(4), long), "load file name longer than 65536"),
                    list(".ext_receive_log", c(.pack_i32(2L), charToRaw("/"), as.raw(0), long),
                         "log file name longer than 65536"),
                    list(".ext_receive_log", c(.pack_i32(70000L)), "log directory length 70000 out of range"),
                    list(".ext_receive_log", c(as.raw(c(0xff, 0xff, 0xff, 0xff))), "log directory length"))) {
    s <- mk(case[[2]])
    t0 <- Sys.time()
    e <- tryCatch(get(case[[1]])(s$con), error = function(e) e)
    el <- as.numeric(Sys.time() - t0, units = "secs")
    try(close(s$ss), silent = TRUE); try(close(s$srv), silent = TRUE)
    stopifnot(inherits(e, "error"), grepl(case[[3]], conditionMessage(e), fixed = TRUE),
              isTRUE(s$con$closed), el < 10)
  }
  s <- mk(c(charToRaw("short.dat"), as.raw(0)))
  stopifnot(rawToChar(.sw_read_cstr(s$con, "x")) == "short.dat")
  close(s$ss); close(s$srv); close(s$con$s)
  cat("ok external-table names capped #95\n")
})
# (#237, #238) The fake-appliance tests are in their own files. The CI step
# that runs this file does not name them, so this file runs them.
for (t in c("empty_sql_237_test.R", "tx_state_237_test.R", "multi_stmt_237_test.R",
           "error_class_237_test.R", "connect_238_test.R",
           "cancel_close_263_test.R", "commit_outcome_255_test.R",
           "commit_ignored_282_test.R", "exttab_frame_263_test.R",
           "rows_scale_263_test.R"))
  source(file.path(dirname(src_path), "..", "test", t), local = new.env())
cat("[OK] unit tests\n")

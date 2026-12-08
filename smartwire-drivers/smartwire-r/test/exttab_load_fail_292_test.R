# Regression test (#292, R part): a failed local-file load answers with the
# fixed 12-byte EXTAB_ERROR frame, reads on with the normal framing and keeps
# the connection. Live NPS 11.2 (raw capture in issue #292): any frame longer
# than 12 bytes makes the server read byte 13 as a new command and close.
#   1. Missing file: the child reads EXACTLY 12 bytes, checks them, then plays
#      'x', 'e', 'E' and 'Z'. The same session runs the next statement; the
#      child fails if a stray byte arrives before it. The error holds the
#      local reason and the server text; the next call carries no old reason.
#   2. The server stays quiet after the frame: cancel at half of the drain
#      deadline, again at the full deadline, then the close (the #188 order).
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))
source(file.path(here, "test/fake_nps_proc.R"), local = TRUE)  # it reads `here`
options(smartwire.cancel_seconds = 3, smartwire.drain_seconds = 4)

CANCEL <- "cancel 16 80877102 4711 -12345"
FRAME <- "000000020002455200024f52"           # status 2, "ER", "OR"
logdir <- tempfile("r292log"); dir.create(logdir)
missing <- file.path(logdir, "r292_nosuchfile.txt")
# The server's load request: 'l', marker, pad, file name, host version,
# (the client writes its version), format, block size.
LOAD <- paste0('c(charToRaw("l"), raw(4), raw(4), charToRaw("', missing, '"), as.raw(0),
  .pack_i32(1L), .pack_i32(0L), .pack_i32(4096L))')
LOGX <- paste0('c(charToRaw("e"), raw(4), .pack_i32(nchar("', logdir, '")), charToRaw("', logdir,
               '"), charToRaw("r292"), as.raw(0), .pack_i32(1L), .pack_i32(0L))')

# 1. The frame is 12 bytes; the session goes on.
local({
  f <- fake_proc_start(paste0('
    read_query()
    send(', LOAD, ')
    v <- readBin(main, "raw", 4L)
    fr <- readBin(main, "raw", 12L)
    log_event(paste0("frame ", paste(as.character(fr), collapse = "")))
    send(charToRaw("x"), raw(4), raw(4), ', LOGX, ', fE("Transaction rolled back by client"), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("2"), fC("SELECT"), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fE("plain failure"), fZ())
    watch()'))
  e <- fake_err(sw_query(f$con, "insert into t select * from external 'x' using (remotesource 'odbc')"))
  stopifnot(inherits(e, "smartwire_error"),
            grepl("external table load failed", conditionMessage(e), fixed = TRUE),
            grepl("No such file or directory", conditionMessage(e), fixed = TRUE),
            grepl("Transaction rolled back by client", conditionMessage(e), fixed = TRUE))
  stopifnot(!isTRUE(f$con$closed), !isTRUE(f$con$busy))
  stopifnot(identical(sw_query(f$con, "select 2 as a")$A, "2"))
  e2 <- fake_err(sw_query(f$con, "select bad"))
  stopifnot(grepl("plain failure", conditionMessage(e2), fixed = TRUE),
            !grepl("external table load failed", conditionMessage(e2), fixed = TRUE),
            !grepl("No such file", conditionMessage(e2), fixed = TRUE))
  sw_close(f$con)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(paste("frame", FRAME), "query select 2 as a", "query select bad",
                            "eof", "done")))
  cat("ok failed_load_sends_12_bytes_and_keeps_the_session\n")
})

# 2. A quiet server: cancel at half, cancel at the full deadline, then close.
local({
  f <- fake_proc_start(paste0('
    read_query()
    send(', LOAD, ')
    v <- readBin(main, "raw", 4L)
    fr <- readBin(main, "raw", 12L)
    log_event(paste0("frame ", paste(as.character(fr), collapse = "")))
    watch(); watch(); watch()'))
  t0 <- Sys.time()
  e <- fake_err(sw_query(f$con, "insert into t select * from external 'x' using (remotesource 'odbc')"))
  took <- as.numeric(Sys.time() - t0, units = "secs")
  stopifnot(inherits(e, "smartwire_error"),
            grepl("external table load failed", conditionMessage(e), fixed = TRUE),
            grepl("No such file or directory", conditionMessage(e), fixed = TRUE),
            isTRUE(f$con$closed), took >= 3.5, took < 9)
  ev <- fake_proc_log(f)
  stopifnot(identical(ev, c(paste("frame", FRAME), CANCEL, CANCEL, "eof", "done")))
  cat("ok failed_load_guard_cancels_twice_then_closes\n")
})
# 3. local_data_dir set: the load file AND the log file are outside the root.
# Both are refused; the error still holds the load reason and the server text
# (the log-file refusal must not hide them).
local({
  root <- tempfile("r292root"); dir.create(root)
  f <- fake_proc_start(paste0('
    read_query()
    send(', LOAD, ')
    v <- readBin(main, "raw", 4L)
    fr <- readBin(main, "raw", 12L)
    send(charToRaw("x"), raw(4), raw(4), ', LOGX, ', fE("Transaction rolled back by client"), fZ())
    q <- read_query(); log_event(paste("query", q))
    send(fT("A"), fD("3"), fC("SELECT"), fZ())
    watch()'))
  f$con$local_data_dir <- root
  e <- fake_err(sw_query(f$con, "insert into t select * from external 'x' using (remotesource 'odbc')"))
  stopifnot(grepl("external table load failed", conditionMessage(e), fixed = TRUE),
            grepl("outside the configured local_data_dir", conditionMessage(e), fixed = TRUE),
            grepl("Transaction rolled back by client", conditionMessage(e), fixed = TRUE),
            !isTRUE(f$con$closed), is.null(f$con$ext_refused))
  stopifnot(identical(sw_query(f$con, "select 3 as a")$A, "3"))
  sw_close(f$con)
  cat("ok refused_load_error_keeps_the_server_text\n")
})
unlink(logdir, recursive = TRUE)
cat("[OK] exttab_load_fail_292_test\n")

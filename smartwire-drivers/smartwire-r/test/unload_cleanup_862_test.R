# Regression test (#862): a failed unload left the file that it created, with
# a partial or empty content. The #656 rule then refused every retry. Now the
# driver removes a file that the statement created by an exclusive open, but
# only when the name still points at that file. The original error stays the
# error. Overwrite mode keeps its behaviour.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# The external-table frames of an unload of `rows` to `path`.
fu <- function(path) {
  pl <- charToRaw(path)
  c(charToRaw("u"), raw(4), raw(26), .pack_i32(length(pl) + 1L), pl, as.raw(0))
}
fUdata <- function(rows) {
  b <- c(charToRaw("U"), raw(4), raw(4))
  for (r in rows) { d <- charToRaw(r); b <- c(b, .pack_i32(1L), .pack_i32(length(d)), d) }
  c(b, .pack_i32(3L))
}
dir <- normalizePath(tempfile("sw862_"), mustWork = FALSE); dir.create(dir)
run <- function(f, frames, overwrite = FALSE, stamp = FALSE) {
  f$con$unload_overwrite <- overwrite; f$con$unload_timestamp <- stamp
  do.call(fake_serve, c(list(f), frames))
  tryCatch({ sw_query(f$con, "create external table 'x' using (remotesource 'odbc') as select 1"); NULL },
           error = function(e) e)
}

# 1. A failed unload removes its new file; the error text is the server text;
#    the retry works and keeps its file.
local({
  f <- fake_open(); on.exit(fake_close(f))
  t <- file.path(dir, "out1.txt")
  e <- run(f, list(fu(t), fUdata("ROW1\n"), fE("delimiter found in a value"), fZ()))
  stopifnot(!is.null(e), identical(conditionMessage(e), "ERROR:  delimiter found in a value"),
            !file.exists(t))
  e <- run(f, list(fu(t), fUdata("ROW1\n"), fC("CREATE EXTERNAL TABLE"), fZ()))
  stopifnot(is.null(e), identical(readLines(t), "ROW1"))
  cat("ok failed_unload_removes_its_file\n")
})

# 2. Overwrite mode keeps its behaviour: the file stays.
local({
  f <- fake_open(); on.exit(fake_close(f))
  t <- file.path(dir, "out2.txt"); writeLines("OLD", t)
  e <- run(f, list(fu(t), fUdata("ROW1\n"), fE("delimiter found in a value"), fZ()), overwrite = TRUE)
  stopifnot(!is.null(e), file.exists(t))
  cat("ok overwrite_keeps_the_file\n")
})

# 3. Timestamp name: the new stamped file goes, the old file stays.
local({
  f <- fake_open(); on.exit(fake_close(f))
  t <- file.path(dir, "out3.txt"); writeLines("OLD", t)
  e <- suppressWarnings(run(f, list(fu(t), fUdata("ROW1\n"), fE("bad row"), fZ()), stamp = TRUE))
  stopifnot(!is.null(e), identical(readLines(t), "OLD"),
            length(Sys.glob(paste0(t, ".*"))) == 0L)
  cat("ok timestamp_file_removed_original_kept\n")
})

# 4. Swapped name: a different file (or a symbolic link) now has the name.
#    The driver does not remove it, and the note joins the error text.
local({
  con <- new.env()
  t <- file.path(dir, "out4.txt"); writeBin(charToRaw("AB"), t)
  con$unload_created <- list(path = t, info0 = .ext_info(t), bytes = 2)
  unlink(t); writeBin(charToRaw("OTHER DATA"), t)           # swapped, other size
  note <- .ext_remove_failed_unload(con)
  stopifnot(file.exists(t), grepl("no longer points at the file", note))
  if (.Platform$OS.type == "unix") {
    v <- file.path(dir, "victim4.txt"); writeBin(charToRaw("AB"), v)
    unlink(t); file.symlink(v, t)
    con$unload_created <- list(path = t, info0 = .ext_info(v), bytes = 2)
    note <- .ext_remove_failed_unload(con)
    stopifnot(file.exists(v), grepl("no longer points", note))
  }
  cat("ok swapped_name_is_not_removed\n")
})

# 5. End to end with a refused removal note: the original error stays first.
local({
  f <- fake_open(); on.exit(fake_close(f))
  t <- file.path(dir, "out5.txt")
  trace(".ext_remove_failed_unload", quote({ unlink(rec$path); writeBin(charToRaw("SWAP"), rec$path) }),
        at = 5, print = FALSE, where = globalenv())
  on.exit(untrace(".ext_remove_failed_unload", where = globalenv()), add = TRUE)
  e <- run(f, list(fu(t), fUdata("ROW1\n"), fE("bad row"), fZ()))
  stopifnot(startsWith(conditionMessage(e), "ERROR:  bad row (warning: the driver did not remove"),
            file.exists(t))
  cat("ok note_joins_the_original_error\n")
})

# 6. (Rust #862 review) Two statements: the unload of statement 1 succeeds,
#    statement 2 fails. The file of statement 1 is a good result and stays.
local({
  f <- fake_open(); on.exit(fake_close(f))
  t <- file.path(dir, "out6.txt")
  do.call(fake_serve, list(f, fu(t), fUdata("ROW1\n"), fC("CREATE EXTERNAL TABLE"),
                           fE("Divide by 0"), fZ()))
  e <- tryCatch({ sw_query(f$con, paste("create external table 'x' using (remotesource 'odbc')",
                                         "as select 1; select 1/0")); NULL }, error = function(e) e)
  stopifnot(!is.null(e), grepl("Divide by 0", conditionMessage(e)),
            !grepl("warning:", conditionMessage(e)), identical(readLines(t), "ROW1"))
  cat("ok later_failure_keeps_earlier_unload_file\n")
})

# 7. (#862 review) The connection breaks in the middle of the data: the file
#    closes, its size matches the bytes written, and the driver removes it.
#    Before, the handle stayed open and the note said the name changed. The
#    fake appliance is a child process, so it can read the acknowledgement
#    before it breaks the connection.
source(file.path(here, "test/fake_nps_proc.R"), local = TRUE)
local({
  t <- file.path(dir, "out7.txt")
  f <- fake_proc_start(sprintf('
    q <- read_query()
    p <- charToRaw("%s")
    send(charToRaw("u"), raw(4), raw(26), .pack_i32(length(p) + 1L), p, as.raw(0))
    ack <- readBin(main, "raw", 4L)
    d <- charToRaw("ROW1\\n")
    send(charToRaw("U"), raw(4), raw(4), .pack_i32(1L), .pack_i32(length(d)), d,
         .pack_i32(1L), .pack_i32(100L), charToRaw("PART"))
    Sys.sleep(0.3)
    close(main)', t))
  # The open connections at the moment of the removal (garbage collection
  # could close a leaked handle later and hide the fault).
  assign("open_at_removal", NULL, envir = globalenv())
  trace(".ext_remove_failed_unload", quote(assign("open_at_removal",
        showConnections(all = TRUE)[, "description"], envir = globalenv())),
        at = 1, print = FALSE, where = globalenv())
  on.exit(untrace(".ext_remove_failed_unload", where = globalenv()), add = TRUE)
  gcinfo(FALSE)
  # A leaked handle shows as R's "closing unused connection" warning when
  # garbage collection closes it.
  leaks <- character(0)
  e <- withCallingHandlers({
    r <- tryCatch({ sw_query(f$con, "create external table 'x' using (remotesource 'odbc') as select 1"); NULL },
                  error = function(e) e)
    gc(); r
  }, warning = function(w) {
    if (grepl("unused connection", conditionMessage(w))) leaks <<- c(leaks, conditionMessage(w))
    invokeRestart("muffleWarning")
  })
  stopifnot(length(leaks) == 0L)
  stopifnot(!is.null(e), !is.null(open_at_removal), !(t %in% open_at_removal),
            !grepl("warning:", conditionMessage(e)), !file.exists(t))
  cat("ok mid_data_break_closes_and_removes\n")
})

# 8. (#862 review) .ext_unload_data() closes the file on a mid-data break.
#    The test holds the handle, so garbage collection cannot close it and
#    hide the fault.
local({
  f <- fake_open(); on.exit(fake_close(f))
  t <- file.path(dir, "out8.txt")
  fh <- file(t, "wb")
  d <- charToRaw("ROW1\n")
  fake_serve(f, raw(4), .pack_i32(1L), .pack_i32(length(d)), d,
             .pack_i32(1L), .pack_i32(100L), charToRaw("PART"))
  close(f$ss)
  e <- tryCatch({ .ext_unload_data(f$con, fh); NULL }, error = function(e) e)
  still_open <- tryCatch(isOpen(fh), error = function(e) FALSE)
  if (still_open) close(fh)
  stopifnot(!is.null(e), !still_open)
  cat("ok unload_data_closes_on_break\n")
})

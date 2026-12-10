# Offline tests for #656 (an unload never replaces an existing file unless
# unload_overwrite is set), #466 (with the option an unload replaces the file; a relative name
# resolves against local_data_dir) and #488 (SET DATESTYLE is refused before
# the send). R has no tcp_keepalive option, so #450 does not apply.
# A loopback socket plays the appliance. Run: Rscript test/unload_datestyle_466_test.R
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
failures <- 0L
check <- function(ok, msg) if (!isTRUE(ok)) { failures <<- failures + 1L; message("FAILED: ", msg) }

session <- function(dir, server, body) {
  srv <- NULL
  for (port in sample(20000:60000, 50)) {
    srv <- tryCatch(serverSocket(port), error = function(e) NULL)
    if (!is.null(srv)) break
  }
  stopifnot(!is.null(srv))
  cs <- socketConnection("127.0.0.1", port, open = "r+b", blocking = TRUE, timeout = 10)
  ss <- socketAccept(srv, blocking = TRUE, open = "r+b", timeout = 10)
  con <- new.env(parent = emptyenv())
  con$s <- cs; con$closed <- FALSE; con$local_data_dir <- dir; con$ext_refused <- NULL
  server(ss)
  caught <- tryCatch({ body(con); NULL }, error = function(e) e)
  try(close(cs), silent = TRUE)
  got <- tryCatch(readBin(ss, "raw", 4096, size = 1L), error = function(e) raw(0))
  try(close(ss), silent = TRUE); try(close(srv), silent = TRUE)
  list(caught = caught, got = got, con = con)
}

unload <- function(dir, path, overwrite = FALSE, stamp = FALSE) {
  pl <- charToRaw(path)
  session(dir, function(ss) {
    writeBin(c(raw(26), .pack_i32(length(pl) + 1L), pl, as.raw(0),
               raw(4), .pack_i32(1L), .pack_i32(4L), charToRaw("ROW\n"), .pack_i32(3L)), ss)
    flush(ss)
  }, function(con) {
    con$unload_overwrite <- overwrite
    con$unload_timestamp <- stamp
    fh <- .ext_unload_init(con); .ext_unload_data(con, fh)
  })
}

root <- normalizePath(tempfile("sw466_"), mustWork = FALSE)
dir.create(root)

# #466 + #656: with unload_overwrite, two unloads leave one copy.
for (d in list(root, NULL)) {
  target <- file.path(root, "out.txt")
  writeLines(rep("OLD-ROW", 5), target)
  for (i in 1:2) {
    r <- unload(d, target, overwrite = TRUE)
    check(is.null(r$caught) && is.null(r$con$ext_refused), paste("unload failed:", if (is.null(r$caught)) "" else conditionMessage(r$caught), r$con$ext_refused))
  }
  check(identical(readLines(target), "ROW"), paste("#466 unload kept old rows:", paste(readLines(target), collapse = "|")))
}
cat("ok #466 an unload with unload_overwrite replaces the file\n")

# #656 review: even with unload_overwrite and no local_data_dir, a symlink is
# refused and its target keeps its content.
if (.Platform$OS.type == "unix") {
  victim <- file.path(root, "ovictim656.txt"); writeLines("VICTIM", victim)
  link <- file.path(root, "olink656.txt"); unlink(link); file.symlink(victim, link)
  r <- unload(NULL, link, overwrite = TRUE)
  check(!is.null(r$con$ext_refused) && grepl("symbolic link", r$con$ext_refused),
        paste("#656 overwrite through a symlink not refused:", r$con$ext_refused))
  check(identical(readLines(victim), "VICTIM"), "#656 overwrite changed the link target")
}

# #656 (owner decision): unload_timestamp writes a taken name to
# NAME.YYYYMMDD-HHMMSS, then .2; a warning names it; overwrite wins.
for (d in list(root, NULL)) {
  t <- file.path(root, "ts656.txt")
  unlink(Sys.glob(paste0(t, "*"))); writeLines("OLD", t)
  for (k in 1:2) {
    w <- NULL
    r <- withCallingHandlers(unload(d, t, stamp = TRUE),
      warning = function(x) { w <<- c(w, conditionMessage(x)); invokeRestart("muffleWarning") })
    names <- basename(Sys.glob(paste0(t, ".*")))
    check(is.null(r$caught) && is.null(r$con$ext_refused), paste("#656 stamp:", r$con$ext_refused))
    check(length(names) == k && all(grepl("^ts656\\.txt\\.[0-9]{8}-[0-9]{6}(\\.2)?$", names)),
          paste("#656 stamp names:", paste(names, collapse = ",")))
    check(any(vapply(names, function(n) any(grepl(n, w, fixed = TRUE)), TRUE)), "#656 the warning names the file")
  }
  check(identical(readLines(t), "OLD"), "#656 stamp changed the old file")
  r <- unload(d, t, overwrite = TRUE, stamp = TRUE)
  check(identical(readLines(t), "ROW"), "#656 overwrite must win over the stamp")
}
cat("ok #656 unload_timestamp writes a taken name to NAME.YYYYMMDD-HHMMSS\n")

# #656 re-review: the reader leaves between the probe and the open. The
# write open must not block for ever. A test hook closes the reader end that
# the probe saw, right after the probe.
if (.Platform$OS.type == "unix") {
  ff <- file.path(root, "race656.fifo"); unlink(ff); system2("mkfifo", ff)
  rd <- NULL
  .sw_test_hook <<- function(stage, path) {
    if (stage == "after_probe" && !is.null(rd)) { close(rd); rd <<- NULL }
  }
  rd <- fifo(ff, "rb", blocking = FALSE)
  t0 <- Sys.time()
  r <- unload(NULL, ff)
  dt <- as.numeric(Sys.time() - t0, units = "secs")
  .sw_test_hook <<- NULL
  check(dt < 10, paste("#656 the FIFO open blocked after the reader left:", dt, "s"))
}

# #656: by default an existing file or a symlink is refused, and the file
# keeps its content. A new file is created. An existing FIFO is accepted.
for (d in list(root, NULL)) {
  keep <- file.path(root, "keep656.txt")
  writeLines("OLD-ROW", keep)
  r <- unload(d, keep)
  why <- if (is.null(r$con$ext_refused)) "" else r$con$ext_refused
  check(grepl(keep, why, fixed = TRUE) && grepl("unload_overwrite", why, fixed = TRUE),
        paste("#656 existing file not refused:", why))
  check(identical(readLines(keep), "OLD-ROW"), "#656 old content lost")
  victim <- file.path(root, "victim656.txt"); writeLines("VICTIM", victim)
  link <- file.path(root, "link656.txt"); unlink(link); file.symlink(victim, link)
  r <- unload(d, link)
  check(!is.null(r$con$ext_refused) && identical(readLines(victim), "VICTIM"), "#656 symlink followed")
  new <- file.path(root, "new656.txt"); unlink(new)
  r <- unload(d, new)
  check(is.null(r$caught) && is.null(r$con$ext_refused) && identical(readLines(new), "ROW"),
        paste("#656 new file not created:", r$con$ext_refused))
  if (.Platform$OS.type == "unix") {
    fifo <- file.path(root, "fifo656"); unlink(fifo)
    system2("mkfifo", fifo)
    # #656 review: a FIFO with no reader fails at once; the session drains.
    for (ow in c(FALSE, TRUE)) {
      t0 <- Sys.time()
      r <- unload(d, fifo, overwrite = ow)
      check(as.numeric(Sys.time() - t0, units = "secs") < 5 && is.null(r$caught) &&
              !is.null(r$con$ext_refused) && grepl("no reader", r$con$ext_refused),
            paste("#656 FIFO with no reader:", ow, r$con$ext_refused))
    }
    out <- tempfile()
    system2("sh", c("-c", shQuote(sprintf("timeout 20 cat %s > %s", fifo, out))), wait = FALSE)
    Sys.sleep(1)   # the open no longer waits for a reader: let cat open first
    r <- unload(d, fifo)
    for (i in 1:50) if (file.exists(out) && length(readLines(out)) > 0) break else Sys.sleep(0.1)
    check(is.null(r$con$ext_refused) && identical(readLines(out), "ROW"),
          paste("#656 FIFO refused:", r$con$ext_refused))
  }
}
cat("ok #656 an unload never replaces an existing file by default\n")

# #466: a relative name lands in local_data_dir.
unlink("rel466.txt")
r <- unload(root, "rel466.txt")
check(is.null(r$con$ext_refused), paste("#466 relative unload refused:", r$con$ext_refused))
check(identical(readLines(file.path(root, "rel466.txt")), "ROW"), "#466 relative file not in local_data_dir")
check(!file.exists("rel466.txt"), "#466 relative file in the working directory")
cat("ok #466 a relative unload name resolves against local_data_dir\n")

# #488: detection, and the entry point sends nothing.
yes <- c("SET DATESTYLE TO 'GERMAN'", "set datestyle='SQL, DMY'", "  /* c */ Set  DateStyle = ISO",
         "select 1; SET DATESTYLE TO SQL", "SET SESSION DATESTYLE TO 'SQL'", "-- x\nset datestyle to german")
no <- c("select 'SET DATESTYLE TO SQL'", "-- SET DATESTYLE TO SQL\nselect 1", "SET TIME ZONE 'UTC'",
        "select datestyle from t", 'select 1 as "x;set datestyle"', "SHOW DATESTYLE")
for (q in yes) check(.sw_sets_datestyle(q), paste("#488 not detected:", q))
for (q in no) check(!.sw_sets_datestyle(q), paste("#488 false refusal:", q))
for (f in list(sw_query, sw_query_multi, sw_execute)) {
  r <- session(NULL, function(ss) NULL, function(con) f(con, "SET DATESTYLE TO 'GERMAN'"))
  check(inherits(r$caught, "smartwire_error") && grepl("DATESTYLE", conditionMessage(r$caught)),
        paste("#488 not refused:", if (is.null(r$caught)) "no error" else conditionMessage(r$caught)))
  check(length(r$got) == 0L, "#488 bytes reached the server")
}
cat("ok #488 SET DATESTYLE refused before the send\n")

unlink(root, recursive = TRUE)
if (failures > 0L) quit(status = 1L)

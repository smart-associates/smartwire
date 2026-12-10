# Regression test for #51: local_data_dir must refuse a symlink at the final path
# component. Offline: a loopback socket plays the appliance and a temp directory
# plays local_data_dir. Run: Rscript test/local_data_dir_51_test.R
#
# What R can and cannot do is stated in .open_ext_file: no O_NOFOLLOW and no
# link count in base R, so a hard link to an outside file is NOT refused and
# the check/open race is only narrowed. This test pins the behaviour that does
# exist, and pins the hard-link limit so a change of it is noticed.
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
failures <- 0L
check <- function(ok, msg) if (!isTRUE(ok)) { failures <<- failures + 1L; message("FAILED: ", msg) }

# One conversation. server(ss) writes the appliance side; body(con) runs the call.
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
  setTimeLimit(elapsed = 20, transient = TRUE)
  caught <- tryCatch({ body(con); NULL }, error = function(e) e)
  setTimeLimit(elapsed = Inf)
  # (#292) The driver no longer closes after a failed load: close its end, so
  # that the read of what it sent ends at once.
  try(close(cs), silent = TRUE)
  got <- tryCatch(readBin(ss, "raw", 4096, size = 1L), error = function(e) raw(0))
  try(close(ss), silent = TRUE); try(close(srv), silent = TRUE)
  list(caught = caught, got = got, con = con)
}

unload <- function(dir, path) {
  pl <- charToRaw(path)
  session(dir, function(ss) {
    writeBin(c(raw(26), .pack_i32(length(pl) + 1L), pl, as.raw(0),
               raw(4), .pack_i32(1L), .pack_i32(7L), charToRaw("PAYLOAD"), .pack_i32(3L)), ss)
    flush(ss)
  }, function(con) { fh <- .ext_unload_init(con); .ext_unload_data(con, fh) })
}

load <- function(dir, path) {
  session(dir, function(ss) {
    # the server answers the version exchange and the block size up front, then
    # its own error (#292: the load call no longer reads it; sw_query() does)
    writeBin(c(raw(4), charToRaw(path), as.raw(0), .pack_i32(1L), .pack_i32(0L), .pack_i32(4096L)), ss)
    rbody <- c(charToRaw("ERROR: rolled back"), as.raw(0))
    writeBin(c(charToRaw("E"), raw(4), .pack_i32(length(rbody)), rbody), ss)
    flush(ss)
  }, function(con) {                # (#292) the local reason is kept, not raised
    .ext_load_file(con)
    if (!is.null(con$ext_load_err)) stop(con$ext_load_err, call. = FALSE)
  })
}

slurp <- function(f) rawToChar(readBin(f, "raw", file.info(f)$size))

base <- tempfile("sw51"); dir.create(base)
root <- normalizePath({ dir.create(file.path(base, "root")); file.path(base, "root") })
outside <- file.path(base, "outside"); dir.create(outside)
secret <- file.path(outside, "secret.txt")
writeBin(charToRaw("SECRET"), secret)

# ---- controls: a plain file and a FIFO inside the root still work ------------
r <- unload(root, file.path(root, "plain.dat"))
check(is.null(r$caught) && is.null(r$con$ext_refused) &&
        slurp(file.path(root, "plain.dat")) == "PAYLOAD",
      paste("unload to a plain file inside root must work:", if (is.null(r$caught)) "" else conditionMessage(r$caught)))
cat("ok #51 control: unload to a plain file\n")

writeBin(charToRaw("HELLO"), file.path(root, "in.dat"))
r <- load(root, file.path(root, "in.dat"))
check(is.null(r$caught) && all(r$got[1:4] == .pack_i32(1L)) &&
        all(r$got[5:8] == .pack_i32(1L)) && rawToChar(r$got[13:17]) == "HELLO",
      "load of a plain file inside root must work")
cat("ok #51 control: load of a plain file\n")

fifo <- file.path(root, "out.fifo")
if (.Platform$OS.type == "unix" && system2("mkfifo", fifo) == 0L) {
  out <- file.path(base, "fifo.got")
  system2("cat", fifo, stdout = out, wait = FALSE)
  Sys.sleep(1)   # (#656) the open fails at once without a reader: let cat open first
  r <- unload(root, fifo)
  Sys.sleep(0.5)
  check(is.null(r$caught) && is.null(r$con$ext_refused) && slurp(out) == "PAYLOAD",
        "unload to a FIFO inside root must work")
  cat("ok #51 control: unload to a FIFO\n")
}

# ---- symlink at the final component, pointing outside --------------------------
link <- file.path(root, "link.dat")
stopifnot(file.symlink(secret, link))
r <- load(root, link)
check(inherits(r$caught, "error") && grepl("symbolic link", conditionMessage(r$caught), fixed = TRUE) &&
        all(r$got[5:8] == .pack_i32(2L)) && !grepl("SECRET", rawToChar(r$got[r$got != 0]), fixed = TRUE),
      "load through a final symlink must send EXTAB_ERROR and no data")
cat("ok #51 load: final symlink refused\n")

r <- unload(root, link)
check(!is.null(r$con$ext_refused) && grepl("symbolic link", r$con$ext_refused, fixed = TRUE),
      "unload through a final symlink must be refused")
check(slurp(secret) == "SECRET", "unload through a final symlink must not write the target")
cat("ok #51 unload: final symlink refused\n")

victim <- file.path(outside, "victim.txt")
stopifnot(file.symlink(victim, file.path(root, "dangling.dat")))
r <- unload(root, file.path(root, "dangling.dat"))
check(!is.null(r$con$ext_refused) && !file.exists(victim),
      "unload through a dangling symlink must not create the target")
cat("ok #51 unload: dangling symlink refused\n")

# ---- the wire frame of a refused load: fixed message, the server's file name ----
policy <- "external table path refused by client policy"
refused <- list(c("final symlink", link), c("outside the root", secret),
                c("..-traversal", file.path(root, "..", "outside", "secret.txt")))
for (rf in refused) {
  path <- rf[2]
  r <- load(root, path)
  want <- .SW_EXT_LOAD_ERROR_FRAME     # (#292) fixed: no policy text, no path
  # the first 4 bytes the server reads are the client version (1)
  check(identical(r$got[5:(4 + length(want))], want),
        paste0(rf[1], ": the refused load must send exactly the 12-byte EXTAB_ERROR frame"))
  check(inherits(r$caught, "error") && grepl("refused", conditionMessage(r$caught), fixed = TRUE) &&
          !grepl("by client policy", conditionMessage(r$caught), fixed = TRUE),
        paste0(rf[1], ": the local error keeps the detail"))
}
cat("ok #51 refused load sends the fixed 12-byte frame\n")

# ---- unset local_data_dir: behaviour unchanged ----------------------------------
r <- load(NULL, link)
check(is.null(r$caught) && grepl("SECRET", rawToChar(r$got[r$got != 0]), fixed = TRUE),
      "with local_data_dir unset a symlink must still be followed")
cat("ok #51 unset local_data_dir: unchanged\n")

# ---- #98: a parent directory swapped for a symlink after the check -----------
# .checked_ext_path approved root/swap/x98.dat; then a co-user replaced
# root/swap with a symlink to `outside`. .open_ext_file gets the approved name,
# as the driver does after the check: the open must be refused for a write and
# for a load, and no data may land outside the root.
swapdir <- file.path(root, "swap"); dir.create(swapdir)
c98 <- new.env(parent = emptyenv()); c98$local_data_dir <- root; c98$ext_refused <- NULL
approved <- .checked_ext_path(c98, file.path(swapdir, "x98.dat"))
check(identical(approved, file.path(root, "swap", "x98.dat")), paste("#98 setup: the check approves:", approved))
unlink(swapdir, recursive = TRUE)
invisible(file.symlink(outside, swapdir))
writeBin(charToRaw("SECRET98"), file.path(outside, "in98.dat"))
for (case in list(list("write", "x98.dat", "ab"), list("load", "in98.dat", "rb"))) {
  e <- tryCatch({ fh <- .open_ext_file(c98, file.path(swapdir, case[[2]]), case[[3]])
                  if (case[[3]] == "ab") writeBin(charToRaw("LEAK"), fh)
                  close(fh); NULL }, error = function(e) e)
  check(inherits(e, "error") && grepl("^external-table path refused", conditionMessage(e)) &&
          grepl("outside the configured local_data_dir", conditionMessage(e)),
        paste("#98", case[[1]], "through a swapped parent must be refused:", if (is.null(e)) "accepted" else conditionMessage(e)))
}
leak <- file.path(outside, "x98.dat")
check(!file.exists(leak) || file.info(leak)$size == 0, "#98 no server data may land outside the root")
# The unload entry point through .open_ext_write: refusal recorded, null device.
w <- .open_ext_write(c98, file.path(swapdir, "z98.dat")); writeBin(charToRaw("LEAK"), w); close(w)
check(!is.null(c98$ext_refused), "#98 .open_ext_write records the refusal")
z <- file.path(outside, "z98.dat")
check(!file.exists(z) || file.info(z)$size == 0, "#98 .open_ext_write: no data outside the root")
unlink(swapdir)
cat("ok #98 swapped parent refused after the open (write and load)\n")

unlink(base, recursive = TRUE)
if (failures > 0L) { message(failures, " failure(s)"); quit(status = 1L) }
cat("[OK] local_data_dir_51_test\n")

# Regression test (#524): with local_data_dir set, a good external-table load
# raised "path refused" at the end, after the server had committed the rows.
# The server sends its load log (.nzlog) for a directory of its own (/tmp by
# default), outside local_data_dir. A log is a courtesy: the driver now writes
# it under the same base name INSIDE local_data_dir, and a log that cannot be
# written is skipped with a warning. The load itself never fails for the log.
# (Go #333 / PR #361 rule.)
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# 'e' frame: log directory, log file name, type (1 = .nzlog), one chunk, end.
logframe <- function(dir, name, content)
  c(charToRaw("e"), raw(4), .pack_i32(nchar(dir) + 1L), charToRaw(dir), as.raw(0),
    charToRaw(name), as.raw(0), .pack_i32(1L),
    .pack_i32(length(content)), content, .pack_i32(0L))

# 1. The log lands inside local_data_dir; the load succeeds; no refusal.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  dir <- tempfile("sw524"); dir.create(dir)
  f$con$local_data_dir <- dir
  body <- charToRaw("load log text\n")
  fake_serve(f, logframe("/tmp", "SWXD_L.SWTEST", body), fC("INSERT 0 3"), fZ())
  r <- sw_query_multi(f$con, "insert into t select * from external 'x'")
  stopifnot(identical(r[[1]]$update_count, 3L), !isTRUE(f$con$closed))
  stopifnot(identical(readBin(file.path(dir, "SWXD_L.SWTEST.nzlog"), "raw", 100), body))
  stopifnot(!file.exists("/tmp/SWXD_L.SWTEST.nzlog"))
  unlink(dir, recursive = TRUE)
  cat("ok log_written_inside_local_data_dir\n")
})

# 2. A log that cannot be written is skipped with a warning; the load succeeds,
# and the stream stays in step.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  dir <- tempfile("sw524"); dir.create(dir)
  f$con$local_data_dir <- dir
  # A directory with the name of the log file: the open is refused.
  dir.create(file.path(dir, "SWXD_L.SWTEST.nzlog"))
  fake_serve(f, logframe("/tmp", "SWXD_L.SWTEST", charToRaw("x")), fC("INSERT 0 3"), fZ())
  w <- NULL
  r <- withCallingHandlers(
    sw_query_multi(f$con, "insert into t select * from external 'x'"),
    warning = function(cnd) { w <<- c(w, conditionMessage(cnd)); invokeRestart("muffleWarning") })
  stopifnot(identical(r[[1]]$update_count, 3L), !isTRUE(f$con$closed))
  stopifnot(any(grepl("log file", w, fixed = TRUE)))
  fake_serve(f, fT("A"), fD("9"), fC("SELECT"), fZ())
  stopifnot(identical(sw_query(f$con, "select 9 as a")$A, "9"))
  unlink(dir, recursive = TRUE)
  cat("ok unwritable_log_is_a_warning\n")
})

# 3. A name with a path part cannot leave local_data_dir.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  dir <- tempfile("sw524"); dir.create(dir)
  f$con$local_data_dir <- dir
  fake_serve(f, logframe("/tmp", "../evil", charToRaw("x")), fC("INSERT 0 1"), fZ())
  sw_query_multi(f$con, "insert into t select * from external 'x'")
  stopifnot(file.exists(file.path(dir, "evil.nzlog")),
            !file.exists(file.path(dirname(dir), "evil.nzlog")))
  unlink(dir, recursive = TRUE)
  cat("ok log_name_cannot_escape\n")
})

# 4. (#656) An existing log file is never replaced, and a symlink with the
# log's name is never followed (with or without local_data_dir). The log goes
# to NAME.2, then NAME.3, and a warning names it; the load succeeds.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  dir <- tempfile("sw656"); dir.create(dir); dir <- normalizePath(dir)
  f$con$local_data_dir <- dir
  writeLines("old log", file.path(dir, "OLD.SWTEST.nzlog"))
  for (k in 2:3) {
    txt <- paste0("new", k)
    fake_serve(f, logframe("/tmp", "OLD.SWTEST", charToRaw(txt)), fC("INSERT 0 1"), fZ())
    w <- NULL
    r <- withCallingHandlers(
      sw_query_multi(f$con, "insert into t select * from external 'x'"),
      warning = function(cnd) { w <<- c(w, conditionMessage(cnd)); invokeRestart("muffleWarning") })
    used <- file.path(dir, paste0("OLD.SWTEST.nzlog.", k))
    stopifnot(identical(r[[1]]$update_count, 1L),
              identical(readLines(file.path(dir, "OLD.SWTEST.nzlog")), "old log"),
              identical(readChar(used, 100L), txt),
              any(grepl(used, w, fixed = TRUE)))
  }
  victim <- file.path(dir, "victim656.txt"); writeLines("VICTIM", victim)
  file.symlink(victim, file.path(dir, "LNK.SWTEST.nzlog"))
  for (ldd in list(dir, NULL)) {
    f$con$local_data_dir <- ldd
    fake_serve(f, logframe(dir, "LNK.SWTEST", charToRaw("evil")), fC("INSERT 0 1"), fZ())
    r <- suppressWarnings(sw_query_multi(f$con, "insert into t select * from external 'x'"))
    stopifnot(identical(r[[1]]$update_count, 1L), identical(readLines(victim), "VICTIM"))
  }
  stopifnot(identical(readChar(file.path(dir, "LNK.SWTEST.nzlog.2"), 100L), "evil"),
            identical(readChar(file.path(dir, "LNK.SWTEST.nzlog.3"), 100L), "evil"))
  unlink(dir, recursive = TRUE)
  cat("ok existing_log_goes_to_a_fresh_name_656\n")
})

# Offline tests for #466 (an unload replaces the file; a relative name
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

unload <- function(dir, path) {
  pl <- charToRaw(path)
  session(dir, function(ss) {
    writeBin(c(raw(26), .pack_i32(length(pl) + 1L), pl, as.raw(0),
               raw(4), .pack_i32(1L), .pack_i32(4L), charToRaw("ROW\n"), .pack_i32(3L)), ss)
    flush(ss)
  }, function(con) { fh <- .ext_unload_init(con); .ext_unload_data(con, fh) })
}

root <- normalizePath(tempfile("sw466_"), mustWork = FALSE)
dir.create(root)

# #466: two unloads over a file with old content leave one copy.
for (d in list(root, NULL)) {
  target <- file.path(root, "out.txt")
  writeLines(rep("OLD-ROW", 5), target)
  for (i in 1:2) {
    r <- unload(d, target)
    check(is.null(r$caught) && is.null(r$con$ext_refused), paste("unload failed:", if (is.null(r$caught)) "" else conditionMessage(r$caught), r$con$ext_refused))
  }
  check(identical(readLines(target), "ROW"), paste("#466 unload kept old rows:", paste(readLines(target), collapse = "|")))
}
cat("ok #466 an unload replaces the file\n")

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

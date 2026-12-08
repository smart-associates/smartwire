# Regression test for #62: a server-named external-table path is a local file
# only. Base R file() opens a URL ("http://", "file://"), "stdin" and
# "clipboard" as special connections, so those names are refused before the
# open, also when local_data_dir is unset (the default). Offline: a loopback
# socket plays the appliance; a file:// URL to a local secret stands in for an
# internal HTTP service. Run: Rscript test/ext_url_scheme_62_test.R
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

load <- function(dir, path) {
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


secret_file <- tempfile("sw62secret")
writeLines("INTERNAL-METADATA-SECRET", secret_file)
url <- paste0("file://", normalizePath(secret_file))
has_secret <- function(raw) grepl("INTERNAL-METADATA-SECRET", rawToChar(raw[raw != as.raw(0)]), fixed = TRUE)

for (dir in list(NULL, tempdir())) {
  for (name in c(url, "http://127.0.0.1:9/latest/meta-data", "ftp://127.0.0.1:9/x",
                 "stdin", "clipboard", "CLIPBOARD-128")) {
    r <- load(dir, name)
    label <- sprintf("%s (local_data_dir %s)", name, if (is.null(dir)) "unset" else "set")
    check(!has_secret(r$got), paste(label, ": the URL body was sent to the server"))
    check(length(r$got) >= 8 && identical(r$got[5:8], .pack_i32(.SW$EXTAB_ERROR)),
          paste(label, ": the refusal must answer EXTAB_ERROR"))
    check(inherits(r$caught, "error") && grepl("URL or a special connection", conditionMessage(r$caught)),
          paste(label, ": must fail with the #62 refusal, got",
                if (inherits(r$caught, "error")) conditionMessage(r$caught) else "no error"))
  }
}
cat("ok #62 URL and special names refused with and without local_data_dir\n")

# Direct guard on the open helper (second line of defence).
con <- new.env(parent = emptyenv()); con$local_data_dir <- NULL
e <- tryCatch(.open_ext_file(con, url, "rb"), error = function(e) e)
check(inherits(e, "error"), ".open_ext_file must refuse a URL")
cat("ok #62 .open_ext_file refuses a URL\n")

# control: a plain local path still loads with local_data_dir unset
r <- load(NULL, secret_file)
check(has_secret(r$got), "control: a plain local path must still load")
cat("ok #62 control: plain local path still loads\n")

# #56: a DBOS field size above 64 KiB is refused; NCHAR padding is one strrep
be <- function(v) unlist(lapply(v, function(x) { x <- if (x < 0) x + 4294967296 else x
  as.raw(c(x %/% 16777216, (x %/% 65536) %% 256, (x %/% 256) %% 256, x %% 256)) }))
desc56 <- function(fs) c(be(c(0,0,0,0,0,0,0,0,1)), be(c(21, fs, 0,0,0,0,0,0,0)))
for (fs in c(65537, 2147483647, -1)) {
  e <- tryCatch(.dbos_parse(desc56(fs)), error = function(e) e)
  check(inherits(e, "error") && grepl("field size", conditionMessage(e)), sprintf("field size %.0f must be refused", fs))
}
check(.dbos_parse(desc56(65536))$num_fields == 1L, "control: 65536 parses")
cat("ok #56 R field size bounded\n")

# #72: the varying index is bounded and every step must move forward
vdesc <- function(idx) c(be(c(0,0,0,0,0,0,2,0,1)), be(c(16, 10, 0, idx, 0,0,0,0,0)))
for (case in list(list(2147483647, "varying index"), list(-1, "varying index"), list(1, "varying field length 0"))) {
  setTimeLimit(elapsed = 5, transient = TRUE)
  e <- tryCatch(.dbos_field_pos(.dbos_parse(vdesc(case[[1]])), as.raw(c(0,0,0,0)), 1L), error = function(e) e)
  setTimeLimit(elapsed = Inf)
  check(inherits(e, "error") && grepl(case[[2]], conditionMessage(e)), sprintf("#72 idx %.0f: want '%s', got %s", case[[1]], case[[2]], if (inherits(e, "error")) conditionMessage(e) else format(e)))
}
check(.dbos_field_pos(.dbos_parse(vdesc(1)), as.raw(c(0,0,4,0,0x61,0x62)), 1L) == 6, "#72 control: one 4-byte field walks to 6")
cat("ok #72 R varying walk bounded\n")

if (failures > 0L) quit(status = 1L)

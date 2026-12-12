# Test (#1024, owner decision 2026-12-11): the first session statement after
# login is SET CLIENT_VERSION = 'Release 12.0.5.0'. NPS 11.2 refuses the JSON,
# JSONB and JSONPATH types to a client that announces no version or an old
# one ("Client does not support JSON datatype"). Every driver sends the same
# value. A fake appliance in a child Rscript plays the login (all 'N', then
# AUTH_OK, BackendKeyData and ReadyForQuery) and logs each SQL text that the
# driver sends after it.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

WANT <- "SET CLIENT_VERSION = 'Release 12.0.5.0'"

# Run sw_connect() against a child fake. fail_first = TRUE answers the first
# statement with an error. Returns list(con or error, the logged SQL texts).
login_fake <- function(fail_first = FALSE) {
  dir <- tempfile("sw1024_"); dir.create(dir)
  on.exit(unlink(dir, recursive = TRUE), add = TRUE)
  login <- c(rep(charToRaw("N"), 7L), charToRaw("R"), .pack_i32(.SW$AUTH_OK),
             charToRaw("K"), raw(4), .pack_i32(8L), .pack_i32(4711L), .pack_i32(99L),
             fZ())
  writeBin(login, file.path(dir, "login.bin"))
  port <- NULL
  for (p in sample(20000:60000, 50)) {
    s <- tryCatch(serverSocket(p), error = function(e) NULL)
    if (!is.null(s)) { close(s); port <- p; break }
  }
  stopifnot(!is.null(port))
  child <- file.path(dir, "child.R")
  writeLines(c(
    sprintf('source("%s")', normalizePath(file.path(here, "R/smartwire.R"))),
    sprintf('source("%s")', normalizePath(file.path(here, "test/fake_nps.R"))),
    sprintf('srv <- serverSocket(%d); file.create("%s/ready")', port, dir),
    'ss <- socketAccept(srv, blocking = TRUE, open = "r+b", timeout = 20)',
    # The handshake: read each client message whole (int32 length first),
    # then answer. 7 x N, then the login answer after CLIENT_DONE.
    'msg <- function() { n <- .unpack_i32(readBin(ss, "raw", 4L)); readBin(ss, "raw", n - 4L) }',
    sprintf('ans <- readBin("%s/login.bin", "raw", 4096L)', dir),
    'for (i in 1:7) { msg(); writeBin(ans[i], ss); flush(ss) }',
    'msg()',                                   # CLIENT_DONE (64BIT_VARLENA is not sent: version 6)
    'writeBin(ans[-(1:7)], ss); flush(ss)',
    'k <- 0L',
    'repeat {',
    '  h <- readBin(ss, "raw", 5L); if (length(h) < 5L) break',
    '  b <- raw(0)',
    '  repeat { x <- readBin(ss, "raw", 1L); if (!length(x) || x == 0) break; b <- c(b, x) }',
    sprintf('  cat(rawToChar(b), "\\n", file = "%s/sql.log", append = TRUE, sep = "")', dir),
    '  k <- k + 1L',
    sprintf('  if (k == 1L && %s) writeBin(c(fE("bad option"), fZ()), ss)', fail_first),
    '  else writeBin(c(fC("SET VARIABLE"), fZ()), ss)',
    '  flush(ss)',
    '}',
    'close(ss); close(srv)'), child)
  system2(file.path(R.home("bin"), "Rscript"), c("--vanilla", child),
          wait = FALSE, stdout = FALSE, stderr = FALSE)
  for (i in 1:200) if (file.exists(file.path(dir, "ready"))) break else Sys.sleep(0.05)
  stopifnot(file.exists(file.path(dir, "ready")))
  con <- tryCatch(sw_connect("127.0.0.1", "TESTDB", "u", "p", port = port),
                  error = function(e) e)
  if (!inherits(con, "error")) sw_close(con)
  logf <- file.path(dir, "sql.log")
  for (i in 1:100) if (file.exists(logf)) break else Sys.sleep(0.05)
  Sys.sleep(0.3)
  list(con = con, sql = if (file.exists(logf)) readLines(logf, warn = FALSE) else character(0))
}

# 1. SET CLIENT_VERSION is the first statement, sent once, before the
#    bootstrap statements.
local({
  r <- login_fake()
  stopifnot(!inherits(r$con, "error"))
  stopifnot(length(r$sql) >= 3L, identical(r$sql[1], WANT))
  stopifnot(sum(r$sql == WANT) == 1L)
  stopifnot(any(grepl("nz_encoding", r$sql[-1])), any(grepl("DateStyle", r$sql[-1])))
  cat("ok client_version_is_first_statement\n")
})

# 2. The value is the one constant of the driver.
local({
  stopifnot(identical(.SW$CLIENT_VERSION, "Release 12.0.5.0"))
  cat("ok client_version_constant\n")
})

# 3. A refused SET CLIENT_VERSION fails the connect; nothing else is sent.
local({
  r <- login_fake(fail_first = TRUE)
  stopifnot(inherits(r$con, "error"), grepl("bad option", conditionMessage(r$con)))
  stopifnot(identical(r$sql, WANT))
  cat("ok refused_client_version_fails_connect\n")
})

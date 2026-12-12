# Test helper: a loopback "appliance" that plays NPS answer frames to the
# driver, and reads back the SQL that the driver sent. Every frame layout here
# was captured live on NPS 7.2 and 11.2 (Issue #237).
#
# The server side is non-blocking, so a test can see that the driver sent
# NOTHING (fake_sent() returns raw(0)). Answers are queued BEFORE the driver
# call; the driver reads them after it writes its query.

fake_open <- function(timeout = 3) {
  srv <- NULL                # serverSocket() cannot pick a port: probe for a free one
  for (port in sample(20000:60000, 50)) {
    srv <- tryCatch(serverSocket(port), error = function(e) NULL)
    if (!is.null(srv)) break
  }
  stopifnot(!is.null(srv))
  cs <- socketConnection("127.0.0.1", port, open = "r+b", blocking = TRUE,
                         timeout = timeout)
  ss <- socketAccept(srv, blocking = FALSE, open = "r+b", timeout = 10)
  con <- new.env(parent = emptyenv())
  con$s <- cs; con$closed <- FALSE; con$local_data_dir <- NULL
  con$ext_refused <- NULL; con$update_count <- -1L
  con$in_tx <- FALSE; con$tx_failed <- FALSE
  list(con = con, ss = ss, srv = srv)
}

fake_close <- function(f) {
  try(close(f$con$s), silent = TRUE)
  try(close(f$ss), silent = TRUE)
  try(close(f$srv), silent = TRUE)
}

# [type][4-byte marker][int32 length][body]
fmsg <- function(type, body = raw(0))
  c(charToRaw(type), raw(4), .pack_i32(length(body)), body)
fZ <- function() fmsg("Z")
fI <- function() fmsg("I", as.raw(0))
fC <- function(tag) fmsg("C", c(charToRaw(tag), as.raw(0)))
fE <- function(text) fmsg("E", c(charToRaw(paste0("ERROR:  ", text, "\n")), as.raw(0)))
fN <- function(text) fmsg("N", c(charToRaw(paste0("NOTICE:  ", text, "\n")), as.raw(0)))
fP <- function() fmsg("P", c(charToRaw("blank"), as.raw(0)))
# Row descriptor: int16 count, then per column name NUL + oid int32 + typlen
# int16 + atttypmod int32 + format byte. All columns are int4 (oid 23).
fT <- function(names) {
  b <- .pack_i16(length(names))
  for (n in names)
    b <- c(b, charToRaw(n), as.raw(0), .pack_i32(23L), .pack_i16(4L),
           .pack_i32(-1L), as.raw(0))
  fmsg("T", b)
}
# Data row: null bitmap (all present, up to 8 columns) + int32 (len + 4) + bytes.
fD <- function(vals) {
  b <- as.raw(bitwAnd(bitwShiftL(255L, 8L - length(vals)), 255L))
  for (v in vals) b <- c(b, .pack_i32(nchar(v, "bytes") + 4L), charToRaw(v))
  fmsg("D", b)
}

fake_serve <- function(f, ...) { writeBin(c(...), f$ss); flush(f$ss) }

# The SQL texts that the driver sent since the last call, in order.
fake_sent <- function(f) {
  got <- raw(0)
  repeat {
    chunk <- readBin(f$ss, "raw", 65536L)
    if (length(chunk) == 0) break
    got <- c(got, chunk)
  }
  out <- character(0)
  p <- 1L
  while (p <= length(got)) {
    stopifnot(got[p] == charToRaw("P"))
    z <- p + 5L
    while (got[z] != 0) z <- z + 1L
    out <- c(out, if (z > p + 5L) rawToChar(got[(p + 5L):(z - 1L)]) else "")
    p <- z + 1L
  }
  out
}

# The error of expr, or a failure when expr did not fail.
fake_err <- function(expr) {
  e <- tryCatch({ expr; NULL }, error = function(e) e)
  if (is.null(e)) stop("expected an error, but the call succeeded", call. = FALSE)
  e
}

# (#816) One-column data rows with the values from..to.
rows_of <- function(from, to) do.call(c, lapply(from:to, function(i) fD(as.character(i))))

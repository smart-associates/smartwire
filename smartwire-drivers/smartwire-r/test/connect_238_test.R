# Regression test (#238, the R part).
# 1. A security_level outside 0..3 (or NA, or not a whole number) must fail
#    before any I/O. R sent -1 to the server and connected in cleartext, and
#    NA failed with "missing value where TRUE/FALSE needed".
# 2. A wrong database name gave "authentication failed: " with no reason. NPS
#    sends that error framed ('E', 4-byte marker, int32 length, text: live NPS
#    7.2 and 11.2), but a bad password as a bare NUL-terminated text. The
#    driver read both as bare text, so the framed one gave the 4 zero bytes of
#    the marker: an empty string.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# 1. Invalid security_level: refused before any I/O. Port 1 on the loopback
# has no listener, so a call that tries to connect fails with another error.
local({
  for (lvl in list(-1L, 4L, 9, NA, NA_integer_, 1.5, "0", c(0L, 1L), NULL)) {
    e <- fake_err(sw_connect("127.0.0.1", "DB", "u", "p", port = 1L,
                             security_level = lvl))
    stopifnot(grepl("security_level must be one whole number 0..3",
                    conditionMessage(e), fixed = TRUE))
  }
  # (#988) 2 and 3 ask for TLS, which needs the compiled code of the installed
  # package. This script uses source(), so there is none: the driver refuses
  # before any I/O, and never gives an unsecured session instead. The same
  # for a Kerberos login.
  for (lvl in list(2L, 3)) {
    e <- fake_err(sw_connect("127.0.0.1", "DB", "u", "p", port = 1L,
                             security_level = lvl))
    stopifnot(grepl("asks for TLS", conditionMessage(e), fixed = TRUE),
              grepl("without its compiled code", conditionMessage(e), fixed = TRUE),
              grepl("no connection was opened", conditionMessage(e), fixed = TRUE))
  }
  e <- fake_err(sw_connect("127.0.0.1", "DB", "u", port = 1L, kerberos = TRUE))
  stopifnot(grepl("kerberos = TRUE asks for Kerberos login", conditionMessage(e), fixed = TRUE),
            grepl("without its compiled code", conditionMessage(e), fixed = TRUE))
  cat("ok invalid_security_level_refused_before_io\n")
})

# 2. The reason of a framed authentication error is shown; a bare one too.
# sw_connect() opens its own socket and R runs one thread, so the fake
# appliance runs in a child Rscript. It plays the handshake answers (all 'N'),
# asks for a cleartext password, sends the error frame, and then reads until
# the driver closes the socket.
connect_with_error_frame <- function(error_frame) {
  dir <- tempfile("sw238_"); dir.create(dir)
  on.exit(unlink(dir, recursive = TRUE), add = TRUE)
  writeBin(c(rep(charToRaw("N"), 7L),            # version, db, ssl, 4 x HSV2
             charToRaw("R"), .pack_i32(.SW$AUTH_PASSWORD), error_frame),
           file.path(dir, "answer.bin"))
  port <- NULL
  for (p in sample(20000:60000, 50)) {
    s <- tryCatch(serverSocket(p), error = function(e) NULL)
    if (!is.null(s)) { close(s); port <- p; break }
  }
  stopifnot(!is.null(port))
  child <- sprintf(paste(
    "srv <- serverSocket(%d); file.create('%s/ready')",
    "ss <- socketAccept(srv, blocking = TRUE, open = 'r+b', timeout = 20)",
    "writeBin(readBin('%s/answer.bin', 'raw', 4096L), ss); flush(ss)",
    "repeat if (length(readBin(ss, 'raw', 4096L)) == 0) break",
    "close(ss); close(srv)", sep = "; "), port, dir, dir)
  system2(file.path(R.home("bin"), "Rscript"), c("-e", shQuote(child)),
          wait = FALSE, stdout = FALSE, stderr = FALSE)
  for (i in 1:200) if (file.exists(file.path(dir, "ready"))) break else Sys.sleep(0.05)
  stopifnot(file.exists(file.path(dir, "ready")))
  fake_err(sw_connect("127.0.0.1", "NOSUCH", "u", "p", port = port))
}
local({
  framed_text <- "FATAL 1:  Database \"NOSUCH\" does not exist.\n"
  e <- connect_with_error_frame(
    c(charToRaw("E"), raw(4), .pack_i32(nchar(framed_text) + 1L),
      charToRaw(framed_text), as.raw(0)))
  stopifnot(identical(conditionMessage(e),
    "authentication failed: FATAL 1:  Database \"NOSUCH\" does not exist."))
  e <- connect_with_error_frame(
    c(charToRaw("E"), charToRaw("Password authentication failed for user 'u'"), as.raw(0)))
  stopifnot(identical(conditionMessage(e),
    "authentication failed: Password authentication failed for user 'u'"))
  cat("ok authentication_error_reason_shown\n")
})
